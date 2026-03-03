#Requires -Version 7.0
<#
.SYNOPSIS
    Utils.psm1 - Utility functions for DiskLensPS
.DESCRIPTION
    Path validation, permission checks, logging, formatting helpers.
    All path operations enforce the C:\Users boundary strictly.
#>

Set-StrictMode -Version Latest

# ─── Constants ────────────────────────────────────────────────────────────────
$script:ALLOWED_ROOT     = 'C:\Users'
$script:HARD_EXCLUDES    = @(
    'C:\Windows',
    'C:\Program Files',
    'C:\Program Files (x86)',
    'C:\ProgramData'
)
$script:APPDATA_EXCLUDES = @('AppData\Local', 'AppData\LocalLow', 'AppData\Roaming')
$script:TEMP_EXCLUDES    = @('Temp', 'INetCache')
$script:LogPath          = $null

# ─── Path Validation ──────────────────────────────────────────────────────────

function Test-AllowedPath {
    <#
    .SYNOPSIS
        Returns $true if the path is inside C:\Users and not in a hard-excluded zone.
    .PARAMETER Path
        The path to validate.
    .PARAMETER Resolved
        If $true, resolve symlinks/junctions before validating.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [switch]$Resolved
    )

    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }

    $check = $Path.TrimEnd('\')

    # Resolve real path to guard against symlinks/junctions leaving C:\Users
    if ($Resolved) {
        try {
            $realPath = (Get-Item -LiteralPath $check -Force -ErrorAction Stop).FullName
            if ($realPath) { $check = $realPath.TrimEnd('\') }
        }
        catch { <# path doesn't exist yet, use as-is #> }
    }

    $checkLower = $check.ToLowerInvariant()

    # Must be inside C:\Users
    $allowedLower = $script:ALLOWED_ROOT.ToLowerInvariant()
    if (-not ($checkLower -eq $allowedLower -or $checkLower.StartsWith("$allowedLower\"))) {
        return $false
    }

    # Must not be in hard-excluded zones
    foreach ($excl in $script:HARD_EXCLUDES) {
        $exclLower = $excl.ToLowerInvariant()
        if ($checkLower -eq $exclLower -or $checkLower.StartsWith("$exclLower\")) {
            return $false
        }
    }

    return $true
}

function Test-IsAppDataPath {
    <#
    .SYNOPSIS
        Returns $true if the path is inside an AppData or Temp sub-tree.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Path)

    $lower = $Path.ToLowerInvariant()

    foreach ($sub in $script:APPDATA_EXCLUDES) {
        if ($lower -match [regex]::Escape($sub.ToLowerInvariant())) { return $true }
    }
    foreach ($tmp in $script:TEMP_EXCLUDES) {
        # Only exclude if it's directly under a user profile AppData path
        if ($lower -match "\\appdata\\.*\\$([regex]::Escape($tmp.ToLowerInvariant()))") { return $true }
    }
    return $false
}

function Get-SafeChildren {
    <#
    .SYNOPSIS
        Returns child directories of $Path that pass all scope checks.
    .PARAMETER Path
        Parent directory.
    .PARAMETER ErrorAccumulator
        A [System.Collections.Concurrent.ConcurrentBag[string]] to collect error paths.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [System.Collections.Concurrent.ConcurrentBag[string]]$ErrorAccumulator
    )

    try {
        $children = Get-ChildItem -LiteralPath $Path -Directory -Force -ErrorAction Stop
    }
    catch {
        if ($null -ne $ErrorAccumulator) { $ErrorAccumulator.Add($Path) }
        return @()
    }

    $safe = foreach ($child in $children) {
        # Skip reparse points (symlinks/junctions)
        if ($child.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { continue }

        $fullPath = $child.FullName

        # Re-validate resolved path is still inside C:\Users
        if (-not (Test-AllowedPath -Path $fullPath -Resolved)) { continue }

        # Skip AppData and temp sub-trees
        if (Test-IsAppDataPath -Path $fullPath) { continue }

        $child
    }

    return @($safe)
}

# ─── Logging ──────────────────────────────────────────────────────────────────

function Initialize-Log {
    <#
    .SYNOPSIS
        Sets the log file path for the session.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Directory)

    if (-not (Test-AllowedPath -Path $Directory)) {
        throw "Log directory must be inside C:\Users. Got: $Directory"
    }

    $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $script:LogPath = Join-Path $Directory "DiskLensPS_$stamp.json"
    Write-Verbose "Log initialized: $script:LogPath"
}

function Write-DiskLog {
    <#
    .SYNOPSIS
        Appends a structured log entry (JSON line) to the session log file.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Action,
        [string]$Source,
        [string]$Destination,
        [string]$Details,
        [ValidateSet('Info','Warning','Error')][string]$Level = 'Info'
    )

    $entry = [ordered]@{
        timestamp   = (Get-Date -Format 'o')
        level       = $Level
        action      = $Action
        source      = $Source
        destination = $Destination
        details     = $Details
    }

    $line = $entry | ConvertTo-Json -Compress
    if ($script:LogPath) {
        Add-Content -LiteralPath $script:LogPath -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue
    }
}

# ─── Formatting Helpers ───────────────────────────────────────────────────────

function Format-FileSize {
    <#
    .SYNOPSIS
        Returns a human-readable file size string (B, KB, MB, GB, TB).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][long]$Bytes)

    switch ($Bytes) {
        { $_ -ge 1TB } { return "{0:N2} TB" -f ($_ / 1TB) }
        { $_ -ge 1GB } { return "{0:N2} GB" -f ($_ / 1GB) }
        { $_ -ge 1MB } { return "{0:N2} MB" -f ($_ / 1MB) }
        { $_ -ge 1KB } { return "{0:N2} KB" -f ($_ / 1KB) }
        default        { return "$_ B" }
    }
}

function Get-SizeColor {
    <#
    .SYNOPSIS
        Returns a WPF-compatible hex color string based on size thresholds.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][long]$Bytes)

    if ($Bytes -ge 1GB)  { return '#E74C3C' }   # Red   >= 1 GB
    if ($Bytes -ge 100MB){ return '#E67E22' }   # Orange >= 100 MB
    if ($Bytes -ge 10MB) { return '#F1C40F' }   # Yellow >= 10 MB
    return '#2ECC71'                             # Green  < 10 MB
}

# ─── Dependency / Environment Checks ─────────────────────────────────────────

function Initialize-Dependencies {
    <#
    .SYNOPSIS
        Validates the runtime environment (PS7+, .NET WPF, no mandatory external modules).
    .OUTPUTS
        Hashtable with keys: OK (bool), Messages (string[])
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()

    $messages = [System.Collections.Generic.List[string]]::new()
    $ok = $true

    # PowerShell 7+
    if ($PSVersionTable.PSVersion.Major -lt 7) {
        $messages.Add("ERROR: PowerShell 7+ required. Current: $($PSVersionTable.PSVersion)")
        $ok = $false
    }
    else {
        $messages.Add("OK: PowerShell $($PSVersionTable.PSVersion)")
    }

    # .NET / WPF availability
    try {
        $null = [System.Windows.Window]
        $messages.Add("OK: WPF (.NET) available")
    }
    catch {
        $messages.Add("ERROR: WPF not available. Ensure .NET Desktop Runtime is installed.")
        $ok = $false
    }

    # Crypto (SHA-256) — built into .NET
    try {
        $null = [System.Security.Cryptography.SHA256]::Create()
        $messages.Add("OK: SHA-256 cryptography available")
    }
    catch {
        $messages.Add("ERROR: SHA-256 not available: $_")
        $ok = $false
    }

    # C:\Users root accessible
    if (Test-Path -LiteralPath $script:ALLOWED_ROOT -PathType Container) {
        $messages.Add("OK: $($script:ALLOWED_ROOT) accessible")
    }
    else {
        $messages.Add("WARNING: $($script:ALLOWED_ROOT) not accessible — limited functionality")
    }

    return @{ OK = $ok; Messages = $messages.ToArray() }
}

# ─── Exports ──────────────────────────────────────────────────────────────────
Export-ModuleMember -Function @(
    'Test-AllowedPath',
    'Test-IsAppDataPath',
    'Get-SafeChildren',
    'Initialize-Log',
    'Write-DiskLog',
    'Format-FileSize',
    'Get-SizeColor',
    'Initialize-Dependencies'
)
Export-ModuleMember -Variable @('ALLOWED_ROOT')

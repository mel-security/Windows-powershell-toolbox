#Requires -Version 7.0
<#
.SYNOPSIS
    Duplicates.psm1 - Duplicate file detection and safe removal for DiskLensPS
.DESCRIPTION
    Find exact duplicates (same size + SHA-256), group them, move or delete
    safely with dry-run support and structured logging.
    All operations are strictly bounded to C:\Users.
#>

Set-StrictMode -Version Latest
using namespace System.Collections.Concurrent
using namespace System.IO
using namespace System.Security.Cryptography

# ─── Public: Find-DuplicatesByHash ───────────────────────────────────────────

function Find-DuplicatesByHash {
    <#
    .SYNOPSIS
        Finds exact duplicate files (same size AND SHA-256) under $RootPath.
    .PARAMETER RootPath
        Directory inside C:\Users to scan.
    .PARAMETER MinSizeBytes
        Skip files smaller than this threshold (default 1 byte — skip empty).
    .PARAMETER CancellationToken
        Optional CancellationToken.
    .PARAMETER ErrorAccumulator
        ConcurrentBag[string] for error paths.
    .PARAMETER ProgressAction
        ScriptBlock called with (phase, current, total).
    .OUTPUTS
        Array of duplicate groups:
        [PSCustomObject]{ Hash, SizeBytes, Files=[PSCustomObject[]{ FullPath, Name, ... }] }
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RootPath,
        [long]$MinSizeBytes = 1,
        [System.Threading.CancellationToken]$CancellationToken = [System.Threading.CancellationToken]::None,
        [ConcurrentBag[string]]$ErrorAccumulator,
        [scriptblock]$ProgressAction
    )

    if (-not (Test-AllowedPath -Path $RootPath -Resolved)) {
        throw "Chemin non autorisé. Analyse limitée à C:\Users. Reçu: $RootPath"
    }

    # ── Phase 1: Collect all files within scope ──
    if ($ProgressAction) { & $ProgressAction 'collect' 0 0 }

    $allFiles = Collect-ScopedFiles `
        -RootPath         $RootPath `
        -MinSizeBytes     $MinSizeBytes `
        -CancellationToken $CancellationToken `
        -ErrorAccumulator $ErrorAccumulator

    if ($CancellationToken.IsCancellationRequested) { return @() }

    # ── Phase 2: Group by size (cheap, no I/O beyond stat) ──
    if ($ProgressAction) { & $ProgressAction 'group_size' 0 $allFiles.Count }

    $bySize = $allFiles | Group-Object -Property SizeBytes |
              Where-Object { $_.Count -ge 2 }

    if (-not $bySize) { return @() }

    $candidates = $bySize | ForEach-Object { $_.Group }

    # ── Phase 3: Hash only size-duplicate candidates ──
    $total    = $candidates.Count
    $done     = 0
    $hashDict = [ConcurrentDictionary[string, System.Collections.Generic.List[PSCustomObject]]]::new()

    foreach ($fileObj in $candidates) {
        if ($CancellationToken.IsCancellationRequested) { break }
        $done++

        if ($ProgressAction) { & $ProgressAction 'hash' $done $total }

        $hash = Get-FileHashStreaming -Path $fileObj.FullPath -ErrorAccumulator $ErrorAccumulator
        if ($null -eq $hash) { continue }

        $key  = "$($fileObj.SizeBytes)|$hash"
        $list = $hashDict.GetOrAdd($key, [System.Collections.Generic.List[PSCustomObject]]::new())
        [void]$list.Add($fileObj)
    }

    # ── Phase 4: Filter groups with >= 2 files ──
    $groups = foreach ($kvp in $hashDict.GetEnumerator()) {
        if ($kvp.Value.Count -ge 2) {
            $firstFile = $kvp.Value[0]
            [PSCustomObject]@{
                Hash             = ($kvp.Key -split '\|')[1]
                SizeBytes        = $firstFile.SizeBytes
                Files            = $kvp.Value.ToArray()
                WasteBytes       = $firstFile.SizeBytes * ($kvp.Value.Count - 1)
                DuplicateCount   = $kvp.Value.Count - 1
            }
        }
    }

    return @($groups | Sort-Object -Property WasteBytes -Descending)
}

# ─── Internal: Collect-ScopedFiles ───────────────────────────────────────────

function Collect-ScopedFiles {
    [CmdletBinding()]
    param(
        [string]$RootPath,
        [long]$MinSizeBytes,
        [System.Threading.CancellationToken]$CancellationToken,
        [ConcurrentBag[string]]$ErrorAccumulator
    )

    $result = [System.Collections.Generic.List[PSCustomObject]]::new()
    $stack  = [System.Collections.Generic.Stack[string]]::new()
    $stack.Push($RootPath)

    while ($stack.Count -gt 0) {
        if ($CancellationToken.IsCancellationRequested) { break }

        $current = $stack.Pop()

        try {
            $files = Get-ChildItem -LiteralPath $current -File -Force -ErrorAction Stop
            foreach ($f in $files) {
                if ($f.Length -lt $MinSizeBytes) { continue }
                # Skip reparse-pointed files
                if ($f.Attributes -band [FileAttributes]::ReparsePoint) { continue }

                $result.Add([PSCustomObject]@{
                    FullPath      = $f.FullName
                    Name          = $f.Name
                    SizeBytes     = $f.Length
                    LastWriteTime = $f.LastWriteTime
                    Extension     = $f.Extension.ToLowerInvariant()
                    Directory     = $f.DirectoryName
                })
            }
        }
        catch {
            if ($ErrorAccumulator) { $ErrorAccumulator.Add($current) }
        }

        $subDirs = Get-SafeChildren -Path $current -ErrorAccumulator $ErrorAccumulator
        foreach ($sub in $subDirs) { $stack.Push($sub.FullName) }
    }

    return $result.ToArray()
}

# ─── Internal: Get-FileHashStreaming ─────────────────────────────────────────

function Get-FileHashStreaming {
    <#
    .SYNOPSIS
        Computes SHA-256 of a file using streaming (no full RAM load).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [ConcurrentBag[string]]$ErrorAccumulator
    )

    try {
        $sha256 = [SHA256]::Create()
        $stream = [File]::Open($Path, [FileMode]::Open, [FileAccess]::Read, [FileShare]::ReadWrite)
        try {
            $hashBytes = $sha256.ComputeHash($stream)
            return [BitConverter]::ToString($hashBytes).Replace('-', '').ToLowerInvariant()
        }
        finally {
            $stream.Dispose()
            $sha256.Dispose()
        }
    }
    catch {
        if ($ErrorAccumulator) { $ErrorAccumulator.Add($Path) }
        return $null
    }
}

# ─── Public: Move-DuplicateGroup ─────────────────────────────────────────────

function Move-DuplicateGroup {
    <#
    .SYNOPSIS
        Moves all duplicates (except one original) into a staging folder.
    .PARAMETER Group
        A duplicate group from Find-DuplicatesByHash.
    .PARAMETER StagingRoot
        Parent folder for staging (must be inside C:\Users).
        A timestamped sub-folder will be created automatically.
    .PARAMETER DryRun
        If $true, simulate without moving files.
    .PARAMETER OriginalSelector
        'Oldest' (keep oldest file — default) or 'Newest' or 'First'.
    .OUTPUTS
        [PSCustomObject]{ Moved=string[], Kept=string, Errors=string[], StagingFolder=string }
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][PSCustomObject]$Group,
        [Parameter(Mandatory)][string]$StagingRoot,
        [switch]$DryRun,
        [ValidateSet('Oldest','Newest','First')][string]$OriginalSelector = 'Oldest'
    )

    if (-not (Test-AllowedPath -Path $StagingRoot)) {
        throw "StagingRoot doit être dans C:\Users. Reçu: $StagingRoot"
    }

    # Select which file to keep
    $files  = $Group.Files
    $keeper = switch ($OriginalSelector) {
        'Oldest' { $files | Sort-Object LastWriteTime | Select-Object -First 1 }
        'Newest' { $files | Sort-Object LastWriteTime -Descending | Select-Object -First 1 }
        'First'  { $files[0] }
    }

    $toMove = $files | Where-Object { $_.FullPath -ne $keeper.FullPath }

    # Create staging sub-folder
    $stamp         = Get-Date -Format 'yyyyMMdd_HHmmss'
    $stagingFolder = Join-Path $StagingRoot "_Duplicates_$stamp"
    $moved         = @()
    $errors        = @()

    if (-not $DryRun) {
        try {
            $null = New-Item -Path $stagingFolder -ItemType Directory -Force -ErrorAction Stop
        }
        catch {
            return [PSCustomObject]@{
                Moved         = @()
                Kept          = $keeper.FullPath
                Errors        = @("Cannot create staging folder: $stagingFolder — $_")
                StagingFolder = $stagingFolder
                DryRun        = $DryRun.IsPresent
            }
        }
    }

    foreach ($dup in $toMove) {
        # Verify source is still in allowed path
        if (-not (Test-AllowedPath -Path $dup.FullPath)) {
            $errors += "Chemin non autorisé ignoré: $($dup.FullPath)"
            continue
        }

        $dest = Join-Path $stagingFolder $dup.Name
        # Handle name collisions in staging folder
        if ((Test-Path -LiteralPath $dest) -or $moved -contains $dest) {
            $base  = [Path]::GetFileNameWithoutExtension($dup.Name)
            $ext   = [Path]::GetExtension($dup.Name)
            $dest  = Join-Path $stagingFolder "${base}_$(Get-Random)${ext}"
        }

        if ($DryRun) {
            $moved += "[DryRun] $($dup.FullPath) -> $dest"
        }
        else {
            try {
                Move-Item -LiteralPath $dup.FullPath -Destination $dest -Force -ErrorAction Stop
                $moved += $dup.FullPath
                Write-DiskLog -Action 'Move' -Source $dup.FullPath -Destination $dest -Level 'Info'
            }
            catch {
                $errors += "Move failed: $($dup.FullPath) — $_"
                Write-DiskLog -Action 'MoveError' -Source $dup.FullPath -Details "$_" -Level 'Error'
            }
        }
    }

    return [PSCustomObject]@{
        Moved         = $moved
        Kept          = $keeper.FullPath
        Errors        = $errors
        StagingFolder = $stagingFolder
        DryRun        = $DryRun.IsPresent
    }
}

# ─── Public: Remove-DuplicatesSafely ─────────────────────────────────────────

function Remove-DuplicatesSafely {
    <#
    .SYNOPSIS
        Deletes duplicate files (all but one original) with dry-run and Recycle Bin support.
    .PARAMETER Groups
        Array of duplicate groups from Find-DuplicatesByHash.
    .PARAMETER DryRun
        If $true, simulate without deleting.
    .PARAMETER UseRecycleBin
        If $true, attempt to send files to the Recycle Bin first; fall back to deletion.
    .PARAMETER OriginalSelector
        Which file to keep per group (default: Oldest).
    .OUTPUTS
        [PSCustomObject]{ Deleted=string[], Kept=string[], Errors=string[], BytesFreed=long }
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][PSCustomObject[]]$Groups,
        [switch]$DryRun,
        [switch]$UseRecycleBin,
        [ValidateSet('Oldest','Newest','First')][string]$OriginalSelector = 'Oldest'
    )

    $deleted    = [System.Collections.Generic.List[string]]::new()
    $kept       = [System.Collections.Generic.List[string]]::new()
    $errors     = [System.Collections.Generic.List[string]]::new()
    $bytesFreed = 0L

    foreach ($group in $Groups) {
        $files  = $group.Files
        $keeper = switch ($OriginalSelector) {
            'Oldest' { $files | Sort-Object LastWriteTime | Select-Object -First 1 }
            'Newest' { $files | Sort-Object LastWriteTime -Descending | Select-Object -First 1 }
            'First'  { $files[0] }
        }
        $kept.Add($keeper.FullPath)

        $toDelete = $files | Where-Object { $_.FullPath -ne $keeper.FullPath }

        foreach ($dup in $toDelete) {
            if (-not (Test-AllowedPath -Path $dup.FullPath)) {
                $errors.Add("Chemin non autorisé ignoré: $($dup.FullPath)")
                continue
            }

            if ($DryRun) {
                $deleted.Add("[DryRun] $($dup.FullPath)")
                $bytesFreed += $dup.SizeBytes
                continue
            }

            if (-not $PSCmdlet.ShouldProcess($dup.FullPath, 'Delete duplicate')) { continue }

            $success = $false

            # Try Recycle Bin first
            if ($UseRecycleBin) {
                try {
                    Add-Type -AssemblyName Microsoft.VisualBasic -ErrorAction Stop
                    [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile(
                        $dup.FullPath,
                        [Microsoft.VisualBasic.FileIO.UIOption]::OnlyErrorDialogs,
                        [Microsoft.VisualBasic.FileIO.RecycleOption]::SendToRecycleBin
                    )
                    $success = $true
                    Write-DiskLog -Action 'Recycle' -Source $dup.FullPath -Level 'Info'
                }
                catch {
                    # Fall through to direct delete
                }
            }

            if (-not $success) {
                try {
                    Remove-Item -LiteralPath $dup.FullPath -Force -ErrorAction Stop
                    $success = $true
                    Write-DiskLog -Action 'Delete' -Source $dup.FullPath -Level 'Info'
                }
                catch {
                    $errors.Add("Delete failed: $($dup.FullPath) — $_")
                    Write-DiskLog -Action 'DeleteError' -Source $dup.FullPath -Details "$_" -Level 'Error'
                }
            }

            if ($success) {
                $deleted.Add($dup.FullPath)
                $bytesFreed += $dup.SizeBytes
            }
        }
    }

    return [PSCustomObject]@{
        Deleted    = $deleted.ToArray()
        Kept       = $kept.ToArray()
        Errors     = $errors.ToArray()
        BytesFreed = $bytesFreed
        DryRun     = $DryRun.IsPresent
    }
}

# ─── Public: Start-DuplicateScanAsync ────────────────────────────────────────

function Start-DuplicateScanAsync {
    <#
    .SYNOPSIS
        Launches duplicate scan in a background runspace.
    .PARAMETER RootPath
        Directory to scan.
    .PARAMETER OnComplete
        ScriptBlock called when done, receives (groups, errorBag).
    .PARAMETER OnProgress
        ScriptBlock called with (phase, current, total).
    .PARAMETER OnError
        ScriptBlock called if scan throws.
    .OUTPUTS
        Hashtable { Runspace, PowerShell, AsyncResult, CancellationTokenSource }
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RootPath,
        [Parameter(Mandatory)][scriptblock]$OnComplete,
        [scriptblock]$OnProgress,
        [scriptblock]$OnError
    )

    $cts = [System.Threading.CancellationTokenSource]::new()
    $rs  = [runspacefactory]::CreateRunspace()
    $rs.ApartmentState = 'STA'
    $rs.ThreadOptions  = 'ReuseThread'
    $rs.Open()

    $rs.SessionStateProxy.SetVariable('_rootPath',   $RootPath)
    $rs.SessionStateProxy.SetVariable('_cts',        $cts)
    $rs.SessionStateProxy.SetVariable('_onComplete', $OnComplete)
    $rs.SessionStateProxy.SetVariable('_onProgress', $OnProgress)
    $rs.SessionStateProxy.SetVariable('_onError',    $OnError)
    $rs.SessionStateProxy.SetVariable('_moduleDir',  $PSScriptRoot)

    $ps = [PowerShell]::Create()
    $ps.Runspace = $rs
    $null = $ps.AddScript({
        Import-Module (Join-Path $_moduleDir 'Utils.psm1')      -Force
        Import-Module (Join-Path $_moduleDir 'Duplicates.psm1') -Force

        $errBag = [System.Collections.Concurrent.ConcurrentBag[string]]::new()
        try {
            $groups = Find-DuplicatesByHash `
                -RootPath          $_rootPath `
                -CancellationToken $_cts.Token `
                -ErrorAccumulator  $errBag `
                -ProgressAction    $_onProgress

            if ($_onComplete) { & $_onComplete $groups $errBag }
        }
        catch {
            if ($_onError) { & $_onError $_ }
        }
    })

    $asyncResult = $ps.BeginInvoke()

    return @{
        Runspace                = $rs
        PowerShell              = $ps
        AsyncResult             = $asyncResult
        CancellationTokenSource = $cts
    }
}

function Stop-DuplicateScan {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$ScanHandle)
    try { $ScanHandle.CancellationTokenSource.Cancel() } catch {}
    try { $ScanHandle.PowerShell.Stop()                } catch {}
    try { $ScanHandle.Runspace.Close()                 } catch {}
    try { $ScanHandle.PowerShell.Dispose()             } catch {}
    try { $ScanHandle.Runspace.Dispose()               } catch {}
    try { $ScanHandle.CancellationTokenSource.Dispose()} catch {}
}

# ─── Exports ──────────────────────────────────────────────────────────────────
Export-ModuleMember -Function @(
    'Find-DuplicatesByHash',
    'Move-DuplicateGroup',
    'Remove-DuplicatesSafely',
    'Start-DuplicateScanAsync',
    'Stop-DuplicateScan'
)

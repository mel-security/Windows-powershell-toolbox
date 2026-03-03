#Requires -Version 7.0
<#
.SYNOPSIS
    Scan.psm1 - Folder tree scanning for DiskLensPS
.DESCRIPTION
    Recursive folder size calculation, largest-file lookup, and async scan
    support — all constrained to the C:\Users boundary.
#>

Set-StrictMode -Version Latest
using namespace System.Collections.Concurrent
using namespace System.Threading

# ─── Public: Get-FolderSizes ──────────────────────────────────────────────────

function Get-FolderSizes {
    <#
    .SYNOPSIS
        Returns the direct children of $RootPath with their total recursive sizes.
    .PARAMETER RootPath
        Path inside C:\Users to scan.
    .PARAMETER CancellationToken
        Optional CancellationToken to abort the scan.
    .PARAMETER ErrorAccumulator
        ConcurrentBag[string] collecting paths that raised access-denied / errors.
    .PARAMETER ProgressAction
        ScriptBlock called with (currentPath, filesScanned) for UI progress.
    .OUTPUTS
        Array of [PSCustomObject]{ Name, FullPath, SizeBytes, FileCount }
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RootPath,
        [System.Threading.CancellationToken]$CancellationToken = [System.Threading.CancellationToken]::None,
        [ConcurrentBag[string]]$ErrorAccumulator,
        [scriptblock]$ProgressAction
    )

    # Validate path is inside C:\Users
    if (-not (Test-AllowedPath -Path $RootPath -Resolved)) {
        throw "Chemin non autorisé. Analyse limitée à C:\Users. Reçu: $RootPath"
    }

    $results = [System.Collections.Generic.List[PSCustomObject]]::new()

    # Get immediate child folders (already filtered by Get-SafeChildren)
    $children = Get-SafeChildren -Path $RootPath -ErrorAccumulator $ErrorAccumulator

    foreach ($child in $children) {
        if ($CancellationToken.IsCancellationRequested) { break }

        $size, $count = Measure-FolderSize `
            -Path $child.FullName `
            -CancellationToken $CancellationToken `
            -ErrorAccumulator $ErrorAccumulator `
            -ProgressAction $ProgressAction

        $results.Add([PSCustomObject]@{
            Name      = $child.Name
            FullPath  = $child.FullName
            SizeBytes = $size
            FileCount = $count
        })
    }

    # Also include loose files in the root (not inside sub-folders)
    $rootFileSize = 0L
    $rootFileCount = 0
    try {
        $rootFiles = Get-ChildItem -LiteralPath $RootPath -File -Force -ErrorAction Stop
        foreach ($f in $rootFiles) {
            $rootFileSize  += $f.Length
            $rootFileCount++
        }
    }
    catch {
        if ($null -ne $ErrorAccumulator) { $ErrorAccumulator.Add($RootPath) }
    }

    if ($rootFileCount -gt 0) {
        $results.Add([PSCustomObject]@{
            Name      = "[Fichiers racine]"
            FullPath  = $RootPath
            SizeBytes = $rootFileSize
            FileCount = $rootFileCount
        })
    }

    return $results | Sort-Object -Property SizeBytes -Descending
}

# ─── Internal: Measure-FolderSize ─────────────────────────────────────────────

function Measure-FolderSize {
    <#
    .SYNOPSIS
        Recursively sums file sizes under $Path, respecting scope restrictions.
    .OUTPUTS
        [long]totalBytes, [int]fileCount  (returned as array)
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [System.Threading.CancellationToken]$CancellationToken,
        [ConcurrentBag[string]]$ErrorAccumulator,
        [scriptblock]$ProgressAction
    )

    $totalBytes = 0L
    $fileCount  = 0

    $stack = [System.Collections.Generic.Stack[string]]::new()
    $stack.Push($Path)

    while ($stack.Count -gt 0) {
        if ($CancellationToken.IsCancellationRequested) { break }

        $current = $stack.Pop()

        # Progress callback
        if ($null -ne $ProgressAction) {
            & $ProgressAction $current $fileCount
        }

        # Enumerate files
        try {
            $files = Get-ChildItem -LiteralPath $current -File -Force -ErrorAction Stop
            foreach ($f in $files) {
                $totalBytes += $f.Length
                $fileCount++
            }
        }
        catch {
            if ($null -ne $ErrorAccumulator) { $ErrorAccumulator.Add($current) }
        }

        # Enumerate sub-directories (safe children only)
        $subDirs = Get-SafeChildren -Path $current -ErrorAccumulator $ErrorAccumulator
        foreach ($sub in $subDirs) {
            $stack.Push($sub.FullName)
        }
    }

    return $totalBytes, $fileCount
}

# ─── Public: Get-LargestFiles ─────────────────────────────────────────────────

function Get-LargestFiles {
    <#
    .SYNOPSIS
        Returns the Top-N largest files under $RootPath.
    .PARAMETER RootPath
        Directory inside C:\Users to search.
    .PARAMETER Top
        How many files to return (default 20).
    .PARAMETER CancellationToken
        Optional CancellationToken.
    .PARAMETER ErrorAccumulator
        ConcurrentBag[string] for error paths.
    .OUTPUTS
        Array of [PSCustomObject]{ Name, FullPath, SizeBytes, Extension, LastWriteTime }
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RootPath,
        [int]$Top = 20,
        [System.Threading.CancellationToken]$CancellationToken = [System.Threading.CancellationToken]::None,
        [ConcurrentBag[string]]$ErrorAccumulator
    )

    if (-not (Test-AllowedPath -Path $RootPath -Resolved)) {
        throw "Chemin non autorisé. Analyse limitée à C:\Users. Reçu: $RootPath"
    }

    $heap = [System.Collections.Generic.SortedList[long, PSCustomObject]]::new()
    $minSize = 0L

    $stack = [System.Collections.Generic.Stack[string]]::new()
    $stack.Push($RootPath)

    while ($stack.Count -gt 0) {
        if ($CancellationToken.IsCancellationRequested) { break }

        $current = $stack.Pop()

        try {
            $files = Get-ChildItem -LiteralPath $current -File -Force -ErrorAction Stop
            foreach ($f in $files) {
                if ($f.Length -gt $minSize -or $heap.Count -lt $Top) {
                    # Use size as key — add small tiebreaker to avoid key collisions
                    $key = $f.Length
                    while ($heap.ContainsKey($key)) { $key-- }

                    $heap.Add($key, [PSCustomObject]@{
                        Name          = $f.Name
                        FullPath      = $f.FullName
                        SizeBytes     = $f.Length
                        Extension     = $f.Extension.ToLowerInvariant()
                        LastWriteTime = $f.LastWriteTime
                    })

                    if ($heap.Count -gt $Top) {
                        $heap.RemoveAt(0)   # Remove smallest
                        $minSize = $heap.Keys[0]
                    }
                }
            }
        }
        catch {
            if ($null -ne $ErrorAccumulator) { $ErrorAccumulator.Add($current) }
        }

        $subDirs = Get-SafeChildren -Path $current -ErrorAccumulator $ErrorAccumulator
        foreach ($sub in $subDirs) { $stack.Push($sub.FullName) }
    }

    # Return descending order (largest first)
    $sorted = $heap.Values | Sort-Object -Property SizeBytes -Descending
    return $sorted
}

# ─── Public: Start-FolderScanAsync ────────────────────────────────────────────

function Start-FolderScanAsync {
    <#
    .SYNOPSIS
        Launches folder-size scan in a background runspace and returns a handle.
    .PARAMETER RootPath
        Directory inside C:\Users to scan.
    .PARAMETER OnComplete
        ScriptBlock called on the UI thread when scan finishes, receives results.
    .PARAMETER OnProgress
        ScriptBlock called periodically with (currentPath, fileCount).
    .PARAMETER OnError
        ScriptBlock called if the scan throws.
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

    $rs = [runspacefactory]::CreateRunspace()
    $rs.ApartmentState = 'STA'
    $rs.ThreadOptions  = 'ReuseThread'
    $rs.Open()

    # Pass module path so the runspace can import it
    $rs.SessionStateProxy.SetVariable('_rootPath',    $RootPath)
    $rs.SessionStateProxy.SetVariable('_cts',         $cts)
    $rs.SessionStateProxy.SetVariable('_onComplete',  $OnComplete)
    $rs.SessionStateProxy.SetVariable('_onProgress',  $OnProgress)
    $rs.SessionStateProxy.SetVariable('_onError',     $OnError)
    $rs.SessionStateProxy.SetVariable('_moduleDir',   $PSScriptRoot)

    $ps = [PowerShell]::Create()
    $ps.Runspace = $rs

    $null = $ps.AddScript({
        Import-Module (Join-Path $_moduleDir 'Utils.psm1')  -Force
        Import-Module (Join-Path $_moduleDir 'Scan.psm1')   -Force

        $errBag = [System.Collections.Concurrent.ConcurrentBag[string]]::new()

        try {
            $progressSb = if ($_onProgress) { $_onProgress } else { $null }

            $results = Get-FolderSizes `
                -RootPath          $_rootPath `
                -CancellationToken $_cts.Token `
                -ErrorAccumulator  $errBag `
                -ProgressAction    $progressSb

            $largeFiles = Get-LargestFiles `
                -RootPath          $_rootPath `
                -Top               20 `
                -CancellationToken $_cts.Token `
                -ErrorAccumulator  $errBag

            if ($_onComplete) {
                & $_onComplete $results $largeFiles $errBag
            }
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

function Stop-FolderScan {
    <#
    .SYNOPSIS
        Cancels and cleans up a scan handle returned by Start-FolderScanAsync.
    #>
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
    'Get-FolderSizes',
    'Get-LargestFiles',
    'Start-FolderScanAsync',
    'Stop-FolderScan',
    'Measure-FolderSize'
)

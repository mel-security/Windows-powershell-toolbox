#Requires -Version 7.0
<#
.SYNOPSIS
    DiskLensPS — Disk space analyser & duplicate finder for Windows (C:\Users scope)
.DESCRIPTION
    Mode 1 : Folder tree + pie chart + drill-down zoom
    Mode 2 : Exact duplicates (size + SHA-256) with safe move / purge

    SCOPE: Strictly limited to C:\Users. AppData, system folders and
           reparse points are always excluded.
.NOTES
    Run with:  pwsh -STA -File DiskLensPS.ps1
    Requires:  PowerShell 7+, .NET Desktop Runtime (for WPF)
#>

[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ── Resolve module/UI paths ─────────────────────────────────────────────────
$script:Root   = $PSScriptRoot
$script:SrcDir = Join-Path $Root 'src'
$script:UiDir  = Join-Path $Root 'ui'

# ── Load modules ─────────────────────────────────────────────────────────────
foreach ($mod in @('Utils', 'Scan', 'Duplicates')) {
    $modPath = Join-Path $script:SrcDir "$mod.psm1"
    if (-not (Test-Path $modPath)) {
        Write-Error "Module introuvable : $modPath"
        exit 1
    }
    Import-Module $modPath -Force -Global
}

# ── Environment check ────────────────────────────────────────────────────────
$check = Initialize-Dependencies
if (-not $check.OK) {
    $msg = ($check.Messages | Where-Object { $_ -match '^ERROR' }) -join "`n"
    [System.Windows.MessageBox]::Show(
        "Environnement incompatible:`n`n$msg",
        'DiskLensPS — Erreur démarrage',
        'OK', 'Error') | Out-Null
    exit 1
}

# ── Load WPF assemblies ──────────────────────────────────────────────────────
Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Windows.Forms   # For FolderBrowserDialog

# ── Pie chart palette ────────────────────────────────────────────────────────
$script:PieColors = @(
    '#89B4FA','#A6E3A1','#F38BA8','#F9E2AF','#CBA6F7',
    '#94E2D5','#FAB387','#EBA0AC','#74C7EC','#B4BEFE'
)

# ══════════════════════════════════════════════════════════════════════════════
#   HELPER FUNCTIONS
# ══════════════════════════════════════════════════════════════════════════════

function Show-FolderBrowser {
    <#
    .SYNOPSIS
        Opens a WinForms folder browser limited to C:\Users.
    .PARAMETER InitialPath
        Starting directory.
    .OUTPUTS
        Selected path or $null if cancelled / out of scope.
    #>
    param([string]$InitialPath = 'C:\Users')

    $dialog = [System.Windows.Forms.FolderBrowserDialog]@{
        Description         = 'Sélectionnez un dossier dans C:\Users'
        RootFolder          = 'Desktop'
        ShowNewFolderButton = $false
        SelectedPath        = $InitialPath
    }

    $result = $dialog.ShowDialog()
    if ($result -ne [System.Windows.Forms.DialogResult]::OK) { return $null }

    $selected = $dialog.SelectedPath
    if (-not (Test-AllowedPath -Path $selected -Resolved)) {
        [System.Windows.MessageBox]::Show(
            "Chemin non autorisé. Analyse limitée à C:\Users.`n`nSélectionné : $selected",
            'DiskLensPS — Chemin invalide', 'OK', 'Warning') | Out-Null
        return $null
    }
    return $selected
}

function Update-Breadcrumb {
    <#
    .SYNOPSIS
        Rebuilds the breadcrumb control for the given path.
    #>
    param([string]$Path)

    $panel = $script:Window.FindName('BreadcrumbPanel')
    $panel.Items.Clear()

    $parts = $Path.Split('\') | Where-Object { $_ -ne '' }
    $cumulative = ''
    foreach ($i in 0..($parts.Count - 1)) {
        $part  = $parts[$i]
        $cumulative += ($i -eq 0 ? "$part\" : "$part\")

        $captured = $cumulative.TrimEnd('\')

        $link = [System.Windows.Controls.Button]@{
            Content    = $part
            Background = [System.Windows.Media.Brushes]::Transparent
            BorderThickness = [System.Windows.Thickness]::new(0)
            Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#89B4FA')
            FontSize   = 12
            Cursor     = [System.Windows.Input.Cursors]::Hand
            Padding    = [System.Windows.Thickness]::new(2, 0, 2, 0)
        }
        $link.Add_Click({
            param($s, $e)
            if (Test-AllowedPath -Path $captured -Resolved) {
                $script:Window.FindName('TxtScanPath').Text = $captured
                Invoke-FolderScan -Path $captured
            }
        }.GetNewClosure())
        $panel.Items.Add($link)

        if ($i -lt $parts.Count - 1) {
            $sep = [System.Windows.Controls.TextBlock]@{
                Text       = ' › '
                Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#6C7086')
                FontSize   = 12
                VerticalAlignment = 'Center'
            }
            $panel.Items.Add($sep)
        }
    }
}

# ══════════════════════════════════════════════════════════════════════════════
#   PIE CHART DRAWING
# ══════════════════════════════════════════════════════════════════════════════

function Draw-PieChart {
    <#
    .SYNOPSIS
        Draws a pie chart on the WPF Canvas using Path arcs.
    .PARAMETER Items
        Array of [PSCustomObject]{ Name, SizeBytes, Percent }
    #>
    param([PSCustomObject[]]$Items)

    $canvas = $script:Window.FindName('PieCanvas')
    $legend = $script:Window.FindName('PieLegend')
    $canvas.Children.Clear()
    $legend.Items.Clear()

    if (-not $Items -or $Items.Count -eq 0) { return }

    $cx     = $canvas.Width  / 2
    $cy     = $canvas.Height / 2
    $radius = [Math]::Min($cx, $cy) - 10
    $start  = -90.0   # Top of circle

    $legendItems = [System.Collections.ObjectModel.ObservableCollection[PSCustomObject]]::new()

    $topN   = 9
    $main   = $Items | Select-Object -First $topN
    $others = $Items | Select-Object -Skip  $topN

    $otherSize = ($others | Measure-Object -Property SizeBytes -Sum).Sum
    $total     = ($Items  | Measure-Object -Property SizeBytes -Sum).Sum
    if ($total -eq 0) { return }

    $drawItems = [System.Collections.Generic.List[PSCustomObject]]::new()
    $colorIdx  = 0

    foreach ($item in $main) {
        $drawItems.Add([PSCustomObject]@{
            Label     = $item.Name
            SizeBytes = $item.SizeBytes
            Color     = $script:PieColors[$colorIdx % $script:PieColors.Count]
        })
        $colorIdx++
    }

    if ($otherSize -gt 0) {
        $drawItems.Add([PSCustomObject]@{
            Label     = 'Autres'
            SizeBytes = $otherSize
            Color     = '#45475A'
        })
    }

    foreach ($item in $drawItems) {
        $pct   = $item.SizeBytes / $total
        $angle = $pct * 360.0

        # Clamp very small slices to be visible
        if ($angle -lt 1) { $angle = 1 }

        $startRad = $start * [Math]::PI / 180.0
        $endRad   = ($start + $angle) * [Math]::PI / 180.0

        $x1 = $cx + $radius * [Math]::Cos($startRad)
        $y1 = $cy + $radius * [Math]::Sin($startRad)
        $x2 = $cx + $radius * [Math]::Cos($endRad)
        $y2 = $cy + $radius * [Math]::Sin($endRad)

        $largeArc = if ($angle -gt 180) { 1 } else { 0 }

        $pathData = "M $cx,$cy L $x1,$y1 A $radius,$radius 0 $largeArc,1 $x2,$y2 Z"

        $pathGeo  = [System.Windows.Media.PathGeometry]::Parse($pathData)
        $brush    = [System.Windows.Media.BrushConverter]::new().ConvertFromString($item.Color)
        $path     = [System.Windows.Shapes.Path]@{
            Data            = $pathGeo
            Fill            = $brush
            Stroke          = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#1E1E2E')
            StrokeThickness = 1.5
            Cursor          = [System.Windows.Input.Cursors]::Hand
            ToolTip         = "$($item.Label) — $(Format-FileSize $item.SizeBytes) ($("{0:P1}" -f $pct))"
        }

        # Click to drill down (zoom-in)
        $captured = $item
        $path.Add_MouseEnter({ param($s,$e) $s.StrokeThickness = 3 })
        $path.Add_MouseLeave({ param($s,$e) $s.StrokeThickness = 1.5 })
        $path.Add_MouseLeftButtonUp({
            param($s, $e)
            if ($captured.Label -ne 'Autres') {
                # Find matching folder in the list and drill down
                $match = $script:CurrentFolderItems |
                         Where-Object { $_.Name -eq $captured.Label } |
                         Select-Object -First 1
                if ($match -and (Test-AllowedPath -Path $match.FullPath -Resolved)) {
                    $script:Window.FindName('TxtScanPath').Text = $match.FullPath
                    Invoke-FolderScan -Path $match.FullPath
                }
            }
        }.GetNewClosure())

        $canvas.Children.Add($path) | Out-Null
        $start += $angle

        $legendItems.Add([PSCustomObject]@{
            Label = $item.Label
            Size  = Format-FileSize $item.SizeBytes
            Color = $item.Color
        })
    }

    $legend.ItemsSource = $legendItems
}

# ══════════════════════════════════════════════════════════════════════════════
#   MODE 1 — FOLDER SCAN
# ══════════════════════════════════════════════════════════════════════════════

$script:CurrentScanHandle   = $null
$script:CurrentFolderItems  = @()

function Invoke-FolderScan {
    param([string]$Path)

    if (-not (Test-AllowedPath -Path $Path -Resolved)) {
        [System.Windows.MessageBox]::Show(
            "Chemin non autorisé. Analyse limitée à C:\Users.`n`nChemin : $Path",
            'DiskLensPS', 'OK', 'Warning') | Out-Null
        return
    }

    # Cancel any running scan
    if ($script:CurrentScanHandle) {
        Stop-FolderScan -ScanHandle $script:CurrentScanHandle
        $script:CurrentScanHandle = $null
    }

    $window = $script:Window
    $dispatcher = $window.Dispatcher

    # Update UI state
    $window.FindName('BtnScan').IsEnabled       = $false
    $window.FindName('BtnCancelScan').IsEnabled = $true
    $window.FindName('ScanProgress').IsIndeterminate = $true
    $window.FindName('TxtScanStatus').Text       = 'Analyse en cours…'
    $window.FindName('TxtStatusBar').Text        = "Analyse : $Path"
    $window.FindName('TxtCurrentFolder').Text    = Split-Path $Path -Leaf
    Update-Breadcrumb -Path $Path

    $onProgress = {
        param($currentPath, $fileCount)
        $dispatcher.InvokeAsync({
            $window.FindName('TxtScanStatus').Text =
                "Analyse… $fileCount fichiers — $(Split-Path $currentPath -Leaf)"
        }, [System.Windows.Threading.DispatcherPriority]::Background) | Out-Null
    }

    $onComplete = {
        param($folderResults, $largeFiles, $errorBag)
        $dispatcher.Invoke({
            $script:CurrentFolderItems = $folderResults

            $totalBytes = ($folderResults | Measure-Object -Property SizeBytes -Sum).Sum

            # Build list view items
            $listItems = $folderResults | ForEach-Object {
                $pct = if ($totalBytes -gt 0) { $_.SizeBytes / $totalBytes } else { 0 }
                [PSCustomObject]@{
                    Name      = $_.Name
                    FullPath  = $_.FullPath
                    SizeBytes = $_.SizeBytes
                    SizeHuman = Format-FileSize $_.SizeBytes
                    FileCount = $_.FileCount
                    Percent   = '{0:P1}' -f $pct
                }
            }

            $window.FindName('FolderListView').ItemsSource = $listItems
            $window.FindName('TxtTotalSize').Text = "Total : $(Format-FileSize $totalBytes)"

            # Pie chart
            Draw-PieChart -Items $listItems

            # Large files list
            $lfItems = $largeFiles | ForEach-Object {
                [PSCustomObject]@{
                    Name          = $_.Name
                    SizeHuman     = Format-FileSize $_.SizeBytes
                    Extension     = $_.Extension
                    LastWriteTime = $_.LastWriteTime.ToString('yyyy-MM-dd HH:mm')
                    Directory     = $_.Directory
                }
            }
            $window.FindName('LargeFilesView').ItemsSource = $lfItems

            # Error count
            $errCount = $errorBag.Count
            $window.FindName('TxtErrorCount').Text =
                if ($errCount -gt 0) { "⚠ $errCount erreur(s) d'accès" } else { '' }

            # Reset controls
            $window.FindName('BtnScan').IsEnabled           = $true
            $window.FindName('BtnCancelScan').IsEnabled     = $false
            $window.FindName('ScanProgress').IsIndeterminate = $false
            $window.FindName('ScanProgress').Value           = 100
            $window.FindName('TxtScanStatus').Text           = "Terminé — $($listItems.Count) dossiers"
            $window.FindName('TxtStatusBar').Text            = "Analyse terminée : $Path"

            $script:CurrentScanHandle = $null
        })
    }

    $onError = {
        param($err)
        $dispatcher.Invoke({
            $window.FindName('BtnScan').IsEnabled            = $true
            $window.FindName('BtnCancelScan').IsEnabled      = $false
            $window.FindName('ScanProgress').IsIndeterminate  = $false
            $window.FindName('TxtScanStatus').Text            = "Erreur : $err"
            $script:CurrentScanHandle = $null
        })
    }

    $script:CurrentScanHandle = Start-FolderScanAsync `
        -RootPath   $Path `
        -OnComplete $onComplete `
        -OnProgress $onProgress `
        -OnError    $onError
}

# ══════════════════════════════════════════════════════════════════════════════
#   MODE 2 — DUPLICATES
# ══════════════════════════════════════════════════════════════════════════════

$script:CurrentDupHandle = $null
$script:DupGroups        = @()

function Invoke-DuplicateScan {
    param([string]$Path)

    if (-not (Test-AllowedPath -Path $Path -Resolved)) {
        [System.Windows.MessageBox]::Show(
            "Chemin non autorisé. Analyse limitée à C:\Users.`n`nChemin : $Path",
            'DiskLensPS', 'OK', 'Warning') | Out-Null
        return
    }

    if ($script:CurrentDupHandle) {
        Stop-DuplicateScan -ScanHandle $script:CurrentDupHandle
        $script:CurrentDupHandle = $null
    }

    $window     = $script:Window
    $dispatcher = $window.Dispatcher
    $script:DupGroups = @()

    $window.FindName('BtnDupScan').IsEnabled        = $false
    $window.FindName('BtnCancelDup').IsEnabled       = $true
    $window.FindName('BtnGatherDups').IsEnabled      = $false
    $window.FindName('BtnPurgeDups').IsEnabled       = $false
    $window.FindName('DupProgress').IsIndeterminate  = $true
    $window.FindName('TxtDupStatus').Text            = 'Collecte des fichiers…'
    $window.FindName('TxtDupGroups').Text            = '—'
    $window.FindName('TxtDupCount').Text             = '—'
    $window.FindName('TxtDupWaste').Text             = '—'
    $window.FindName('DupTreeView').Items.Clear()

    $phaseMap = @{
        collect    = 'Collecte des fichiers…'
        group_size = 'Regroupement par taille…'
        hash       = 'Calcul SHA-256…'
    }

    $onProgress = {
        param($phase, $current, $total)
        $dispatcher.InvokeAsync({
            $msg = $phaseMap[$phase] ?? $phase
            if ($total -gt 0) {
                $pct = [int](($current / $total) * 100)
                $window.FindName('DupProgress').IsIndeterminate = $false
                $window.FindName('DupProgress').Value           = $pct
                $msg += " ($current / $total)"
            }
            $window.FindName('TxtDupStatus').Text = $msg
        }, [System.Windows.Threading.DispatcherPriority]::Background) | Out-Null
    }

    $onComplete = {
        param($groups, $errorBag)
        $dispatcher.Invoke({
            $script:DupGroups = $groups

            $totalGroups = $groups.Count
            $totalDups   = ($groups | Measure-Object -Property DuplicateCount -Sum).Sum
            $totalWaste  = ($groups | Measure-Object -Property WasteBytes     -Sum).Sum

            $window.FindName('TxtDupGroups').Text = $totalGroups
            $window.FindName('TxtDupCount').Text  = $totalDups
            $window.FindName('TxtDupWaste').Text  = Format-FileSize $totalWaste

            # Build TreeView
            $tree = $window.FindName('DupTreeView')
            $tree.Items.Clear()

            foreach ($group in $groups) {
                $headerText = "[$($group.Files.Count) fichiers] — $(Format-FileSize $group.SizeBytes) chacun" +
                              " — Gaspillage : $(Format-FileSize $group.WasteBytes)" +
                              " — Hash: $($group.Hash.Substring(0,12))…"

                $parent = [System.Windows.Controls.TreeViewItem]@{
                    Header   = $headerText
                    Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#F9E2AF')
                    IsExpanded = $false
                }

                foreach ($file in $group.Files) {
                    $child = [System.Windows.Controls.TreeViewItem]@{
                        Header     = "  $($file.FullPath)   [$(Format-FileSize $file.SizeBytes)]   $($file.LastWriteTime.ToString('yyyy-MM-dd HH:mm'))"
                        Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#CDD6F4')
                    }
                    $parent.Items.Add($child) | Out-Null
                }

                $tree.Items.Add($parent) | Out-Null
            }

            $errCount = $errorBag.Count
            $window.FindName('TxtDupErrors').Text =
                if ($errCount -gt 0) { "⚠ $errCount erreur(s)" } else { '' }

            $hasResults = $totalGroups -gt 0
            $window.FindName('BtnGatherDups').IsEnabled     = $hasResults
            $window.FindName('BtnPurgeDups').IsEnabled      = $hasResults
            $window.FindName('BtnDupScan').IsEnabled        = $true
            $window.FindName('BtnCancelDup').IsEnabled      = $false
            $window.FindName('DupProgress').IsIndeterminate  = $false
            $window.FindName('DupProgress').Value            = 100
            $window.FindName('TxtDupStatus').Text            = "Terminé — $totalGroups groupe(s)"

            $script:CurrentDupHandle = $null
        })
    }

    $onError = {
        param($err)
        $dispatcher.Invoke({
            $window.FindName('BtnDupScan').IsEnabled       = $true
            $window.FindName('BtnCancelDup').IsEnabled     = $false
            $window.FindName('DupProgress').IsIndeterminate = $false
            $window.FindName('TxtDupStatus').Text           = "Erreur : $err"
            $script:CurrentDupHandle = $null
        })
    }

    $script:CurrentDupHandle = Start-DuplicateScanAsync `
        -RootPath   $Path `
        -OnComplete $onComplete `
        -OnProgress $onProgress `
        -OnError    $onError
}

function Invoke-GatherDuplicates {
    $window   = $script:Window
    $groups   = $script:DupGroups
    $dupPath  = $window.FindName('TxtDupPath').Text.Trim()
    $isDryRun = $window.FindName('ChkDryRun').IsChecked

    if ($groups.Count -eq 0) { return }

    $dryLabel = if ($isDryRun) { ' [SIMULATION]' } else { '' }
    $confirm  = [System.Windows.MessageBox]::Show(
        "Rassembler les doublons de $($groups.Count) groupe(s) ?$dryLabel`n`n" +
        "Un dossier _Duplicates_YYYYMMDD_HHMMSS sera créé sous :`n$dupPath`n`n" +
        "L'original le plus ancien de chaque groupe sera conservé.",
        'DiskLensPS — Confirmer',
        'YesNo', 'Question')

    if ($confirm -ne 'Yes') { return }

    $total = 0; $errors = @()
    foreach ($group in $groups) {
        $result = Move-DuplicateGroup `
            -Group       $group `
            -StagingRoot $dupPath `
            -DryRun:$isDryRun `
            -OriginalSelector 'Oldest'
        $total  += $result.Moved.Count
        $errors += $result.Errors
    }

    $msg = "Déplacés$dryLabel : $total fichier(s)"
    if ($errors.Count -gt 0) { $msg += "`n⚠ $($errors.Count) erreur(s)" }
    [System.Windows.MessageBox]::Show($msg, 'DiskLensPS — Résultat', 'OK', 'Information') | Out-Null
}

function Invoke-PurgeDuplicates {
    $window      = $script:Window
    $groups      = $script:DupGroups
    $isDryRun    = $window.FindName('ChkDryRun').IsChecked
    $useRecycle  = $window.FindName('ChkRecycleBin').IsChecked

    if ($groups.Count -eq 0) { return }

    $totalWaste = ($groups | Measure-Object -Property WasteBytes -Sum).Sum
    $dryLabel   = if ($isDryRun) { ' [SIMULATION]' } else { '' }
    $recycleNote= if ($useRecycle -and -not $isDryRun) { "`nFichiers envoyés à la Corbeille si possible." } else { '' }

    $confirm = [System.Windows.MessageBox]::Show(
        "PURGER les doublons$dryLabel ?`n`n" +
        "Groupes : $($groups.Count)`n" +
        "Espace récupérable : $(Format-FileSize $totalWaste)`n" +
        $recycleNote +
        "`n`nL'original le plus ancien de chaque groupe sera conservé.`n" +
        "Cette action est IRRÉVERSIBLE (sauf simulation ou corbeille).",
        'DiskLensPS — ATTENTION',
        'YesNo', 'Warning')

    if ($confirm -ne 'Yes') { return }

    $result = Remove-DuplicatesSafely `
        -Groups          $groups `
        -DryRun:$isDryRun `
        -UseRecycleBin:$useRecycle `
        -OriginalSelector 'Oldest' `
        -WhatIf:$false

    $msg = "Supprimés$dryLabel : $($result.Deleted.Count) fichier(s)`n" +
           "Espace libéré : $(Format-FileSize $result.BytesFreed)"
    if ($result.Errors.Count -gt 0) {
        $msg += "`n⚠ $($result.Errors.Count) erreur(s) :`n" +
                ($result.Errors | Select-Object -First 5 | Join-String -Separator "`n")
    }
    [System.Windows.MessageBox]::Show($msg, 'DiskLensPS — Résultat', 'OK', 'Information') | Out-Null

    # Refresh after real purge
    if (-not $isDryRun) { $script:DupGroups = @() }
}

# ══════════════════════════════════════════════════════════════════════════════
#   BUILD & SHOW WINDOW
# ══════════════════════════════════════════════════════════════════════════════

function Show-MainWindow {
    $xamlPath = Join-Path $script:UiDir 'MainWindow.xaml'
    if (-not (Test-Path $xamlPath)) {
        Write-Error "XAML introuvable : $xamlPath"
        exit 1
    }

    $xamlContent = [System.IO.File]::ReadAllText($xamlPath)
    # Remove x:Class if present (not needed for runtime-loaded XAML)
    $xamlContent = $xamlContent -replace 'x:Class="[^"]*"', ''

    $reader = [System.Xml.XmlReader]::Create(
        [System.IO.StringReader]::new($xamlContent))
    $script:Window = [System.Windows.Markup.XamlReader]::Load($reader)

    # ── Wire up Mode 1 (Analyse) controls ──────────────────────────────────

    $script:Window.FindName('BtnBrowse').Add_Click({
        $p = Show-FolderBrowser -InitialPath $script:Window.FindName('TxtScanPath').Text
        if ($p) { $script:Window.FindName('TxtScanPath').Text = $p }
    })

    $script:Window.FindName('BtnScan').Add_Click({
        $path = $script:Window.FindName('TxtScanPath').Text.Trim()
        if ([string]::IsNullOrWhiteSpace($path)) { $path = 'C:\Users' }
        Invoke-FolderScan -Path $path
    })

    $script:Window.FindName('BtnCancelScan').Add_Click({
        if ($script:CurrentScanHandle) {
            Stop-FolderScan -ScanHandle $script:CurrentScanHandle
            $script:CurrentScanHandle = $null
        }
        $script:Window.FindName('BtnScan').IsEnabled           = $true
        $script:Window.FindName('BtnCancelScan').IsEnabled     = $false
        $script:Window.FindName('ScanProgress').IsIndeterminate = $false
        $script:Window.FindName('TxtScanStatus').Text           = 'Annulé'
    })

    # Double-click on folder row → drill down
    $script:Window.FindName('FolderListView').Add_MouseDoubleClick({
        param($s, $e)
        $item = $s.SelectedItem
        if ($item -and (Test-AllowedPath -Path $item.FullPath -Resolved)) {
            $script:Window.FindName('TxtScanPath').Text = $item.FullPath
            Invoke-FolderScan -Path $item.FullPath
        }
    })

    # ── Wire up Mode 2 (Duplicates) controls ───────────────────────────────

    $script:Window.FindName('BtnDupBrowse').Add_Click({
        $p = Show-FolderBrowser -InitialPath $script:Window.FindName('TxtDupPath').Text
        if ($p) { $script:Window.FindName('TxtDupPath').Text = $p }
    })

    $script:Window.FindName('BtnDupScan').Add_Click({
        $path = $script:Window.FindName('TxtDupPath').Text.Trim()
        if ([string]::IsNullOrWhiteSpace($path)) { $path = 'C:\Users' }
        Invoke-DuplicateScan -Path $path
    })

    $script:Window.FindName('BtnCancelDup').Add_Click({
        if ($script:CurrentDupHandle) {
            Stop-DuplicateScan -ScanHandle $script:CurrentDupHandle
            $script:CurrentDupHandle = $null
        }
        $script:Window.FindName('BtnDupScan').IsEnabled       = $true
        $script:Window.FindName('BtnCancelDup').IsEnabled     = $false
        $script:Window.FindName('DupProgress').IsIndeterminate = $false
        $script:Window.FindName('TxtDupStatus').Text           = 'Annulé'
    })

    $script:Window.FindName('BtnGatherDups').Add_Click({ Invoke-GatherDuplicates })
    $script:Window.FindName('BtnPurgeDups').Add_Click({  Invoke-PurgeDuplicates  })

    # ── Clean up on close ──────────────────────────────────────────────────
    $script:Window.Add_Closing({
        if ($script:CurrentScanHandle) { Stop-FolderScan -ScanHandle $script:CurrentScanHandle }
        if ($script:CurrentDupHandle)  { Stop-DuplicateScan -ScanHandle $script:CurrentDupHandle }
    })

    # ── Initialize log ─────────────────────────────────────────────────────
    try {
        $logDir = Join-Path $env:USERPROFILE 'Documents\DiskLensPS_Logs'
        if (-not (Test-Path $logDir)) { $null = New-Item $logDir -ItemType Directory -Force }
        Initialize-Log -Directory $logDir
    }
    catch {
        # Non-fatal: continue without logging
    }

    # ── Show ───────────────────────────────────────────────────────────────
    $null = $script:Window.ShowDialog()
}

# ── Entry point ──────────────────────────────────────────────────────────────
Show-MainWindow

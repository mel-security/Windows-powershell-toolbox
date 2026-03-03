# Windows PowerShell Toolbox

A collection of Windows PowerShell 7+ tools and utilities.

---

## Tools

### DiskLensPS

> Disk space analyser & exact duplicate finder — WPF UI, strictly scoped to `C:\Users`.

| Feature | Description |
|---------|-------------|
| **Mode 1** | Folder tree scan + interactive pie chart + drill-down zoom |
| **Mode 2** | Exact duplicate detection (size + SHA-256) with safe move/purge |
| **Scope** | Strictly limited to `C:\Users` — system folders always excluded |
| **Async** | Background runspace scan — UI stays responsive with Cancel button |
| **No external deps** | Pure PowerShell 7 + .NET WPF, zero PSGallery modules required |

**Quick start:**

```powershell
pwsh -STA -File .\DiskLensPS\DiskLensPS.ps1
```

See full documentation: [DiskLensPS/DiskLensPS.md](DiskLensPS/DiskLensPS.md)

# DiskLensPS

> Analyseur de disque Windows en PowerShell 7+ avec UI WPF minimaliste.
> Deux modes : **arborescence + camembert** et **détection de doublons exacts + purge sécurisée**.

---

## Sommaire

1. [Architecture](#architecture)
2. [Prérequis](#prérequis)
3. [Installation & lancement](#installation--lancement)
4. [Contraintes de périmètre](#contraintes-de-périmètre)
5. [Mode 1 — Analyse dossiers](#mode-1--analyse-dossiers)
6. [Mode 2 — Doublons exacts](#mode-2--doublons-exacts)
7. [Modules & fonctions publiques](#modules--fonctions-publiques)
8. [Stratégie de dépendances](#stratégie-de-dépendances)
9. [Performances & limitations](#performances--limitations)
10. [Tests rapides](#tests-rapides)
11. [Extension possible](#extension-possible)

---

## Architecture

```
DiskLensPS/
├── DiskLensPS.ps1          # Point d'entrée, orchestration WPF
├── ui/
│   └── MainWindow.xaml     # Interface WPF (Catppuccin dark theme)
├── src/
│   ├── Utils.psm1          # Validation chemins, logging, helpers
│   ├── Scan.psm1           # Scan tailles dossiers, top fichiers
│   └── Duplicates.psm1     # Détection doublons, move, purge
└── DiskLensPS.md           # Ce fichier
```

### Flux de données

```
DiskLensPS.ps1
    │
    ├─► Import Utils.psm1   ← Test-AllowedPath (garde-fou périmètre)
    ├─► Import Scan.psm1    ← Get-FolderSizes, Get-LargestFiles (runspace bg)
    └─► Import Duplicates.psm1 ← Find-DuplicatesByHash (runspace bg)
            │
            ↓
    WPF Window (MainWindow.xaml)
    ├── Tab 1 : Canvas pie chart + ListView dossiers + ListView top fichiers
    └── Tab 2 : TreeView groupes doublons + actions (gather/purge)
```

---

## Prérequis

| Composant | Version minimale | Notes |
|-----------|-----------------|-------|
| PowerShell | **7.0+** | `pwsh` (pas `powershell.exe`) |
| .NET Desktop Runtime | **6.0+** | Fournit WPF/WinForms |
| Windows | 10 / 11 | Requis pour WPF |
| Droits | Utilisateur standard | Aucun droit admin requis |

> **Aucun module PSGallery externe requis.** Tout repose sur .NET et les modules intégrés PS7.

---

## Installation & lancement

```powershell
# 1. Cloner / copier le dossier DiskLensPS
# 2. Ouvrir un terminal PowerShell 7

# Lancement simple
pwsh -STA -File ".\DiskLensPS\DiskLensPS.ps1"

# Si politique d'exécution bloque (une seule fois)
pwsh -STA -ExecutionPolicy Bypass -File ".\DiskLensPS\DiskLensPS.ps1"

# Vérification environnement sans lancer l'UI
pwsh -Command "
  Import-Module .\DiskLensPS\src\Utils.psm1 -Force
  \$r = Initialize-Dependencies
  \$r.Messages
"
```

> Le flag `-STA` (Single-Threaded Apartment) est **obligatoire** pour WPF.

---

## Contraintes de périmètre

### Racine autorisée

- Seul `C:\Users` (et ses sous-dossiers) est analysable.
- Si l'utilisateur tape un chemin hors `C:\Users`, un message bloquant s'affiche :
  > *"Chemin non autorisé. Analyse limitée à C:\Users."*

### Exclusions obligatoires (hard-coded, non désactivables)

| Chemin | Raison |
|--------|--------|
| `C:\Windows\` | Système |
| `C:\Program Files` | Système |
| `C:\Program Files (x86)` | Système |
| `C:\ProgramData` | Système |
| `...\AppData\Local` | Cache/config applicative |
| `...\AppData\LocalLow` | Cache/config applicative |
| `...\AppData\Roaming` | Config applicative |
| `...\AppData\...\Temp` | Temporaire |
| `...\AppData\...\INetCache` | Cache IE/Edge |

### Protection contre les reparse points

- Les symlinks et junctions sont ignorés (`FileAttributes.ReparsePoint`).
- Après résolution du chemin réel, une re-validation `Test-AllowedPath` est effectuée.

---

## Mode 1 — Analyse dossiers

### Fonctionnement

1. **Saisie chemin** : champ texte + bouton "Parcourir" (FolderBrowserDialog limité à C:\Users).
2. **Scan asynchrone** : exécuté dans un `Runspace` STA séparé → UI reste réactive.
3. **Bouton Annuler** : `CancellationTokenSource.Cancel()` + arrêt propre du runspace.
4. **Résultats** :
   - **Camembert WPF** : Top 9 dossiers + "Autres", tracé via `Path` arcs sur `Canvas`.
   - **ListView dossiers** : Nom, Taille, Nb fichiers, %.
   - **Top 20 fichiers** : Fichiers les plus volumineux du dossier courant.
5. **Zoom-in** : Clic sur une part du camembert **ou** double-clic sur une ligne → descend dans ce dossier.
6. **Breadcrumb** : Navigation cliquable, toujours dans `C:\Users`.

### Algorithme taille dossiers

```
Get-FolderSizes(root)
  └─ Pour chaque enfant direct de root (filtré par Get-SafeChildren)
      └─ Measure-FolderSize(enfant)   ← stack-based DFS, pas de récursion
          ├─ Get-ChildItem -File   → somme des tailles
          └─ Get-SafeChildren(dossier) → enfants valides → push sur stack
```

Complexité : O(N) où N = nombre total de fichiers dans le périmètre.

---

## Mode 2 — Doublons exacts

### Définition

Doublon = même `SizeBytes` **ET** même hash `SHA-256`.

### Workflow optimisé (3 phases)

```
Phase 1 — Collecte
  Collect-ScopedFiles → liste tous les fichiers dans le périmètre

Phase 2 — Groupement par taille (O(N log N), pas de I/O)
  Group-Object -Property SizeBytes
  → Filtrer groupes avec Count >= 2

Phase 3 — Hash SHA-256 uniquement sur les candidats (streaming)
  Get-FileHashStreaming → [SHA256]::Create().ComputeHash(FileStream)
  → Clé = "SizeBytes|HashHex"
  → Regrouper les doublons
```

> Le hash streaming évite de charger les fichiers entiers en RAM.
> Un fichier de 10 Go est haché par blocs internes .NET (~4 KB).

### Actions disponibles

#### Rassembler doublons

- Crée `<chemin>\_Duplicates_YYYYMMDD_HHMMSS\`
- **Déplace** tous les doublons sauf l'original le plus ancien
- Mode dry-run disponible (simulation sans action)
- Log JSON de chaque déplacement

#### Purger

- **Supprime** les doublons (hors original le plus ancien)
- Option **Corbeille** : utilise `Microsoft.VisualBasic.FileIO.FileSystem.DeleteFile` avec `SendToRecycleBin`
- Confirmation obligatoire avec récapitulatif
- Mode dry-run par défaut (case à cocher)

### Sélecteur d'original

| Valeur | Comportement |
|--------|-------------|
| `Oldest` (défaut) | Garde le fichier avec la date de modification la plus ancienne |
| `Newest` | Garde le plus récent |
| `First` | Garde le premier de la liste |

---

## Modules & fonctions publiques

### Utils.psm1

| Fonction | Description |
|----------|-------------|
| `Test-AllowedPath` | Valide qu'un chemin est dans `C:\Users` et hors exclusions |
| `Test-IsAppDataPath` | Détecte les sous-arbres AppData/Temp |
| `Get-SafeChildren` | Retourne les enfants valides (reparse points exclus) |
| `Initialize-Log` | Initialise le fichier log JSON de session |
| `Write-DiskLog` | Écrit une entrée JSON dans le log |
| `Format-FileSize` | Formate des octets en B/KB/MB/GB/TB |
| `Get-SizeColor` | Retourne une couleur hex selon la taille |
| `Initialize-Dependencies` | Vérifie PS7, .NET/WPF, SHA-256 |

### Scan.psm1

| Fonction | Description |
|----------|-------------|
| `Get-FolderSizes` | Calcul récursif tailles dossiers enfants |
| `Measure-FolderSize` | DFS itératif (stack) taille d'un dossier |
| `Get-LargestFiles` | Top-N fichiers les plus volumineux |
| `Start-FolderScanAsync` | Lance le scan dans un runspace background |
| `Stop-FolderScan` | Annule et nettoie le scan |

### Duplicates.psm1

| Fonction | Description |
|----------|-------------|
| `Find-DuplicatesByHash` | Détection doublons (taille + SHA-256) |
| `Move-DuplicateGroup` | Déplace les doublons vers staging folder |
| `Remove-DuplicatesSafely` | Supprime les doublons (corbeille ou direct) |
| `Start-DuplicateScanAsync` | Lance le scan doublons en background |
| `Stop-DuplicateScan` | Annule et nettoie le scan doublons |

---

## Stratégie de dépendances

```powershell
Initialize-Dependencies
```

Vérifie dans l'ordre :

1. **PowerShell ≥ 7** → erreur bloquante si non
2. **WPF** (`[System.Windows.Window]`) → erreur bloquante si non disponible
3. **SHA-256** (`[System.Security.Cryptography.SHA256]`) → erreur bloquante
4. **C:\Users accessible** → avertissement non bloquant

### Modules PS utilisés

| Module | Source | Requis |
|--------|--------|--------|
| `Microsoft.PowerShell.Management` | Intégré PS7 | Oui (Get-ChildItem…) |
| `Microsoft.PowerShell.Utility` | Intégré PS7 | Oui (ConvertTo-Json…) |
| `PresentationFramework` | .NET Desktop | Oui (WPF) |
| `System.Windows.Forms` | .NET Desktop | Oui (FolderBrowserDialog) |
| `Microsoft.VisualBasic` | .NET | Optionnel (Corbeille) |

**Aucun module PSGallery externe.**

---

## Performances & limitations

### Performances

| Scénario | Vitesse estimée |
|----------|----------------|
| 100 000 fichiers, scan taille | ~10-30 s (selon stockage) |
| 100 000 fichiers, détection doublons | ~2-5 min (I/O + SHA-256) |
| SSD NVMe vs HDD | 3-10× plus rapide sur SSD |

### Limitations connues

- **Chemins longs (>260 car.)** : gérés via `Get-ChildItem -LiteralPath` (PS7 supporte les chemins longs par défaut).
- **Fichiers verrouillés** : ignorés avec entrée dans le compteur d'erreurs.
- **Accès refusés** : comptabilisés, affichés, scan continue.
- **Répertoires réseau (UNC)** : hors périmètre (`C:\Users` uniquement).
- **Volumes non-C:** : hors périmètre.
- **Multiples utilisateurs** : `C:\Users\*` est analysé — si l'utilisateur courant n'a pas accès aux profils d'autres utilisateurs, ces dossiers sont comptabilisés en erreurs.

### Mémoire

- Scan taille : O(profondeur arbre) en RAM (stack DFS).
- Doublons : O(N) où N = nombre de fichiers candidats (liste en RAM).
- Pour 1 million de fichiers : ~500 MB RAM estimé pour la phase de collecte.

---

## Tests rapides

```powershell
# ── Importer les modules ──────────────────────────────────────────────────────
$src = ".\DiskLensPS\src"
Import-Module "$src\Utils.psm1" -Force
Import-Module "$src\Scan.psm1" -Force
Import-Module "$src\Duplicates.psm1" -Force

# ── Test 1 : Validation de chemin ─────────────────────────────────────────────
Test-AllowedPath "C:\Users\Marwouan\Documents"   # → True
Test-AllowedPath "C:\Windows\System32"            # → False
Test-AllowedPath "C:\Users\Marwouan\AppData\Local" # → False
Test-AllowedPath "D:\Data"                         # → False

# ── Test 2 : Vérification dépendances ─────────────────────────────────────────
$check = Initialize-Dependencies
$check.Messages   # Affiche l'état de chaque composant
$check.OK         # True si tout est OK

# ── Test 3 : Scan tailles (dossier Documents) ─────────────────────────────────
$errBag = [System.Collections.Concurrent.ConcurrentBag[string]]::new()
$results = Get-FolderSizes -RootPath "$env:USERPROFILE\Documents" -ErrorAccumulator $errBag
$results | Format-Table Name, @{N='Taille';E={Format-FileSize $_.SizeBytes}}, FileCount

# ── Test 4 : Top 10 fichiers ──────────────────────────────────────────────────
$large = Get-LargestFiles -RootPath "$env:USERPROFILE\Documents" -Top 10 -ErrorAccumulator $errBag
$large | Format-Table Name, @{N='Taille';E={Format-FileSize $_.SizeBytes}}, Extension

# ── Test 5 : Doublons (dossier Downloads) ─────────────────────────────────────
$dupErrBag = [System.Collections.Concurrent.ConcurrentBag[string]]::new()
$groups = Find-DuplicatesByHash -RootPath "$env:USERPROFILE\Downloads" -ErrorAccumulator $dupErrBag
Write-Host "$($groups.Count) groupe(s) de doublons trouvé(s)"
$groups | Select-Object Hash, @{N='Taille';E={Format-FileSize $_.SizeBytes}}, @{N='Nb';E={$_.Files.Count}}, @{N='Gaspillage';E={Format-FileSize $_.WasteBytes}} | Format-Table

# ── Test 6 : Purge dry-run ────────────────────────────────────────────────────
if ($groups.Count -gt 0) {
    $r = Remove-DuplicatesSafely -Groups $groups -DryRun
    Write-Host "[DryRun] Seraient supprimés : $($r.Deleted.Count) fichiers"
    Write-Host "[DryRun] Espace libéré : $(Format-FileSize $r.BytesFreed)"
}

# ── Test 7 : Erreurs d'accès ──────────────────────────────────────────────────
Write-Host "Erreurs scan : $($errBag.Count)"
$errBag | Select-Object -First 5
```

---

## Extension possible

| Fonctionnalité | Approche suggérée |
|----------------|------------------|
| Export rapport HTML | `ConvertTo-Html` sur `$results` |
| Graphique taille dans le temps | Comparer deux scans JSON |
| Filtre par extension | Paramètre `-IncludeExtensions` sur `Find-DuplicatesByHash` |
| Analyse multi-dossiers | Passer un tableau de racines à `Find-DuplicatesByHash` |
| Notification toast Windows | `[Windows.UI.Notifications.ToastNotificationManager]` |
| Planification tâche | `Register-ScheduledTask` avec script en mode console |
| Mode console (sans UI) | Exposer les fonctions des modules directement |
| Packaging `.exe` | PS2EXE (`Install-Module ps2exe`) |
| Signatures numériques | `Set-AuthenticodeSignature` sur les `.ps1` / `.psm1` |

---

## Licence

MIT — Usage libre pour usage personnel et professionnel.
Aucune garantie. Ne pas exécuter avec des droits administrateur sauf nécessité absolue.

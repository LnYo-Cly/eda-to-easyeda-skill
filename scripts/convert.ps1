<#
.SYNOPSIS
  Zero-dependency Windows batch converter: external EDA projects (Altium, Protel,
  KiCad, EAGLE, PADS, LTspice, OrCAD/Allegro ASCII) -> EasyEDA Pro / JLCEDA Pro
  (.eprj3, .epro2, optional CBB .epro2) with automated verification and dashboard.

.DESCRIPTION
  Compatible with both Windows PowerShell 5.1 (powershell.exe) and PowerShell 7+
  (pwsh.exe). Requires NO Python and NO Node.js (only EasyEDA Pro / JLCEDA Pro
  desktop client v4.1.70+).

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\convert.ps1 `
    -InputPath "D:\boards.zip" -OutputDir "D:\out" -Cbb
#>
[CmdletBinding()]
param(
    [string]$InputPath = '',

    [string]$OutputDir = '',

    [switch]$Cbb,

    [switch]$Doctor,

    [switch]$CbbOnly,

    [switch]$Resume,

    [switch]$RunDrc,

    [switch]$NoSyncViaRules,

    [switch]$NoLinkFootprints,

    [switch]$Pack,

    [ValidateSet('auto', 'lceda-pro', 'easyeda-pro')]
    [string]$Edition = 'auto',

    [string]$Executable = '',

    [string]$ViewerDir = '',

    [string]$Only = '',

    [switch]$SkipReimportVerify,

    [int]$TimeoutMs = 180000
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$ConvertJsPath = Join-Path $ScriptDir 'convert_one.js'
if (-not (Test-Path -LiteralPath $ConvertJsPath)) {
    throw "Missing companion script: $ConvertJsPath"
}

$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Write-Utf8NoBom {
    param([string]$Path, [string]$Text)
    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        [void](New-Item -ItemType Directory -Force -Path $parent)
    }
    [System.IO.File]::WriteAllText($Path, $Text, $Utf8NoBom)
}

function Read-Utf8Text {
    param([string]$Path)
    return [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
}

function To-ForwardSlash {
    param([string]$Path)
    if (-not $Path) { return '' }
    return ($Path -replace '\\', '/')
}

function Remove-DirSafe {
    param([string]$Path)
    if (-not $Path) { return }
    try {
        $full = [System.IO.Path]::GetFullPath($Path)
        if (-not (Test-Path -LiteralPath $full)) {
            $longCheck = '\\?\' + $full
            if (-not [System.IO.Directory]::Exists($longCheck)) { return }
        }
        # cmd rd with \\?\ handles Windows MAX_PATH (>260 char) directories reliably on PS 5.1 & 7
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = 'cmd.exe'
        $psi.Arguments = '/c rd /s /q "\\?\' + $full + '"'
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $proc = [System.Diagnostics.Process]::Start($psi)
        [void]$proc.WaitForExit(30000)
    } catch {
        # Best effort fallback
        if (Test-Path -LiteralPath $Path) {
            Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

function Copy-DirSafe {
    param([string]$SourceDir, [string]$DestDir)
    Remove-DirSafe -Path $DestDir
    [void](New-Item -ItemType Directory -Force -Path $DestDir)
    $srcFull = [System.IO.Path]::GetFullPath($SourceDir).TrimEnd('\')
    $dstFull = [System.IO.Path]::GetFullPath($DestDir).TrimEnd('\')
    $items = Get-ChildItem -LiteralPath $srcFull -Recurse -Force
    foreach ($it in $items) {
        $rel = $it.FullName.Substring($srcFull.Length).TrimStart('\')
        $target = Join-Path $dstFull $rel
        if ($it.PSIsContainer) {
            if (-not (Test-Path -LiteralPath $target)) {
                [void](New-Item -ItemType Directory -Force -Path $target)
            }
        } else {
            $tp = Split-Path -Parent $target
            if (-not (Test-Path -LiteralPath $tp)) {
                [void](New-Item -ItemType Directory -Force -Path $tp)
            }
            [System.IO.File]::Copy($it.FullName, $target, $true)
        }
    }
}

function Quote-WinArg {
    param([string]$Arg)
    if ($null -eq $Arg) { return '""' }
    if ($Arg.Length -eq 0) { return '""' }
    if ($Arg -notmatch '[\s"]') { return $Arg }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $bs = 0
    for ($i = 0; $i -lt $Arg.Length; $i++) {
        $ch = $Arg[$i]
        if ($ch -eq '\') {
            $bs++
        } elseif ($ch -eq '"') {
            [void]$sb.Append('\', ($bs * 2 + 1))
            [void]$sb.Append('"')
            $bs = 0
        } else {
            if ($bs -gt 0) {
                [void]$sb.Append('\', $bs)
                $bs = 0
            }
            [void]$sb.Append($ch)
        }
    }
    if ($bs -gt 0) {
        [void]$sb.Append('\', ($bs * 2))
    }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function Invoke-ProcessUtf8 {
    param(
        [string]$FileName,
        [string[]]$ArgList,
        [int]$WaitMs = 240000
    )
    $quoted = @()
    foreach ($a in $ArgList) {
        $quoted += (Quote-WinArg -Arg $a)
    }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FileName
    $psi.Arguments = ($quoted -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    $exited = $proc.WaitForExit($WaitMs)
    if (-not $exited) {
        try { $proc.Kill() } catch {}
        return [PSCustomObject]@{
            ExitCode = -1
            StdOut   = ''
            StdErr   = "Process timed out after ${WaitMs}ms"
            Json     = $null
        }
    }
    $stdout = $outTask.GetAwaiter().GetResult().Trim()
    $stderr = $errTask.GetAwaiter().GetResult().Trim()
    $parsed = $null
    if ($stdout -and ($stdout.StartsWith('{') -or $stdout.StartsWith('['))) {
        try { $parsed = $stdout | ConvertFrom-Json } catch { $parsed = $null }
    }
    return [PSCustomObject]@{
        ExitCode = $proc.ExitCode
        StdOut   = $stdout
        StdErr   = $stderr
        Json     = $parsed
    }
}

function Find-SevenZip {
    foreach ($name in @('7z', '7za', '7zr')) {
        $cmd = Get-Command $name -ErrorAction SilentlyContinue
        if ($cmd) { return $cmd.Source }
    }
    $candidates = @(
        'C:\Program Files\7-Zip\7z.exe',
        'C:\Program Files (x86)\7-Zip\7z.exe',
        'C:\Program Files\NVIDIA Corporation\NVIDIA App\7z.exe',
        'C:\Program Files\Bandizip\bz.exe'
    )
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c) { return $c }
    }
    return $null
}

function Find-EasyEdaCli {
    param([string]$RequestedEdition, [string]$OverrideExe)

    $found = New-Object System.Collections.ArrayList
    $seen = @{}

    function Add-Candidate {
        param([string]$ExePath, [string]$Dist)
        if (-not $ExePath) { return }
        if (-not (Test-Path -LiteralPath $ExePath)) { return }
        $norm = [System.IO.Path]::GetFullPath($ExePath)
        $key = $norm.ToLowerInvariant()
        if ($seen.ContainsKey($key)) { return }
        $seen[$key] = $true
        $helpRes = Invoke-ProcessUtf8 -FileName $norm -ArgList @('--help') -WaitMs 20000
        $ver = 'unknown'
        $header = ''
        if ($helpRes.StdOut) {
            $firstLine = ($helpRes.StdOut -split "`r?`n")[0].Trim()
            $header = $firstLine
            if ($firstLine -match '([0-9]+\.[0-9]+\.[0-9]+(?:\.[0-9a-fA-F]+)?)') {
                $ver = $Matches[1]
            }
        }
        [void]$found.Add([PSCustomObject]@{
            Executable   = $norm
            Distribution = $Dist
            Version      = $ver
            Header       = $header
            CliOk        = ($helpRes.ExitCode -eq 0 -and $helpRes.StdOut -match 'doctor')
        })
    }

    if ($OverrideExe) {
        $distGuess = 'lceda-pro'
        if ((Split-Path -Leaf $OverrideExe) -match 'easyeda') { $distGuess = 'easyeda-pro' }
        Add-Candidate -ExePath $OverrideExe -Dist $distGuess
    } else {
        # 1. Check current + Registry PATH
        $allPaths = @()
        if ($env:Path) { $allPaths += ($env:Path -split ';') }
        $machPath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
        $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
        if ($machPath) { $allPaths += ($machPath -split ';') }
        if ($userPath) { $allPaths += ($userPath -split ';') }
        foreach ($dir in $allPaths) {
            $d = $dir.Trim().Trim('"').Trim("'")
            if (-not $d) { continue }
            foreach ($dist in @('lceda-pro', 'easyeda-pro')) {
                try {
                    $p = [System.IO.Path]::Combine($d, ($dist + '.exe'))
                    if ([System.IO.File]::Exists($p)) {
                        Add-Candidate -ExePath $p -Dist $dist
                    }
                } catch {}
            }
        }
        # 2. Check Uninstall registry
        $regRoots = @(
            'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
            'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
            'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
        )
        $regItems = Get-ItemProperty $regRoots -ErrorAction SilentlyContinue
        foreach ($ri in $regItems) {
            $loc = ''
            if ($ri.PSObject.Properties['InstallLocation'] -and $ri.InstallLocation) {
                $loc = ([string]$ri.InstallLocation).Trim().Trim('"').Trim("'")
            }
            if (-not $loc) { continue }
            foreach ($dist in @('lceda-pro', 'easyeda-pro')) {
                try {
                    $p = [System.IO.Path]::Combine($loc, ($dist + '.exe'))
                    if ([System.IO.File]::Exists($p)) {
                        Add-Candidate -ExePath $p -Dist $dist
                    }
                } catch {}
            }
        }
        # 3. Common install locations
        foreach ($base in @('C:\Program Files', 'C:\Program Files (x86)', (Join-Path $env:LOCALAPPDATA 'Programs'))) {
            if (-not $base -or -not (Test-Path -LiteralPath $base)) { continue }
            foreach ($dist in @('lceda-pro', 'easyeda-pro')) {
                $p = Join-Path (Join-Path $base $dist) ($dist + '.exe')
                if (Test-Path -LiteralPath $p) {
                    Add-Candidate -ExePath $p -Dist $dist
                }
            }
        }
    }

    $valid = @($found | Where-Object { $_.CliOk })
    if ($RequestedEdition -ne 'auto') {
        $valid = @($valid | Where-Object { $_.Distribution -eq $RequestedEdition })
    }
    if ($valid.Count -eq 0) {
        throw "No CLI-capable EasyEDA Pro / JLCEDA Pro desktop client (v4.1.70+) found. Install from https://lceda.cn/page/download or https://easyeda.com/page/download."
    }
    return $valid[0]
}

function Get-SafeSlug {
    param([string]$Name)
    $base = [System.Text.RegularExpressions.Regex]::Replace($Name, '\.(zip|7z)$', '', 'IgnoreCase')
    $slug = [System.Text.RegularExpressions.Regex]::Replace($base, '[^A-Za-z0-9._-]+', '_').Trim('_')
    if (-not $slug) { $slug = 'project' }
    return $slug
}

function Get-ShortProjectId {
    param([string]$Slug)
    $s = $Slug
    $s = [System.Text.RegularExpressions.Regex]::Replace($s, '_IEEE802\.3[a-z]+_', '_', 'IgnoreCase')
    $s = [System.Text.RegularExpressions.Regex]::Replace($s, '_PoE-PD_Reference_Design$', '_PoE', 'IgnoreCase')
    $s = [System.Text.RegularExpressions.Regex]::Replace($s, '_Reference_Design$', '_Ref', 'IgnoreCase')
    if ($s.Length -gt 28) {
        $sha = [System.Security.Cryptography.SHA256]::Create()
        $hashBytes = $sha.ComputeHash($Utf8NoBom.GetBytes($Slug))
        $hashHex = ([System.BitConverter]::ToString($hashBytes) -replace '-', '').Substring(0, 4).ToLowerInvariant()
        $s = $s.Substring(0, 23).TrimEnd('_', '-') + '_' + $hashHex
    }
    return $s
}

function Extract-ZipSafe {
    param([string]$ZipPath, [string]$DestDir)
    [void](New-Item -ItemType Directory -Force -Path $DestDir)
    $za = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        foreach ($entry in $za.Entries) {
            if (-not $entry.Name) { continue }
            $rel = ($entry.FullName -replace '/', '\').TrimStart('\')
            # Strip directory traversal
            $rel = ($rel -replace '\.\.\\', '')
            $target = Join-Path $DestDir $rel
            $tp = Split-Path -Parent $target
            if (-not (Test-Path -LiteralPath $tp)) {
                [void](New-Item -ItemType Directory -Force -Path $tp)
            }
            [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $target, $true)
        }
    } finally {
        $za.Dispose()
    }
}

function Extract-ArchiveFile {
    param([string]$ArchivePath, [string]$DestDir, [string]$SevenZipExe)
    $ext = [System.IO.Path]::GetExtension($ArchivePath).ToLowerInvariant()
    if ($ext -eq '.zip') {
        Extract-ZipSafe -ZipPath $ArchivePath -DestDir $DestDir
        return
    }
    if ($ext -eq '.7z') {
        if (-not $SevenZipExe) {
            throw "Input contains a .7z archive ($ArchivePath), but 7-Zip (7z.exe) was not found. Install 7-Zip or extract the archive to a folder / .zip first."
        }
        [void](New-Item -ItemType Directory -Force -Path $DestDir)
        $res = Invoke-ProcessUtf8 -FileName $SevenZipExe -ArgList @('x', '-y', ('-o' + $DestDir), $ArchivePath) -WaitMs 120000
        if ($res.ExitCode -ne 0) {
            throw "7z extraction failed for ${ArchivePath}: $($res.StdErr)"
        }
        return
    }
    throw "Unsupported archive extension: $ext"
}

function Expand-NestedArchives {
    param([string]$RootDir, [string]$SevenZipExe)
    $changed = $true
    $guard = 0
    while ($changed -and $guard -lt 6) {
        $changed = $false
        $guard++
        $files = @(Get-ChildItem -LiteralPath $RootDir -Recurse -File -ErrorAction SilentlyContinue)
        foreach ($f in $files) {
            $parentParts = $f.DirectoryName -split '\\'
            $inHistory = $false
            foreach ($pp in $parentParts) {
                if ($pp.ToLowerInvariant() -eq 'history') { $inHistory = $true; break }
            }
            if ($inHistory) { continue }
            $low = $f.Name.ToLowerInvariant()
            if ($low.EndsWith('.pcbdoc.zip') -or $low.EndsWith('.schdoc.zip')) { continue }
            if ($low.EndsWith('.zip') -or $low.EndsWith('.7z')) {
                $subName = '_n_' + (Get-ShortProjectId -Slug (Get-SafeSlug -Name $f.Name))
                $subDir = Join-Path $f.DirectoryName $subName
                Extract-ArchiveFile -ArchivePath $f.FullName -DestDir $subDir -SevenZipExe $SevenZipExe
                Remove-Item -LiteralPath $f.FullName -Force
                $changed = $true
            }
        }
    }
}

function Read-MagicBytes {
    param([string]$FilePath, [int]$Count = 64)
    $fs = [System.IO.File]::OpenRead($FilePath)
    try {
        $buf = New-Object byte[] $Count
        $read = $fs.Read($buf, 0, $Count)
        if ($read -lt $Count) {
            $trimmed = New-Object byte[] $read
            [Array]::Copy($buf, $trimmed, $read)
            return $trimmed
        }
        return $buf
    } finally {
        $fs.Dispose()
    }
}

function Test-Ole2Header {
    param([byte[]]$Bytes)
    if (-not $Bytes -or $Bytes.Length -lt 8) { return $false }
    return ($Bytes[0] -eq 0xD0 -and $Bytes[1] -eq 0xCF -and $Bytes[2] -eq 0x11 -and $Bytes[3] -eq 0xE0)
}

function Test-EagleBrd {
    param([string]$FilePath)
    $bytes = Read-MagicBytes -FilePath $FilePath -Count 128
    if (-not $bytes -or $bytes.Length -lt 4) { return $false }
    $ascii = [System.Text.Encoding]::ASCII.GetString($bytes)
    if ($ascii -match '<\?xml|<eagle') { return $true }
    # EAGLE v4/v5 binary board magic starts with 0x10 0x00
    if ($bytes[0] -eq 0x10 -and $bytes[1] -eq 0x00) { return $true }
    return $false
}

function Test-LtspiceAsc {
    param([string]$FilePath)
    $bytes = Read-MagicBytes -FilePath $FilePath -Count 64
    if (-not $bytes -or $bytes.Length -lt 9) { return $false }
    $ascii = [System.Text.Encoding]::ASCII.GetString($bytes)
    return ($ascii -match '^Version\s+4')
}

function Test-HasEdaFilesDirectly {
    param([string]$DirPath)
    $edaExts = @('.schdoc', '.pcbdoc', '.sch', '.pcb', '.dsn', '.brd', '.kicad_pro', '.kicad_sch', '.kicad_pcb', '.asc', '.edf', '.edif', '.ebrd', '.edra', '.alg', '.epro', '.epro2')
    $files = @(Get-ChildItem -LiteralPath $DirPath -File -ErrorAction SilentlyContinue)
    foreach ($f in $files) {
        if ($edaExts -contains $f.Extension.ToLowerInvariant()) { return $true }
    }
    # Recognize split subdirs like "1. SCH", "2. PCB", "Layout", or nested archive folders "_nested_*" / "_n_*"
    $subDirs = @(Get-ChildItem -LiteralPath $DirPath -Directory -ErrorAction SilentlyContinue)
    foreach ($sd in $subDirs) {
        if ($sd.Name -match '(?i)^(\d+\.\s*)?(sch|pcb|bom|schematic|layout|_nested_|_n_)') {
            return $true
        }
    }
    # Recognize single-wrapper project folder (e.g. ProjectA/ProjectA/*.SchDoc)
    if ($subDirs.Count -eq 1) {
        $innerFiles = @(Get-ChildItem -LiteralPath $subDirs[0].FullName -File -ErrorAction SilentlyContinue)
        foreach ($inf in $innerFiles) {
            if ($edaExts -contains $inf.Extension.ToLowerInvariant()) { return $true }
        }
    }
    return $false
}

function Discover-SourceProjects {
    param([string]$InputItem, [string]$SourcesRoot, [string]$SevenZipExe)

    $projects = New-Object System.Collections.ArrayList
    $rawWork = Join-Path (Split-Path -Parent $SourcesRoot) '_raw_stage'
    Remove-DirSafe -Path $rawWork
    [void](New-Item -ItemType Directory -Force -Path $rawWork)

    $scanRoot = $rawWork
    if (Test-Path -LiteralPath $InputItem -PathType Leaf) {
        $ext = [System.IO.Path]::GetExtension($InputItem).ToLowerInvariant()
        if ($ext -eq '.zip' -or $ext -eq '.7z') {
            Extract-ArchiveFile -ArchivePath $InputItem -DestDir $rawWork -SevenZipExe $SevenZipExe
        } else {
            # Single EDA file
            $slug = Get-SafeSlug -Name ([System.IO.Path]::GetFileNameWithoutExtension($InputItem))
            $pDir = Join-Path $rawWork $slug
            [void](New-Item -ItemType Directory -Force -Path $pDir)
            [System.IO.File]::Copy($InputItem, (Join-Path $pDir (Split-Path -Leaf $InputItem)), $true)
        }
    } elseif (Test-Path -LiteralPath $InputItem -PathType Container) {
        Copy-DirSafe -SourceDir $InputItem -DestDir $rawWork
    } else {
        throw "InputPath not found: $InputItem"
    }

    # Unwrap single redundant wrapper directory (e.g. archive extracted into one top folder)
    $unwrapGuard = 0
    while ($unwrapGuard -lt 3) {
        $unwrapGuard++
        $topFiles = @(Get-ChildItem -LiteralPath $scanRoot -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension.ToLowerInvariant() -notin @('.xlsx', '.xls', '.md', '.txt', '.csv', '.pdf') })
        $topDirs = @(Get-ChildItem -LiteralPath $scanRoot -Directory -ErrorAction SilentlyContinue)
        if ($topFiles.Count -eq 0 -and $topDirs.Count -eq 1 -and (-not (Test-HasEdaFilesDirectly -DirPath $scanRoot))) {
            $scanRoot = $topDirs[0].FullName
        } else {
            break
        }
    }

    # Check if scanRoot itself is one single project
    $entriesToProcess = New-Object System.Collections.ArrayList
    if (Test-HasEdaFilesDirectly -DirPath $scanRoot) {
        $pName = Split-Path -Leaf $InputItem
        [void]$entriesToProcess.Add([PSCustomObject]@{
            Category = 'default'
            Name     = $pName
            Path     = $scanRoot
            IsArchive = $false
        })
    } else {
        # Scan children: either category folders containing project folders/zips, or direct project folders/zips
        $children = @(Get-ChildItem -LiteralPath $scanRoot -ErrorAction SilentlyContinue | Sort-Object Name)
        foreach ($ch in $children) {
            if ($ch.PSIsContainer) {
                if (Test-HasEdaFilesDirectly -DirPath $ch.FullName) {
                    [void]$entriesToProcess.Add([PSCustomObject]@{
                        Category  = 'default'
                        Name      = $ch.Name
                        Path      = $ch.FullName
                        IsArchive = $false
                    })
                } else {
                    # Treat as category folder
                    $catSlug = Get-SafeSlug -Name $ch.Name
                    if ($ch.Name -match 'POE|poe') { $catSlug = 'poe' }
                    elseif ($ch.Name -match '驱动|driver') { $catSlug = 'driver' }
                    elseif ($ch.Name -match '机器人|robot') { $catSlug = 'robotics' }
                    $subItems = @(Get-ChildItem -LiteralPath $ch.FullName -ErrorAction SilentlyContinue | Sort-Object Name)
                    foreach ($si in $subItems) {
                        if ($si.PSIsContainer) {
                            [void]$entriesToProcess.Add([PSCustomObject]@{
                                Category  = $catSlug
                                Name      = $si.Name
                                Path      = $si.FullName
                                IsArchive = $false
                            })
                        } elseif ($si.Extension.ToLowerInvariant() -in @('.zip', '.7z')) {
                            [void]$entriesToProcess.Add([PSCustomObject]@{
                                Category  = $catSlug
                                Name      = $si.Name
                                Path      = $si.FullName
                                IsArchive = $true
                            })
                        }
                    }
                }
            } elseif ($ch.Extension.ToLowerInvariant() -in @('.zip', '.7z')) {
                [void]$entriesToProcess.Add([PSCustomObject]@{
                    Category  = 'default'
                    Name      = $ch.Name
                    Path      = $ch.FullName
                    IsArchive = $true
                })
            }
        }
    }

    # Normalize each discovered project into SourcesRoot/<category>/<short_id>
    $usedIds = @{}
    foreach ($ent in $entriesToProcess) {
        $slug = Get-SafeSlug -Name $ent.Name
        $shortId = Get-ShortProjectId -Slug $slug
        if ($usedIds.ContainsKey($shortId)) {
            $usedIds[$shortId]++
            $shortId = $shortId + '_' + $usedIds[$shortId]
        } else {
            $usedIds[$shortId] = 1
        }
        $destDir = Join-Path (Join-Path $SourcesRoot $ent.Category) $shortId
        Remove-DirSafe -Path $destDir
        [void](New-Item -ItemType Directory -Force -Path $destDir)
        if ($ent.IsArchive) {
            Extract-ArchiveFile -ArchivePath $ent.Path -DestDir $destDir -SevenZipExe $SevenZipExe
        } else {
            Copy-DirSafe -SourceDir $ent.Path -DestDir $destDir
        }
        Expand-NestedArchives -RootDir $destDir -SevenZipExe $SevenZipExe

        # Classify files inside destDir (skip History)
        $allFiles = @(Get-ChildItem -LiteralPath $destDir -Recurse -File -ErrorAction SilentlyContinue | Where-Object {
            $parts = $_.DirectoryName -split '\\'
            $inHist = $false
            foreach ($pp in $parts) { if ($pp.ToLowerInvariant() -eq 'history') { $inHist = $true; break } }
            -not $inHist
        } | Sort-Object FullName)

        $schDoc = @(); $pcbDoc = @(); $oldSch = @(); $oldPcb = @()
        $kicadFiles = @(); $dsnFiles = @(); $brdFiles = @()
        $cadenceAscii = @(); $ascFiles = @(); $eproFiles = @()

        foreach ($f in $allFiles) {
            $ext = $f.Extension.ToLowerInvariant()
            if ($ext -eq '.schdoc') { $schDoc += $f.FullName }
            elseif ($ext -eq '.pcbdoc') { $pcbDoc += $f.FullName }
            elseif ($ext -eq '.sch') { $oldSch += $f.FullName }
            elseif ($ext -eq '.pcb') { $oldPcb += $f.FullName }
            elseif ($ext -in @('.kicad_pro', '.kicad_sch', '.kicad_pcb')) { $kicadFiles += $f.FullName }
            elseif ($ext -eq '.dsn') { $dsnFiles += $f.FullName }
            elseif ($ext -eq '.brd') { $brdFiles += $f.FullName }
            elseif ($ext -in @('.edf', '.edif', '.ebrd', '.edra', '.alg')) { $cadenceAscii += $f.FullName }
            elseif ($ext -eq '.asc') { $ascFiles += $f.FullName }
            elseif ($ext -in @('.epro', '.epro2')) { $eproFiles += $f.FullName }
        }

        $edaFormat = 'Unknown'
        $importMode = 'paired'
        $apiFileType = ''
        $schFiles = @()
        $pcbFiles = @()
        $bundleFiles = @()
        $warnings = @()

        if ($kicadFiles.Count -gt 0) {
            $edaFormat = 'KiCad'
            $importMode = 'single'
            $apiFileType = 'KiCad'
            $bundleFiles = $kicadFiles
        } elseif ($schDoc.Count -gt 0 -or $pcbDoc.Count -gt 0) {
            $edaFormat = 'Altium Designer'
            $importMode = 'paired'
            $apiFileType = 'Altium Designer'
            if ($schDoc.Count -gt 0) {
                $schFiles = @($schDoc)
            } elseif ($oldSch.Count -gt 0) {
                $schFiles = @($oldSch)
                $warnings += 'LEGACY_SCH_UPGRADED_TO_SCHDOC'
            }
            if ($pcbDoc.Count -gt 0) { $pcbFiles = @($pcbDoc) }
        } elseif ($eproFiles.Count -gt 0) {
            $edaFormat = 'EasyEDA Pro'
            $importMode = 'single'
            $apiFileType = 'JLCEDA Pro'
            $bundleFiles = @($eproFiles[0])
        } elseif ($cadenceAscii.Count -gt 0) {
            $edaFormat = 'OrCAD/Allegro ASCII'
            $importMode = 'single'
            $apiFileType = 'Allegro'
            $bundleFiles = $cadenceAscii
        } elseif ($brdFiles.Count -gt 0 -and (Test-EagleBrd -FilePath $brdFiles[0])) {
            $edaFormat = 'EAGLE'
            $importMode = 'paired'
            $apiFileType = 'EAGLE'
            $pcbFiles = @($brdFiles)
            if ($oldSch.Count -gt 0) { $schFiles = @($oldSch) }
        } elseif ($dsnFiles.Count -gt 0 -or $brdFiles.Count -gt 0) {
            $edaFormat = 'OrCAD/Allegro Binary'
            $importMode = 'blocked'
            $warnings += 'CADENCE_BINARY_REQUIRES_ASCII_PREEXPORT'
        } elseif ($oldSch.Count -gt 0 -or $oldPcb.Count -gt 0) {
            if ($oldSch.Count -gt 0 -and (Test-Ole2Header -Bytes (Read-MagicBytes -FilePath $oldSch[0] -Count 16))) {
                $edaFormat = 'Altium Designer'
                $apiFileType = 'Altium Designer'
                $warnings += 'LEGACY_SCH_UPGRADED_TO_SCHDOC'
            } else {
                $edaFormat = 'Protel'
                $apiFileType = 'Protel'
            }
            $importMode = 'paired'
            if ($oldSch.Count -gt 0) { $schFiles = @($oldSch) }
            if ($oldPcb.Count -gt 0) { $pcbFiles = @($oldPcb) }
        } elseif ($ascFiles.Count -gt 0) {
            if (Test-LtspiceAsc -FilePath $ascFiles[0]) {
                $edaFormat = 'LTspice'
                $apiFileType = 'LTspice'
            } else {
                $edaFormat = 'PADS'
                $apiFileType = 'PADS'
            }
            $importMode = 'single'
            $bundleFiles = @($ascFiles[0])
        }

        if ($importMode -eq 'paired') {
            if (@($schFiles).Count -eq 0) { $warnings += 'MISSING_SCH' }
            if (@($pcbFiles).Count -eq 0) { $warnings += 'MISSING_PCB' }
        }

        [void]$projects.Add([PSCustomObject]@{
            Id           = $slug
            ShortId      = $shortId
            Category     = $ent.Category
            OriginalName = $ent.Name
            SourceDir    = $destDir
            EdaFormat    = $edaFormat
            ImportMode   = $importMode
            ApiFileType  = $apiFileType
            SchFiles     = @($schFiles)
            PcbFiles     = @($pcbFiles)
            BundleFiles  = $bundleFiles
            Warnings     = $warnings
        })
    }

    Remove-DirSafe -Path $rawWork
    return $projects
}

function Get-Sha256Hex16 {
    param([string]$InputText)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = $sha.ComputeHash($Utf8NoBom.GetBytes($InputText))
        return ([System.BitConverter]::ToString($bytes) -replace '-', '').Substring(0, 16).ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }
}

function Set-JsonProp {
    param($Obj, [string]$Name, $Value)
    if ($Obj.PSObject.Properties[$Name]) {
        $Obj.$Name = $Value
    } else {
        $Obj | Add-Member -MemberType NoteProperty -Name $Name -Value $Value -Force
    }
}

function Get-JsonProp {
    param($Obj, [string]$Name)
    if ($null -eq $Obj) { return $null }
    if ($Obj.PSObject.Properties[$Name]) { return $Obj.$Name }
    return $null
}

$script:RxViaDiam = New-Object System.Text.RegularExpressions.Regex('"viaDiameter"\s*:\s*([0-9]+(?:\.[0-9]+)?)', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$script:RxHoleDiam = New-Object System.Text.RegularExpressions.Regex('"holeDiameter"\s*:\s*([0-9]+(?:\.[0-9]+)?)', [System.Text.RegularExpressions.RegexOptions]::Compiled)

function Sync-AdDefaultViaRuleInLines {
    param(
        [System.Collections.Generic.List[string]]$Lines,
        [bool]$CheckDocType = $true
    )
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $inPcb = (-not $CheckDocType)
    $viaRuleIdx = -1
    $viaCount = 0
    $minOd = [double]::PositiveInfinity
    $maxOd = 0.0
    $minHd = [double]::PositiveInfinity
    $maxHd = 0.0
    $pairCounts = @{}

    for ($i = 0; $i -lt $Lines.Count; $i++) {
        $line = $Lines[$i]
        if ($CheckDocType) {
            if ($line.Contains('"docType":"PCB"')) { $inPcb = $true; continue }
            elseif ($line.Contains('"docType":')) { $inPcb = $false; continue }
        }
        if (-not $inPcb) { continue }
        $headLen = [Math]::Min(80, $line.Length)
        if ($headLen -lt 15) { continue }
        $headPrefix = $line.Substring(0, $headLen)

        if ($headPrefix.Contains('"type":"VIA"')) {
            $mOd = $script:RxViaDiam.Match($line)
            $mHd = $script:RxHoleDiam.Match($line)
            if ($mOd.Success -and $mHd.Success) {
                $od = [double]::Parse($mOd.Groups[1].Value, $inv)
                $hd = [double]::Parse($mHd.Groups[1].Value, $inv)
                if ($od -gt 0 -and $hd -gt 0) {
                    $viaCount++
                    if ($od -lt $minOd) { $minOd = $od }
                    if ($od -gt $maxOd) { $maxOd = $od }
                    if ($hd -lt $minHd) { $minHd = $hd }
                    if ($hd -gt $maxHd) { $maxHd = $hd }
                    $pk = ([Math]::Round($od, 4).ToString($inv) + '|' + [Math]::Round($hd, 4).ToString($inv))
                    if ($pairCounts.ContainsKey($pk)) { $pairCounts[$pk] = $pairCounts[$pk] + 1 } else { $pairCounts[$pk] = 1 }
                }
            }
        } elseif ($viaRuleIdx -lt 0 -and $headPrefix.Contains('"type":"RULE"') -and $line.Contains('RADIUS') -and $line.Contains('"DEFAULT"') -and $line.Contains('||')) {
            $viaRuleIdx = $i
        }
    }

    if ($viaRuleIdx -lt 0 -or $viaCount -eq 0) {
        return [PSCustomObject]@{ Synced = $false; Summary = ''; ViaCount = $viaCount }
    }

    $rLine = $Lines[$viaRuleIdx]
    $sepIdx = $rLine.IndexOf('||')
    $rh = $rLine.Substring(0, $sepIdx)
    $rb = $rLine.Substring($sepIdx + 2)
    $tail = if ($rb.EndsWith('|')) { '|' } else { '' }
    try {
        $robj = ($rb.TrimEnd('|')) | ConvertFrom-Json
    } catch {
        return [PSCustomObject]@{ Synced = $false; Summary = ''; ViaCount = $viaCount }
    }
    if ((Get-JsonProp -Obj $robj -Name 'ruleState') -ne 'DEFAULT') {
        return [PSCustomObject]@{ Synced = $false; Summary = ''; ViaCount = $viaCount }
    }
    $rc = Get-JsonProp -Obj $robj -Name 'ruleContext'
    if ($null -eq $rc) {
        return [PSCustomObject]@{ Synced = $false; Summary = ''; ViaCount = $viaCount }
    }

    $mnR = [double](Get-JsonProp -Obj $rc -Name 'minRadius')
    $dfR = [double](Get-JsonProp -Obj $rc -Name 'defRadius')
    $mxR = [double](Get-JsonProp -Obj $rc -Name 'maxRadius')
    $mnI = [double](Get-JsonProp -Obj $rc -Name 'minInner')
    $dfI = [double](Get-JsonProp -Obj $rc -Name 'defInner')
    $mxI = [double](Get-JsonProp -Obj $rc -Name 'maxInner')

    # Strictly match untouched Altium factory default RoutingVias (locked 50/28 mil -> radii 25/14)
    $isAdFactoryDefault = (
        [Math]::Abs($mnR - 25.0) -lt 0.05 -and [Math]::Abs($dfR - 25.0) -lt 0.05 -and [Math]::Abs($mxR - 25.0) -lt 0.05 -and
        [Math]::Abs($mnI - 14.0) -lt 0.05 -and [Math]::Abs($dfI - 14.0) -lt 0.05 -and [Math]::Abs($mxI - 14.0) -lt 0.05
    )
    if (-not $isAdFactoryDefault) {
        return [PSCustomObject]@{ Synced = $false; Summary = ''; ViaCount = $viaCount }
    }

    $newMinR = [Math]::Round([Math]::Min($minOd / 2.0, 25.0), 4)
    $newMaxR = [Math]::Round([Math]::Max($maxOd / 2.0, 25.0), 4)
    $newMinI = [Math]::Round([Math]::Min($minHd / 2.0, 14.0), 4)
    $newMaxI = [Math]::Round([Math]::Max($maxHd / 2.0, 14.0), 4)

    # Skip if all actual vias already conform to 50/28 mil
    if ([Math]::Abs($newMinR - 25.0) -lt 0.05 -and [Math]::Abs($newMaxR - 25.0) -lt 0.05 -and
        [Math]::Abs($newMinI - 14.0) -lt 0.05 -and [Math]::Abs($newMaxI - 14.0) -lt 0.05) {
        return [PSCustomObject]@{ Synced = $false; Summary = ''; ViaCount = $viaCount }
    }

    # Pick the board's most common via size as the new default (preferred) via rule
    $bestKey = ''
    $bestCnt = -1
    foreach ($kv in $pairCounts.GetEnumerator()) {
        if ($kv.Value -gt $bestCnt) {
            $bestCnt = $kv.Value
            $bestKey = [string]$kv.Key
        }
    }
    $bestParts = $bestKey -split '\|'
    $modeOd = [double]::Parse($bestParts[0], $inv)
    $modeHd = [double]::Parse($bestParts[1], $inv)
    $newDefR = [Math]::Round($modeOd / 2.0, 4)
    $newDefI = [Math]::Round($modeHd / 2.0, 4)

    Set-JsonProp -Obj $rc -Name 'minRadius' -Value $newMinR
    Set-JsonProp -Obj $rc -Name 'defRadius' -Value $newDefR
    Set-JsonProp -Obj $rc -Name 'maxRadius' -Value $newMaxR
    Set-JsonProp -Obj $rc -Name 'minInner'  -Value $newMinI
    Set-JsonProp -Obj $rc -Name 'defInner'  -Value $newDefI
    Set-JsonProp -Obj $rc -Name 'maxInner'  -Value $newMaxI

    $Lines[$viaRuleIdx] = $rh + '||' + ($robj | ConvertTo-Json -Compress -Depth 20) + $tail
    $sum = ('OD {0}..{1} / HD {2}..{3} mil (def {4}/{5})' -f `
        ([Math]::Round($newMinR * 2.0, 2).ToString($inv)), `
        ([Math]::Round($newMaxR * 2.0, 2).ToString($inv)), `
        ([Math]::Round($newMinI * 2.0, 2).ToString($inv)), `
        ([Math]::Round($newMaxI * 2.0, 2).ToString($inv)), `
        ([Math]::Round($modeOd, 2).ToString($inv)), `
        ([Math]::Round($modeHd, 2).ToString($inv)))
    return [PSCustomObject]@{ Synced = $true; Summary = $sum; ViaCount = $viaCount }
}

function Repair-EpruContent {
    param(
        [string]$EpruText,
        [bool]$SyncViaRules = $true,
        [bool]$LinkFootprints = $true
    )
    $rawLines = $EpruText -split "`r?`n"
    $lines = New-Object 'System.Collections.Generic.List[string]'
    foreach ($rl in $rawLines) { [void]$lines.Add($rl) }

    $changed = $false
    $boardUuid = $null
    $boundCount = 0

    # Pass 1: find BOARD UUID, bind PCB META board, and collect SCH/PCB component & device indices
    $curDocType = ''
    $curDocUuid = ''
    $curDocHeadIdx = -1

    $pcbDevFp = @{}      # pcb_dev_uuid -> fp_uuid
    $pcbComps = @{}      # comp_id -> @{ des; uid; dev }
    $schDevsEmpty = @{}  # sch_dev_uuid -> @{ docHeadIdx; metaIdx }
    $schComps = @{}      # comp_id -> @{ des; uid; dev; devAttrIdx }
    $pcbMetaToBind = New-Object 'System.Collections.Generic.List[int]'
    $boardUuids = New-Object 'System.Collections.Generic.List[string]'
    $schUuids = New-Object 'System.Collections.Generic.List[string]'
    $schPageMetas = New-Object 'System.Collections.Generic.List[int]'
    $pcbDocCount = 0

    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        if ($line.Length -lt 15 -or (-not $line.Contains('||'))) { continue }
        $headLen = [Math]::Min(90, $line.Length)
        $hp = $line.Substring(0, $headLen)

        if ($hp.Contains('"type":"DOCHEAD"')) {
            $sep = $line.IndexOf('||')
            try {
                $b = ($line.Substring($sep + 2).TrimEnd('|')) | ConvertFrom-Json
                $curDocType = [string](Get-JsonProp -Obj $b -Name 'docType')
                $curDocUuid = [string](Get-JsonProp -Obj $b -Name 'uuid')
                $curDocHeadIdx = $i
                if ($curDocType -eq 'BOARD' -and $curDocUuid) {
                    if (-not $boardUuid) { $boardUuid = $curDocUuid }
                    if (-not $boardUuids.Contains($curDocUuid)) { [void]$boardUuids.Add($curDocUuid) }
                } elseif ($curDocType -eq 'SCH' -and $curDocUuid) {
                    if (-not $schUuids.Contains($curDocUuid)) { [void]$schUuids.Add($curDocUuid) }
                } elseif ($curDocType -eq 'PCB') {
                    $pcbDocCount++
                }
            } catch {
                $curDocType = ''
                $curDocUuid = ''
                $curDocHeadIdx = -1
            }
            continue
        }

        if ($curDocType -eq 'SCH_PAGE' -and $hp.Contains('"type":"META"')) {
            [void]$schPageMetas.Add($i)
            continue
        }

        if ($curDocType -eq 'PCB' -and $hp.Contains('"type":"META"') -and $line.Contains('"board":""')) {
            [void]$pcbMetaToBind.Add($i)
            continue
        }

        if (-not $LinkFootprints) { continue }

        if ($curDocType -eq 'DEVICE' -and $hp.Contains('"type":"META"')) {
            $sep = $line.IndexOf('||')
            try {
                $b = ($line.Substring($sep + 2).TrimEnd('|')) | ConvertFrom-Json
                $attrs = Get-JsonProp -Obj $b -Name 'attributes'
                $fpVal = [string](Get-JsonProp -Obj $attrs -Name 'Footprint')
                if ($fpVal -and $fpVal.Trim()) {
                    $pcbDevFp[$curDocUuid] = $fpVal.Trim()
                } else {
                    $schDevsEmpty[$curDocUuid] = @{ docHeadIdx = $curDocHeadIdx; metaIdx = $i }
                }
            } catch {}
        } elseif ($curDocType -eq 'PCB') {
            if ($hp.Contains('"type":"COMPONENT"')) {
                $sep = $line.IndexOf('||')
                try {
                    $h = ($line.Substring(0, $sep)) | ConvertFrom-Json
                    $b = ($line.Substring($sep + 2).TrimEnd('|')) | ConvertFrom-Json
                    $cid = [string](Get-JsonProp -Obj $h -Name 'id')
                    $attrs = Get-JsonProp -Obj $b -Name 'attrs'
                    if ($cid) {
                        $ckey = $curDocUuid + '|' + $cid
                        $pcbComps[$ckey] = @{
                            des = [string](Get-JsonProp -Obj $attrs -Name 'Designator')
                            uid = [string](Get-JsonProp -Obj $attrs -Name 'Unique ID')
                            dev = [string](Get-JsonProp -Obj $attrs -Name 'Device')
                        }
                    }
                } catch {}
            } elseif ($hp.Contains('"type":"ATTR"') -and ($line.Contains('"Designator"') -or $line.Contains('"Unique ID"') -or $line.Contains('"Device"'))) {
                $sep = $line.IndexOf('||')
                try {
                    $b = ($line.Substring($sep + 2).TrimEnd('|')) | ConvertFrom-Json
                    $parentId = [string](Get-JsonProp -Obj $b -Name 'parentId')
                    $pkey = $curDocUuid + '|' + $parentId
                    if ($parentId -and $pcbComps.ContainsKey($pkey)) {
                        $k = [string](Get-JsonProp -Obj $b -Name 'key')
                        $v = [string](Get-JsonProp -Obj $b -Name 'value')
                        if ($k -eq 'Designator') { $pcbComps[$pkey]['des'] = $v }
                        elseif ($k -eq 'Unique ID') { $pcbComps[$pkey]['uid'] = $v }
                        elseif ($k -eq 'Device') { $pcbComps[$pkey]['dev'] = $v }
                    }
                } catch {}
            }
        } elseif ($curDocType -eq 'SCH_PAGE') {
            if ($hp.Contains('"type":"COMPONENT"')) {
                $sep = $line.IndexOf('||')
                try {
                    $h = ($line.Substring(0, $sep)) | ConvertFrom-Json
                    $b = ($line.Substring($sep + 2).TrimEnd('|')) | ConvertFrom-Json
                    $cid = [string](Get-JsonProp -Obj $h -Name 'id')
                    $attrs = Get-JsonProp -Obj $b -Name 'attrs'
                    if ($cid) {
                        $ckey = $curDocUuid + '|' + $cid
                        $schComps[$ckey] = @{
                            des        = [string](Get-JsonProp -Obj $attrs -Name 'Designator')
                            uid        = [string](Get-JsonProp -Obj $attrs -Name 'Unique ID')
                            dev        = [string](Get-JsonProp -Obj $attrs -Name 'Device')
                            devAttrIdx = -1
                        }
                    }
                } catch {}
            } elseif ($hp.Contains('"type":"ATTR"') -and ($line.Contains('"Designator"') -or $line.Contains('"Unique ID"') -or $line.Contains('"Device"'))) {
                $sep = $line.IndexOf('||')
                try {
                    $b = ($line.Substring($sep + 2).TrimEnd('|')) | ConvertFrom-Json
                    $parentId = [string](Get-JsonProp -Obj $b -Name 'parentId')
                    $pkey = $curDocUuid + '|' + $parentId
                    if ($parentId -and $schComps.ContainsKey($pkey)) {
                        $k = [string](Get-JsonProp -Obj $b -Name 'key')
                        $v = [string](Get-JsonProp -Obj $b -Name 'value')
                        if ($k -eq 'Designator') { $schComps[$pkey]['des'] = $v }
                        elseif ($k -eq 'Unique ID') { $schComps[$pkey]['uid'] = $v }
                        elseif ($k -eq 'Device') {
                            $schComps[$pkey]['dev'] = $v
                            $schComps[$pkey]['devAttrIdx'] = $i
                        }
                    }
                } catch {}
            }
        }
    }

    # Repair 1: Bind PCB META -> primary Board UUID
    if ($boardUuid -and $pcbMetaToBind.Count -gt 0) {
        foreach ($mi in $pcbMetaToBind) {
            $lines[$mi] = $lines[$mi].Replace('"board":""', ('"board":"' + $boardUuid + '"'))
            $boundCount++
            $changed = $true
        }
    }

    # Repair 1b: Consolidate multi-sheet SCH imports into one unified SCH under primary Board (single-PCB projects)
    $dropDocUuids = @{}
    if ($pcbDocCount -le 1 -and $schUuids.Count -gt 1) {
        $primarySch = $schUuids[0]
        for ($si = 1; $si -lt $schUuids.Count; $si++) { $dropDocUuids[$schUuids[$si]] = $true }
        for ($bi = 1; $bi -lt $boardUuids.Count; $bi++) { $dropDocUuids[$boardUuids[$bi]] = $true }
        $pageOrder = 0
        foreach ($pmi in $schPageMetas) {
            $pageOrder++
            $pLine = $lines[$pmi]
            $pSep = $pLine.IndexOf('||')
            $ph = $pLine.Substring(0, $pSep)
            $pb = $pLine.Substring($pSep + 2)
            $pTail = if ($pb.EndsWith('|')) { '|' } else { '' }
            try {
                $pObj = ($pb.TrimEnd('|')) | ConvertFrom-Json
                $curSch = [string](Get-JsonProp -Obj $pObj -Name 'schematic')
                if ($curSch -and $dropDocUuids.ContainsKey($curSch)) {
                    Set-JsonProp -Obj $pObj -Name 'schematic' -Value $primarySch
                    Set-JsonProp -Obj $pObj -Name 'zIndex' -Value $pageOrder
                    $lines[$pmi] = $ph + '||' + ($pObj | ConvertTo-Json -Compress -Depth 20) + $pTail
                    $changed = $true
                }
            } catch {}
        }
    }

    # Repair 2: Sync untouched Altium factory default RoutingVias (50/28 mil locked)
    $viaSynced = $false
    $viaSummary = ''
    if ($SyncViaRules) {
        $vr = Sync-AdDefaultViaRuleInLines -Lines $lines -CheckDocType $true
        if ($vr.Synced) {
            $viaSynced = $true
            $viaSummary = $vr.Summary
            $changed = $true
        }
    }

    # Repair 3: Link empty SCH DEVICE Footprints to matching PCB FOOTPRINT UUIDs
    $fpLinked = 0
    $fpTotal = 0
    $devCloned = 0
    if ($LinkFootprints -and $pcbComps.Count -gt 0 -and $schDevsEmpty.Count -gt 0) {
        $pairFps = @{}
        $uidFps = @{}
        $desFps = @{}
        foreach ($pc in $pcbComps.Values) {
            $pdev = $pc['dev']
            if (-not $pdev -or (-not $pcbDevFp.ContainsKey($pdev))) { continue }
            $fp = $pcbDevFp[$pdev]
            $u = $pc['uid']
            $d = $pc['des']
            if ($u -and $d) {
                $pk = $u + "`t" + $d
                if (-not $pairFps.ContainsKey($pk)) { $pairFps[$pk] = @{} }
                $pairFps[$pk][$fp] = $true
            }
            if ($u) {
                if (-not $uidFps.ContainsKey($u)) { $uidFps[$u] = @{} }
                $uidFps[$u][$fp] = $true
            }
            if ($d) {
                if (-not $desFps.ContainsKey($d)) { $desFps[$d] = @{} }
                $desFps[$d][$fp] = $true
            }
        }

        $devToFps = @{}    # sch_dev_uuid -> hashtable of fp_uuid -> $true
        $compToFp = @{}    # sch_comp_id -> fp_uuid
        foreach ($kv in $schComps.GetEnumerator()) {
            $cid = [string]$kv.Key
            $sc = $kv.Value
            if (-not $sc['des']) { continue }
            $sdev = $sc['dev']
            if (-not $sdev -or (-not $schDevsEmpty.ContainsKey($sdev))) { continue }
            $fpTotal++

            $u = $sc['uid']
            $d = $sc['des']
            $fp = $null
            if ($u -and $d) {
                $pk = $u + "`t" + $d
                if ($pairFps.ContainsKey($pk) -and $pairFps[$pk].Count -eq 1) {
                    $fp = @($pairFps[$pk].Keys)[0]
                }
            }
            if (-not $fp -and $u -and $uidFps.ContainsKey($u) -and $uidFps[$u].Count -eq 1) {
                $fp = @($uidFps[$u].Keys)[0]
            }
            if (-not $fp -and $d -and $desFps.ContainsKey($d) -and $desFps[$d].Count -eq 1) {
                $fp = @($desFps[$d].Keys)[0]
            }

            if ($fp) {
                $fpLinked++
                $compToFp[$cid] = $fp
                if (-not $devToFps.ContainsKey($sdev)) { $devToFps[$sdev] = @{} }
                $devToFps[$sdev][$fp] = $true
            }
        }

        if ($fpLinked -gt 0) {
            $clonedDevMap = @{}  # "sdev:fp" -> target_dev_uuid
            $extraInserts = New-Object System.Collections.ArrayList

            foreach ($kv in $devToFps.GetEnumerator()) {
                $sdev = [string]$kv.Key
                $fpsSorted = @($kv.Value.Keys | Sort-Object)
                $primaryFp = [string]$fpsSorted[0]
                $info = $schDevsEmpty[$sdev]
                $mi = [int]$info['metaIdx']
                $dhi = [int]$info['docHeadIdx']

                $mLine = $lines[$mi]
                $sep = $mLine.IndexOf('||')
                $mh = $mLine.Substring(0, $sep)
                $mb = $mLine.Substring($sep + 2)
                $mTail = if ($mb.EndsWith('|')) { '|' } else { '' }
                $mBodyRaw = $mb.TrimEnd('|')

                $mObj = $mBodyRaw | ConvertFrom-Json
                if (-not (Get-JsonProp -Obj $mObj -Name 'attributes')) {
                    Set-JsonProp -Obj $mObj -Name 'attributes' -Value ([PSCustomObject]@{})
                }
                Set-JsonProp -Obj $mObj.attributes -Name 'Footprint' -Value $primaryFp
                $lines[$mi] = $mh + '||' + ($mObj | ConvertTo-Json -Compress -Depth 20) + $mTail
                $clonedDevMap[($sdev + ':' + $primaryFp)] = $sdev
                $changed = $true

                if ($fpsSorted.Count -gt 1) {
                    $dhLine = $lines[$dhi]
                    $dhSep = $dhLine.IndexOf('||')
                    $dhh = $dhLine.Substring(0, $dhSep)
                    $dhb = $dhLine.Substring($dhSep + 2)
                    $dhTail = if ($dhb.EndsWith('|')) { '|' } else { '' }
                    $dhBodyRaw = $dhb.TrimEnd('|')

                    for ($fi = 1; $fi -lt $fpsSorted.Count; $fi++) {
                        $extraFp = [string]$fpsSorted[$fi]
                        $newUuid = Get-Sha256Hex16 -InputText ($sdev + ':' + $extraFp)
                        $clonedDevMap[($sdev + ':' + $extraFp)] = $newUuid

                        $dhObj2 = $dhBodyRaw | ConvertFrom-Json
                        Set-JsonProp -Obj $dhObj2 -Name 'uuid' -Value $newUuid
                        $newDhLine = $dhh + '||' + ($dhObj2 | ConvertTo-Json -Compress -Depth 20) + $dhTail

                        $mObj2 = $mBodyRaw | ConvertFrom-Json
                        $origTitle = [string](Get-JsonProp -Obj $mObj2 -Name 'title')
                        if (-not $origTitle) { $origTitle = 'dev' }
                        $fpTag = if ($extraFp.Length -ge 4) { $extraFp.Substring(0, 4) } else { $extraFp }
                        Set-JsonProp -Obj $mObj2 -Name 'title' -Value ($origTitle + '_' + $fpTag)
                        if (-not (Get-JsonProp -Obj $mObj2 -Name 'attributes')) {
                            Set-JsonProp -Obj $mObj2 -Name 'attributes' -Value ([PSCustomObject]@{})
                        }
                        Set-JsonProp -Obj $mObj2.attributes -Name 'Footprint' -Value $extraFp
                        $newMetaLine = $mh + '||' + ($mObj2 | ConvertTo-Json -Compress -Depth 20) + $mTail

                        [void]$extraInserts.Add([PSCustomObject]@{
                            InsertAfter = $mi
                            DhLine      = $newDhLine
                            MetaLine    = $newMetaLine
                        })
                        $devCloned++
                    }
                }
            }

            # Repoint SCH component ATTR Device lines that moved to cloned DEVICE docs
            foreach ($kv in $compToFp.GetEnumerator()) {
                $cid = [string]$kv.Key
                $fp = [string]$kv.Value
                $sc = $schComps[$cid]
                $targetDev = $clonedDevMap[($sc['dev'] + ':' + $fp)]
                $ai = [int]$sc['devAttrIdx']
                if ($targetDev -and $targetDev -ne $sc['dev'] -and $ai -ge 0) {
                    $aLine = $lines[$ai]
                    $aSep = $aLine.IndexOf('||')
                    $ah = $aLine.Substring(0, $aSep)
                    $ab = $aLine.Substring($aSep + 2)
                    $aTail = if ($ab.EndsWith('|')) { '|' } else { '' }
                    $aObj = ($ab.TrimEnd('|')) | ConvertFrom-Json
                    Set-JsonProp -Obj $aObj -Name 'value' -Value $targetDev
                    $lines[$ai] = $ah + '||' + ($aObj | ConvertTo-Json -Compress -Depth 20) + $aTail
                }
            }

            # Insert cloned DEVICE docs after their source META in reverse index order
            if ($extraInserts.Count -gt 0) {
                $sortedIns = @($extraInserts | Sort-Object -Property InsertAfter -Descending)
                foreach ($ins in $sortedIns) {
                    $lines.Insert($ins.InsertAfter + 1, $ins.MetaLine)
                    $lines.Insert($ins.InsertAfter + 1, $ins.DhLine)
                }
            }
        }
    }

    if ($dropDocUuids.Count -gt 0) {
        $filtered = New-Object 'System.Collections.Generic.List[string]'
        $skipping = $false
        foreach ($fl in $lines) {
            if ($fl.Length -ge 15 -and $fl.Substring(0, [Math]::Min(90, $fl.Length)).Contains('"type":"DOCHEAD"') -and $fl.Contains('||')) {
                $skipping = $false
                try {
                    $db = ($fl.Substring($fl.IndexOf('||') + 2).TrimEnd('|')) | ConvertFrom-Json
                    $ddt = [string](Get-JsonProp -Obj $db -Name 'docType')
                    $ddu = [string](Get-JsonProp -Obj $db -Name 'uuid')
                    if (($ddt -eq 'BOARD' -or $ddt -eq 'SCH') -and $ddu -and $dropDocUuids.ContainsKey($ddu)) {
                        $skipping = $true
                    }
                } catch {}
            }
            if (-not $skipping) { [void]$filtered.Add($fl) }
        }
        $lines = $filtered
        $changed = $true
    }

    return [PSCustomObject]@{
        Text             = if ($changed) { ($lines -join "`n") } else { $EpruText }
        Changed          = $changed
        BoardUuid        = $boardUuid
        BoundCount       = $boundCount
        ViaRuleSynced    = $viaSynced
        ViaRuleSummary   = $viaSummary
        FootprintsLinked = $fpLinked
        FootprintsTotal  = $fpTotal
        DevicesCloned    = $devCloned
    }
}

function Repair-Eprj3BoardBinding {
    param(
        [string]$Eprj3Dir,
        [bool]$SyncViaRules = $true
    )
    $eprj3Files = @(Get-ChildItem -LiteralPath $Eprj3Dir -Filter '*.eprj3' -File -ErrorAction SilentlyContinue)
    if ($eprj3Files.Count -eq 0) { return [PSCustomObject]@{ BoardUuid = $null; Patched = 0; ViaRuleSynced = $false } }
    $eprj3File = $eprj3Files[0].FullName
    $raw = Read-Utf8Text -Path $eprj3File
    $data = $raw | ConvertFrom-Json
    $boardUuid = $null
    $patched = 0
    if ($data.profile -and $data.profile.boards -and $data.profile.pcbs) {
        $boardProps = @($data.profile.boards.PSObject.Properties)
        $pcbProps = @($data.profile.pcbs.PSObject.Properties)
        if ($boardProps.Count -gt 0 -and $pcbProps.Count -gt 0) {
            $boardUuid = [string]$boardProps[0].Name
            foreach ($pp in $pcbProps) {
                if (-not $pp.Value.board) {
                    $pp.Value.board = $boardUuid
                    $patched++
                }
            }
            if ($patched -gt 0) {
                $jsonOut = $data | ConvertTo-Json -Depth 20
                Write-Utf8NoBom -Path $eprj3File -Text $jsonOut
            }
        }
    }
    $viaSynced = $false
    $pcbDir = Join-Path $Eprj3Dir 'pcb'
    if (Test-Path -LiteralPath $pcbDir) {
        $epcbs = @(Get-ChildItem -LiteralPath $pcbDir -Filter '*.epcb2' -File -ErrorAction SilentlyContinue)
        foreach ($ep in $epcbs) {
            $txt = Read-Utf8Text -Path $ep.FullName
            $rawLines = $txt -split "`r?`n"
            $lineList = New-Object 'System.Collections.Generic.List[string]'
            foreach ($rl in $rawLines) { [void]$lineList.Add($rl) }
            $changed = $false
            if ($boardUuid) {
                for ($i = 0; $i -lt $lineList.Count; $i++) {
                    $l = $lineList[$i]
                    if ($l.Length -gt 20 -and $l.Substring(0, [Math]::Min(60, $l.Length)).Contains('"type":"META"') -and $l.Contains('"board":""')) {
                        $lineList[$i] = $l.Replace('"board":""', ('"board":"' + $boardUuid + '"'))
                        $changed = $true
                    }
                }
            }
            if ($SyncViaRules) {
                $vr = Sync-AdDefaultViaRuleInLines -Lines $lineList -CheckDocType $false
                if ($vr.Synced) {
                    $changed = $true
                    $viaSynced = $true
                }
            }
            if ($changed) {
                Write-Utf8NoBom -Path $ep.FullName -Text ($lineList -join "`n")
            }
        }
    }
    return [PSCustomObject]@{ BoardUuid = $boardUuid; Patched = $patched; ViaRuleSynced = $viaSynced }
}

function Reset-Eprj3CbbFlag {
    param([string]$Eprj3Dir)
    $eprj3Files = @(Get-ChildItem -LiteralPath $Eprj3Dir -Filter '*.eprj3' -File -ErrorAction SilentlyContinue)
    foreach ($ef in $eprj3Files) {
        try {
            $raw = Read-Utf8Text -Path $ef.FullName
            $obj = $raw | ConvertFrom-Json
            if ($obj -and $obj.PSObject.Properties['cbb_project'] -and ($obj.cbb_project -eq 1 -or $obj.cbb_project -eq $true)) {
                $obj.cbb_project = 0
                Write-Utf8NoBom -Path $ef.FullName -Text ($obj | ConvertTo-Json -Depth 20)
            }
        } catch {}
    }
}

function Process-Epro2Archive {
    param(
        [string]$SourceEpro2,
        [string]$NormalOutPath,
        [string]$CbbOutPath,
        [bool]$SyncViaRules = $true,
        [bool]$LinkFootprints = $true
    )
    $entries = New-Object System.Collections.ArrayList
    $za = [System.IO.Compression.ZipFile]::OpenRead($SourceEpro2)
    try {
        foreach ($e in $za.Entries) {
            $ms = New-Object System.IO.MemoryStream
            $es = $e.Open()
            try { $es.CopyTo($ms) } finally { $es.Dispose() }
            [void]$entries.Add([PSCustomObject]@{
                FullName = $e.FullName
                Bytes    = $ms.ToArray()
            })
            $ms.Dispose()
        }
    } finally {
        $za.Dispose()
    }

    $boardUuid = $null
    $boundCount = 0
    $viaRuleSynced = $false
    $viaRuleSummary = ''
    $fpLinked = 0
    $fpTotal = 0
    $devCloned = 0
    $patchedCbb = $false

    $normList = New-Object System.Collections.ArrayList
    $cbbList = New-Object System.Collections.ArrayList

    foreach ($ent in $entries) {
        $name = $ent.FullName
        $normBytes = $ent.Bytes
        if ($name.ToLowerInvariant().EndsWith('.epru')) {
            $text = [System.Text.Encoding]::UTF8.GetString($normBytes)
            $res = Repair-EpruContent -EpruText $text -SyncViaRules $SyncViaRules -LinkFootprints $LinkFootprints
            $boardUuid = $res.BoardUuid
            $boundCount = $res.BoundCount
            $viaRuleSynced = $res.ViaRuleSynced
            $viaRuleSummary = $res.ViaRuleSummary
            $fpLinked = $res.FootprintsLinked
            $fpTotal = $res.FootprintsTotal
            $devCloned = $res.DevicesCloned
            if ($res.Changed) {
                $normBytes = $Utf8NoBom.GetBytes($res.Text)
            }
        }

        $cbbBytes = $normBytes
        if ($name.ToLowerInvariant().EndsWith('.json')) {
            $jtxt = [System.Text.Encoding]::UTF8.GetString($normBytes)
            try {
                $jobj = $jtxt | ConvertFrom-Json
                if ($jobj -and $jobj.PSObject.Properties['cbb_project']) {
                    $jobj.cbb_project = $true
                    $cbbBytes = $Utf8NoBom.GetBytes(($jobj | ConvertTo-Json -Depth 10))
                    $patchedCbb = $true
                }
            } catch {}
        }

        [void]$normList.Add([PSCustomObject]@{ FullName = $name; Bytes = $normBytes })
        [void]$cbbList.Add([PSCustomObject]@{ FullName = $name; Bytes = $cbbBytes })
    }

    function Write-ZipEntries {
        param([string]$OutPath, $List)
        $parent = Split-Path -Parent $OutPath
        if ($parent -and -not (Test-Path -LiteralPath $parent)) {
            [void](New-Item -ItemType Directory -Force -Path $parent)
        }
        $tmp = $OutPath + '.tmp'
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }
        $fs = [System.IO.File]::Create($tmp)
        $zout = New-Object System.IO.Compression.ZipArchive($fs, [System.IO.Compression.ZipArchiveMode]::Create, $false)
        try {
            foreach ($item in $List) {
                $ze = $zout.CreateEntry($item.FullName, [System.IO.Compression.CompressionLevel]::Optimal)
                $zs = $ze.Open()
                try {
                    if ($item.Bytes.Length -gt 0) {
                        $zs.Write($item.Bytes, 0, $item.Bytes.Length)
                    }
                } finally {
                    $zs.Dispose()
                }
            }
        } finally {
            $zout.Dispose()
            $fs.Dispose()
        }
        if (Test-Path -LiteralPath $OutPath) { Remove-Item -LiteralPath $OutPath -Force }
        Move-Item -LiteralPath $tmp -Destination $OutPath -Force
    }

    if ($NormalOutPath) {
        Write-ZipEntries -OutPath $NormalOutPath -List $normList
    }
    if ($CbbOutPath) {
        if (-not $patchedCbb) {
            throw "No cbb_project key found in JSON inside $SourceEpro2"
        }
        Write-ZipEntries -OutPath $CbbOutPath -List $cbbList
    }

    return [PSCustomObject]@{
        BoardUuid        = $boardUuid
        BoundCount       = $boundCount
        ViaRuleSynced    = $viaRuleSynced
        ViaRuleSummary   = $viaRuleSummary
        FootprintsLinked = $fpLinked
        FootprintsTotal  = $fpTotal
        DevicesCloned    = $devCloned
        PatchedCbb       = $patchedCbb
    }
}

function Write-ReportFiles {
    param($Report, [string]$OutRoot)

    $jsonPath = Join-Path $OutRoot 'conversion_report.json'
    Write-Utf8NoBom -Path $jsonPath -Text ($Report | ConvertTo-Json -Depth 12)

    $s = $Report.summary
    $md = New-Object System.Collections.ArrayList
    [void]$md.Add('# EDA to EasyEDA Pro Conversion & Verification Report')
    [void]$md.Add('')
    [void]$md.Add('- **Generated at**: `' + $Report.generated_at + '`')
    [void]$md.Add('- **Client**: `' + $Report.client_distribution + ' ' + $Report.client_version + '` (`' + $Report.client_executable + '`)')
    [void]$md.Add('- **Runtime**: `PowerShell ' + $Report.shell_version + '` (zero Python / zero Node)')
    $viaSum = if ($s.PSObject.Properties['via_rules_synced']) { $s.via_rules_synced } else { 0 }
    $fpSum = if ($s.PSObject.Properties['footprints_linked']) { $s.footprints_linked } else { 0 }
    [void]$md.Add(('- **Summary**: Total **{0}** | Full Success **{1}** | Partial **{2}** | Cadence Binary Blocked **{3}** | Failed **{4}** | CBB Verified **{5}** | AD Via Rules Synced **{6}** | SCH→PCB Footprints Linked **{7}**' -f $s.total, $s.success_full, $s.partial, $s.blocked_cadence, $s.failed, $s.cbb_verified, $viaSum, $fpSum))
    [void]$md.Add('- **Elapsed**: ' + $Report.elapsed_sec + ' s')
    [void]$md.Add('')
    [void]$md.Add('| # | Group | Project ID | Format | Status | Board (SCH/PCB) | CBB | DRC (SCH/PCB) | Note |')
    [void]$md.Add('| :---: | :---: | :--- | :---: | :---: | :---: | :---: | :---: | :--- |')

    $idx = 0
    foreach ($r in $Report.results) {
        $idx++
        $bTxt = '-'
        if ($r.PSObject.Properties['reimport_board'] -and $r.reimport_board) {
            $sp = if ($r.reimport_board.PSObject.Properties['schPages']) { [int]$r.reimport_board.schPages } else { 0 }
            $schFlag = if ($r.reimport_board.hasSchematic) { if ($sp -gt 1) { "${sp}p" } else { 'Y' } } else { 'N' }
            $pcbFlag = if ($r.reimport_board.hasPcb) { 'Y' } else { 'N' }
            $bTxt = "SCH:$schFlag / PCB:$pcbFlag"
        } elseif ($r.status -eq 'SUCCESS') {
            $bTxt = 'Bound'
        }
        $cbbTxt = if ($r.cbb_verified) { 'true' } else { '-' }
        $drcTxt = '-'
        if ($r.PSObject.Properties['drc'] -and $r.drc) {
            $dParts = @()
            if ($r.drc.PSObject.Properties['sch'] -and $r.drc.sch -and $r.drc.sch.ok) {
                $sv = $r.drc.sch.value
                $dParts += ('S:{0}E/{1}W' -f ($sv.fatal + $sv.errors), $sv.warnings)
            }
            if ($r.drc.PSObject.Properties['pcb'] -and $r.drc.pcb -and $r.drc.pcb.ok) {
                $pv = $r.drc.pcb.value
                $dParts += ('P:{0}' -f $pv.totalCount)
            }
            if ($dParts.Count -gt 0) { $drcTxt = ($dParts -join ' ') }
        }
        [void]$md.Add(('| {0} | `{1}` | `{2}` | {3} | {4} | {5} | {6} | {7} | {8} |' -f $idx, $r.category, $r.short_id, $r.eda_format, $r.status, $bTxt, $cbbTxt, $drcTxt, $r.note))
    }

    # Optional DRC Breakdown section
    $drcDetailsMd = New-Object System.Collections.ArrayList
    foreach ($r in $Report.results) {
        if (-not ($r.PSObject.Properties['drc'] -and $r.drc)) { continue }
        $seg = @()
        if ($r.drc.PSObject.Properties['sch'] -and $r.drc.sch -and $r.drc.sch.ok) {
            $sv = $r.drc.sch.value
            $topR = if ($sv.PSObject.Properties['topRules'] -and $sv.topRules) { @($sv.topRules) } else { @() }
            if ($topR.Count -gt 0) {
                $rStr = (@($topR | ForEach-Object { ('{0} ({1})' -f $_.rule, $_.count) }) -join ', ')
                $seg += ('SCH: ' + $rStr)
            }
        }
        if ($r.drc.PSObject.Properties['pcb'] -and $r.drc.pcb -and $r.drc.pcb.ok) {
            $pv = $r.drc.pcb.value
            $topB = if ($pv.PSObject.Properties['topBreakdown'] -and $pv.topBreakdown) { @($pv.topBreakdown) } else { @() }
            if ($topB.Count -gt 0) {
                $bStr = (@($topB | ForEach-Object { ('{0} ({1})' -f $_.category, $_.count) }) -join ', ')
                $seg += ('PCB: ' + $bStr)
            } elseif ($pv.PSObject.Properties['topGroups'] -and $pv.topGroups) {
                $nonZero = @($pv.topGroups | Where-Object { $_.count -gt 0 })
                if ($nonZero.Count -gt 0) {
                    $gStr = (@($nonZero | ForEach-Object { ('{0} ({1})' -f $_.name, $_.count) }) -join ', ')
                    $seg += ('PCB groups: ' + $gStr)
                }
            }
        }
        if ($seg.Count -gt 0) {
            [void]$drcDetailsMd.Add(('- **`{0}/{1}`** — {2}' -f $r.category, $r.short_id, ($seg -join ' | ')))
        }
    }
    if ($drcDetailsMd.Count -gt 0) {
        [void]$md.Add('')
        [void]$md.Add('## DRC Breakdown')
        [void]$md.Add('')
        foreach ($dl in $drcDetailsMd) { [void]$md.Add($dl) }
    }

    $mdPath = Join-Path $OutRoot 'REPORT.md'
    Write-Utf8NoBom -Path $mdPath -Text ($md -join "`n")

    # Build self-contained offline dashboard.html
    $cardsHtml = New-Object System.Text.StringBuilder
    foreach ($r in $Report.results) {
        $badgeClass = 'st-fail'
        if ($r.status -eq 'SUCCESS') { $badgeClass = 'st-ok' }
        elseif ($r.status -like 'PARTIAL*') { $badgeClass = 'st-warn' }
        elseif ($r.status -like 'BLOCKED*') { $badgeClass = 'st-block' }

        $imgBlock = ''
        if ($r.previews -and @($r.previews).Count -gt 0) {
            $imgBlock = '<div class="thumbs">'
            foreach ($relImg in $r.previews) {
                $imgBlock += '<img src="' + $relImg + '" loading="lazy" onclick="openModal(this.src)" alt="' + $r.short_id + '" />'
            }
            $imgBlock += '</div>'
        }

        $cbbBadge = ''
        if ($r.cbb_verified) { $cbbBadge = '<span class="pill pill-cbb">CBB verified</span>' }
        $boardBadge = ''
        if ($r.PSObject.Properties['reimport_board'] -and $r.reimport_board) {
            $sp = if ($r.reimport_board.PSObject.Properties['schPages']) { [int]$r.reimport_board.schPages } else { 0 }
            $spTag = if ($sp -gt 1) { "($sp" + 'p)' } else { '' }
            $bs = if ($r.reimport_board.hasSchematic) { 'SCH&#10003;' + $spTag } else { 'SCH&#10007;' }
            $bp = if ($r.reimport_board.hasPcb) { 'PCB&#10003;' } else { 'PCB&#10007;' }
            $boardBadge = '<span class="pill">' + $bs + ' ' + $bp + '</span>'
        }
        $repairBadge = ''
        if ($r.PSObject.Properties['repairs'] -and $r.repairs) {
            if ($r.repairs.PSObject.Properties['via_rule_synced'] -and $r.repairs.via_rule_synced) {
                $repairBadge += '<span class="pill pill-cbb">Via rule synced</span>'
            }
            if ($r.repairs.PSObject.Properties['footprints_linked'] -and $r.repairs.footprints_linked -gt 0) {
                $repairBadge += ('<span class="pill pill-cbb">FP linked {0}/{1}</span>' -f $r.repairs.footprints_linked, $r.repairs.footprints_total)
            }
        }
        $drcBadge = ''
        $drcDetailHtml = ''
        if ($r.PSObject.Properties['drc'] -and $r.drc) {
            $detailItems = New-Object System.Collections.ArrayList
            if ($r.drc.PSObject.Properties['sch'] -and $r.drc.sch -and $r.drc.sch.ok) {
                $sv = $r.drc.sch.value
                $se = $sv.fatal + $sv.errors
                $cls = if ($se -eq 0) { 'pill pill-cbb' } else { 'pill pill-warn' }
                $drcBadge += ('<span class="{0}">SCH DRC: {1}E/{2}W</span>' -f $cls, $se, $sv.warnings)
                if ($sv.PSObject.Properties['topRules'] -and $sv.topRules) {
                    foreach ($tr in @($sv.topRules)) {
                        [void]$detailItems.Add('<li><span class="dt-tag">SCH</span> ' + [System.Net.WebUtility]::HtmlEncode([string]$tr.rule) + ' <b>&times;' + $tr.count + '</b></li>')
                    }
                }
            }
            if ($r.drc.PSObject.Properties['pcb'] -and $r.drc.pcb -and $r.drc.pcb.ok) {
                $pv = $r.drc.pcb.value
                $cls = if ($pv.totalCount -eq 0) { 'pill pill-cbb' } else { 'pill pill-warn' }
                $drcBadge += ('<span class="{0}">PCB DRC: {1}</span>' -f $cls, $pv.totalCount)
                $topB = if ($pv.PSObject.Properties['topBreakdown'] -and $pv.topBreakdown) { @($pv.topBreakdown) } else { @() }
                if ($topB.Count -gt 0) {
                    foreach ($tb in $topB) {
                        [void]$detailItems.Add('<li><span class="dt-tag">PCB</span> ' + [System.Net.WebUtility]::HtmlEncode([string]$tb.category) + ' <b>&times;' + $tb.count + '</b></li>')
                    }
                } elseif ($pv.PSObject.Properties['topGroups'] -and $pv.topGroups) {
                    foreach ($tg in @($pv.topGroups | Where-Object { $_.count -gt 0 })) {
                        [void]$detailItems.Add('<li><span class="dt-tag">PCB</span> ' + [System.Net.WebUtility]::HtmlEncode([string]$tg.name) + ' <b>&times;' + $tg.count + '</b></li>')
                    }
                }
            }
            if ($detailItems.Count -gt 0) {
                $drcDetailHtml = '<details class="drc-box"><summary>DRC Breakdown (' + $detailItems.Count + ')</summary><ul>' + ($detailItems -join '') + '</ul></details>'
            }
        }
        $noteEsc = [System.Net.WebUtility]::HtmlEncode([string]$r.note)
        $idEsc = [System.Net.WebUtility]::HtmlEncode([string]$r.short_id)
        $catEsc = [System.Net.WebUtility]::HtmlEncode([string]$r.category)
        $fmtEsc = [System.Net.WebUtility]::HtmlEncode([string]$r.eda_format)

        [void]$cardsHtml.AppendLine('<div class="card" data-status="' + $r.status + '" data-q="' + ($r.short_id + ' ' + $r.category + ' ' + $r.eda_format).ToLowerInvariant() + '">')
        [void]$cardsHtml.AppendLine('  <div class="card-head"><div><span class="cat">' + $catEsc + '</span><h3>' + $idEsc + '</h3></div><span class="badge ' + $badgeClass + '">' + $r.status + '</span></div>')
        [void]$cardsHtml.AppendLine('  <div class="meta"><span class="pill">' + $fmtEsc + '</span>' + $boardBadge + $cbbBadge + $repairBadge + $drcBadge + '</div>')
        if ($noteEsc) {
            [void]$cardsHtml.AppendLine('  <p class="note">' + $noteEsc + '</p>')
        }
        if ($drcDetailHtml) {
            [void]$cardsHtml.AppendLine('  ' + $drcDetailHtml)
        }
        if ($imgBlock) {
            [void]$cardsHtml.AppendLine('  ' + $imgBlock)
        }
        [void]$cardsHtml.AppendLine('</div>')
    }

    $html = @"
<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width,initial-scale=1" />
<title>EDA to EasyEDA Pro Conversion Dashboard</title>
<style>
  :root { --bg:#0f172a; --card:#1e293b; --muted:#94a3b8; --text:#f1f5f9; --border:#334155; --ok:#22c55e; --warn:#f59e0b; --block:#a855f7; --fail:#ef4444; }
  * { box-sizing:border-box; }
  body { margin:0; font-family:system-ui,-apple-system,Segoe UI,Roboto,sans-serif; background:var(--bg); color:var(--text); padding:24px; }
  header { max-width:1400px; margin:0 auto 20px; display:flex; flex-wrap:wrap; justify-content:space-between; align-items:flex-end; gap:12px; }
  h1 { margin:0; font-size:22px; }
  .sub { color:var(--muted); font-size:13px; margin-top:4px; }
  .kpis { max-width:1400px; margin:0 auto 20px; display:grid; grid-template-columns:repeat(auto-fit,minmax(160px,1fr)); gap:12px; }
  .kpi { background:var(--card); border:1px solid var(--border); border-radius:10px; padding:14px 16px; }
  .kpi .num { font-size:26px; font-weight:700; }
  .kpi .lbl { font-size:12px; color:var(--muted); margin-top:4px; }
  .toolbar { max-width:1400px; margin:0 auto 18px; display:flex; flex-wrap:wrap; gap:10px; align-items:center; }
  .toolbar input { background:var(--card); border:1px solid var(--border); color:var(--text); border-radius:8px; padding:8px 12px; min-width:260px; }
  .toolbar button { background:var(--card); border:1px solid var(--border); color:var(--text); border-radius:8px; padding:8px 12px; cursor:pointer; font-size:13px; }
  .toolbar button.active { background:#2563eb; border-color:#2563eb; }
  .toolbar a { margin-left:auto; color:#60a5fa; font-size:13px; text-decoration:none; }
  .grid { max-width:1400px; margin:0 auto; display:grid; grid-template-columns:repeat(auto-fill,minmax(340px,1fr)); gap:14px; }
  .card { background:var(--card); border:1px solid var(--border); border-radius:12px; padding:14px; display:flex; flex-direction:column; gap:10px; }
  .card-head { display:flex; justify-content:space-between; align-items:flex-start; gap:8px; }
  .card h3 { margin:2px 0 0; font-size:15px; word-break:break-all; }
  .cat { font-size:11px; color:#60a5fa; text-transform:uppercase; letter-spacing:.05em; }
  .badge { font-size:11px; font-weight:600; padding:3px 8px; border-radius:999px; white-space:nowrap; }
  .st-ok { background:rgba(34,197,94,.18); color:#86efac; }
  .st-warn { background:rgba(245,158,11,.18); color:#fcd34d; }
  .st-block { background:rgba(168,85,247,.18); color:#d8b4fe; }
  .st-fail { background:rgba(239,68,68,.18); color:#fca5a5; }
  .meta { display:flex; flex-wrap:wrap; gap:6px; }
  .pill { font-size:11px; background:#0f172a; border:1px solid var(--border); padding:2px 8px; border-radius:6px; color:#cbd5e1; }
  .pill-cbb { border-color:#22c55e; color:#86efac; }
  .pill-warn { border-color:#f59e0b; color:#fcd34d; }
  .note { margin:0; font-size:12px; color:var(--muted); line-height:1.45; }
  .drc-box { background:#0f172a; border:1px solid var(--border); border-radius:8px; padding:6px 10px; font-size:12px; }
  .drc-box summary { cursor:pointer; color:#93c5fd; font-weight:600; user-select:none; }
  .drc-box ul { margin:6px 0 2px; padding-left:16px; color:#cbd5e1; line-height:1.5; }
  .dt-tag { display:inline-block; font-size:10px; padding:1px 5px; border-radius:4px; background:#1e293b; color:#94a3b8; margin-right:4px; }
  .thumbs { display:grid; grid-template-columns:1fr 1fr; gap:8px; }
  .thumbs img { width:100%; height:130px; object-fit:contain; background:#0b1120; border:1px solid var(--border); border-radius:8px; cursor:zoom-in; }
  #modal { display:none; position:fixed; inset:0; background:rgba(0,0,0,.85); align-items:center; justify-content:center; z-index:999; padding:24px; }
  #modal img { max-width:95vw; max-height:92vh; border-radius:8px; background:#fff; }
</style>
</head>
<body>
<header>
  <div>
    <h1>EDA &rarr; EasyEDA Pro / CBB Conversion Dashboard</h1>
    <div class="sub">Generated: $($Report.generated_at) &middot; Client: $($Report.client_distribution) $($Report.client_version) &middot; Elapsed: $($Report.elapsed_sec)s</div>
  </div>
</header>
<section class="kpis">
  <div class="kpi"><div class="num">$($s.total)</div><div class="lbl">Total Projects</div></div>
  <div class="kpi"><div class="num" style="color:var(--ok)">$($s.success_full)</div><div class="lbl">Full Success (SCH+PCB)</div></div>
  <div class="kpi"><div class="num" style="color:var(--warn)">$($s.partial)</div><div class="lbl">Partial (SCH/PCB only)</div></div>
  <div class="kpi"><div class="num" style="color:var(--block)">$($s.blocked_cadence)</div><div class="lbl">Cadence Binary (Pre-export)</div></div>
  <div class="kpi"><div class="num" style="color:var(--fail)">$($s.failed)</div><div class="lbl">Failed</div></div>
  <div class="kpi"><div class="num" style="color:#38bdf8">$($s.cbb_verified)</div><div class="lbl">CBB Verified</div></div>
</section>
<div class="toolbar">
  <input id="q" type="search" placeholder="Search project / category / format..." oninput="applyFilter()" />
  <button class="active" onclick="setFilter('ALL',this)">All</button>
  <button onclick="setFilter('SUCCESS',this)">Success</button>
  <button onclick="setFilter('PARTIAL',this)">Partial</button>
  <button onclick="setFilter('BLOCKED',this)">Blocked</button>
  <button onclick="setFilter('FAILED',this)">Failed</button>
  <a href="https://easyeda.github.io/easyeda-viewer/" target="_blank" rel="noopener">Open EasyEDA Online Local Viewer &nearr;</a>
</div>
<main class="grid" id="grid">
$($cardsHtml.ToString())
</main>
<div id="modal" onclick="this.style.display='none'"><img id="mimg" src="" /></div>
<script>
let cur = 'ALL';
function setFilter(f, btn) {
  cur = f;
  document.querySelectorAll('.toolbar button').forEach(b => b.classList.remove('active'));
  btn.classList.add('active');
  applyFilter();
}
function applyFilter() {
  const q = document.getElementById('q').value.trim().toLowerCase();
  document.querySelectorAll('.card').forEach(c => {
    const st = c.dataset.status || '';
    const okF = cur === 'ALL' || st.startsWith(cur);
    const okQ = !q || (c.dataset.q || '').includes(q);
    c.style.display = (okF && okQ) ? '' : 'none';
  });
}
function openModal(src) {
  document.getElementById('mimg').src = src;
  document.getElementById('modal').style.display = 'flex';
}
</script>
</body>
</html>
"@
    $dashPath = Join-Path $OutRoot 'dashboard.html'
    Write-Utf8NoBom -Path $dashPath -Text $html
}

function New-DeliverablePack {
    param(
        [string]$OutRoot,
        [bool]$PreferCbb = $true
    )
    $zipPath = Join-Path $OutRoot 'deliverable.zip'
    $tmp = $zipPath + '.tmp'
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }
    $outAbs = [System.IO.Path]::GetFullPath($OutRoot).TrimEnd('\')
    $filesToAdd = New-Object System.Collections.ArrayList

    foreach ($topName in @('dashboard.html', 'REPORT.md', 'conversion_report.json')) {
        $p = Join-Path $outAbs $topName
        if (Test-Path -LiteralPath $p -PathType Leaf) { [void]$filesToAdd.Add($p) }
    }
    $subDirs = @()
    $cbbDir = Join-Path (Join-Path $outAbs 'output') 'cbb'
    $epro2Dir = Join-Path (Join-Path $outAbs 'output') 'epro2'
    $prevDir = Join-Path (Join-Path $outAbs 'output') 'preview'
    if ($PreferCbb -and (Test-Path -LiteralPath $cbbDir) -and @(Get-ChildItem -LiteralPath $cbbDir -Recurse -File -ErrorAction SilentlyContinue).Count -gt 0) {
        $subDirs += $cbbDir
    } elseif (Test-Path -LiteralPath $epro2Dir) {
        $subDirs += $epro2Dir
    }
    if (Test-Path -LiteralPath $prevDir) { $subDirs += $prevDir }

    foreach ($sd in $subDirs) {
        foreach ($fi in @(Get-ChildItem -LiteralPath $sd -Recurse -File -ErrorAction SilentlyContinue)) {
            [void]$filesToAdd.Add($fi.FullName)
        }
    }

    $fs = [System.IO.File]::Create($tmp)
    $za = New-Object System.IO.Compression.ZipArchive($fs, [System.IO.Compression.ZipArchiveMode]::Create, $false)
    try {
        foreach ($fp in $filesToAdd) {
            $rel = To-ForwardSlash ($fp.Substring($outAbs.Length).TrimStart('\'))
            $ze = $za.CreateEntry($rel, [System.IO.Compression.CompressionLevel]::Optimal)
            $bytes = [System.IO.File]::ReadAllBytes($fp)
            $zs = $ze.Open()
            try {
                if ($bytes.Length -gt 0) { $zs.Write($bytes, 0, $bytes.Length) }
            } finally {
                $zs.Dispose()
            }
        }
    } finally {
        $za.Dispose()
        $fs.Dispose()
    }
    if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath -Force }
    Move-Item -LiteralPath $tmp -Destination $zipPath -Force
    return $zipPath
}

# ==================== MAIN ====================
$sw = [System.Diagnostics.Stopwatch]::StartNew()

# Mode 1: -Doctor (read-only 1-second environment diagnostics)
if ($Doctor) {
    $sevenZip = Find-SevenZip
    $nodeCmd = Get-Command node -ErrorAction SilentlyContinue
    $viewerOk = $false
    if ($ViewerDir -and $nodeCmd -and (Test-Path -LiteralPath (Join-Path $ViewerDir 'scripts\export.mjs'))) {
        $viewerOk = $true
    }
    $clientInfo = [PSCustomObject]@{ found = $false; distribution = $null; version = $null; executable = $null; connected = $false; mode = $null; error = $null }
    try {
        $c = Find-EasyEdaCli -RequestedEdition $Edition -OverrideExe $Executable
        $clientInfo.found = $true
        $clientInfo.distribution = $c.Distribution
        $clientInfo.version = $c.Version
        $clientInfo.executable = (To-ForwardSlash $c.Executable)
        $dr = Invoke-ProcessUtf8 -FileName $c.Executable -ArgList @('doctor') -WaitMs 15000
        if ($dr.Json -and $dr.Json.ok -and $dr.Json.value) {
            $clientInfo.connected = [bool]$dr.Json.value.connected
        }
        $mr = Invoke-ProcessUtf8 -FileName $c.Executable -ArgList @('mode', 'query') -WaitMs 15000
        if ($mr.Json -and $mr.Json.ok -and $mr.Json.value) {
            $clientInfo.mode = [string]$mr.Json.value.mode
        }
    } catch {
        $clientInfo.error = $_.Exception.Message
    }
    $diag = [PSCustomObject]@{
        ok     = ($clientInfo.found -and $clientInfo.connected)
        os     = 'windows'
        shell  = ('PowerShell ' + $PSVersionTable.PSVersion.ToString())
        client = $clientInfo
        tools  = [PSCustomObject]@{
            sevenZip     = if ($sevenZip) { (To-ForwardSlash $sevenZip) } else { $null }
            node         = if ($nodeCmd) { (To-ForwardSlash $nodeCmd.Source) } else { $null }
            viewerExport = $viewerOk
        }
    }
    Write-Host ($diag | ConvertTo-Json -Depth 6)
    if ($clientInfo.found) { exit 0 } else { exit 1 }
}

if (-not $InputPath -or -not $OutputDir) {
    throw "Both -InputPath and -OutputDir are required (unless -Doctor is specified)."
}

$OutFull = [System.IO.Path]::GetFullPath($OutputDir)

# Mode 2: -CbbOnly (ultra-fast direct .epro2 -> CBB .epro2 batch patcher, zero client launch needed)
if ($CbbOnly) {
    $inFull = [System.IO.Path]::GetFullPath($InputPath)
    $epro2Files = @()
    if (Test-Path -LiteralPath $inFull -PathType Leaf) {
        $epro2Files = @(Get-Item -LiteralPath $inFull)
    } elseif (Test-Path -LiteralPath $inFull -PathType Container) {
        $epro2Files = @(Get-ChildItem -LiteralPath $inFull -Recurse -File -Filter '*.epro2' | Sort-Object FullName)
    } else {
        throw "InputPath not found: $InputPath"
    }
    if ($epro2Files.Count -eq 0) {
        throw "No .epro2 files found under: $InputPath"
    }
    $cbbOutRoot = Join-Path (Join-Path $OutFull 'output') 'cbb'
    [void](New-Item -ItemType Directory -Force -Path $cbbOutRoot)
    $cbbResults = New-Object System.Collections.ArrayList
    foreach ($ef in $epro2Files) {
        $baseName = [System.IO.Path]::GetFileNameWithoutExtension($ef.Name)
        $cleanBase = [System.Text.RegularExpressions.Regex]::Replace($baseName, '_CBB$', '', 'IgnoreCase')
        if ($Only -and $baseName -ne $Only -and $cleanBase -ne $Only) { continue }
        $catName = 'default'
        if (Test-Path -LiteralPath $inFull -PathType Container) {
            $relParent = $ef.DirectoryName.Substring($inFull.Length).TrimStart('\')
            if ($relParent) { $catName = ($relParent -split '\\')[0] }
        }
        $dstPath = Join-Path (Join-Path $cbbOutRoot $catName) ($cleanBase + '_CBB.epro2')
        $rec = [PSCustomObject]@{
            id             = $cleanBase
            short_id       = $cleanBase
            category       = $catName
            eda_format     = 'EasyEDA Pro (.epro2)'
            status         = 'FAILED'
            cbb_verified   = $false
            reimport_board = $null
            repairs        = $null
            drc            = $null
            note           = ''
            previews       = @()
            outputs        = @{}
        }
        try {
            $pm = Process-Epro2Archive -SourceEpro2 $ef.FullName -NormalOutPath $null -CbbOutPath $dstPath -SyncViaRules (-not $NoSyncViaRules) -LinkFootprints (-not $NoLinkFootprints)
            $rec.status = 'SUCCESS'
            $rec.cbb_verified = [bool]$pm.PatchedCbb
            $rec.repairs = [PSCustomObject]@{
                board_bound       = $pm.BoundCount
                via_rule_synced   = $pm.ViaRuleSynced
                via_rule_summary  = $pm.ViaRuleSummary
                footprints_linked = $pm.FootprintsLinked
                footprints_total  = $pm.FootprintsTotal
                devices_cloned    = $pm.DevicesCloned
            }
            $nParts = @(('cbb_project=true; boardBound={0}' -f $pm.BoundCount))
            if ($pm.ViaRuleSynced) { $nParts += ('viaRule: ' + $pm.ViaRuleSummary) }
            if ($pm.FootprintsLinked -gt 0) {
                $fpNote = ('fpLinked: {0}/{1}' -f $pm.FootprintsLinked, $pm.FootprintsTotal)
                if ($pm.DevicesCloned -gt 0) { $fpNote += (' ({0} cloned)' -f $pm.DevicesCloned) }
                $nParts += $fpNote
            }
            $rec.note = ($nParts -join '; ')
            $rec.outputs = @{ cbb_epro2 = (To-ForwardSlash $dstPath) }
            Write-Host ("[CBB] {0}/{1} -> {2} ({3})" -f $catName, $cleanBase, $dstPath, $rec.note)
        } catch {
            $rec.note = $_.Exception.Message
            Write-Host ("[CBB] FAILED {0}: {1}" -f $ef.Name, $rec.note)
        }
        [void]$cbbResults.Add($rec)
    }
    $sw.Stop()
    $cbbViaCnt = @($cbbResults | Where-Object { $_.repairs -and $_.repairs.via_rule_synced -eq $true }).Count
    $cbbFpSum = 0
    foreach ($cr in $cbbResults) { if ($cr.repairs -and $cr.repairs.footprints_linked) { $cbbFpSum += [int]$cr.repairs.footprints_linked } }
    $sumCbb = [PSCustomObject]@{
        total             = $cbbResults.Count
        success_full      = @($cbbResults | Where-Object { $_.status -eq 'SUCCESS' }).Count
        partial           = 0
        blocked_cadence   = 0
        failed            = @($cbbResults | Where-Object { $_.status -eq 'FAILED' }).Count
        cbb_verified      = @($cbbResults | Where-Object { $_.cbb_verified -eq $true }).Count
        via_rules_synced  = $cbbViaCnt
        footprints_linked = $cbbFpSum
    }
    $repCbb = [PSCustomObject]@{
        generated_at        = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        client_distribution = 'cbb-only-patcher'
        client_version      = 'offline'
        client_executable   = 'none'
        shell_version       = $PSVersionTable.PSVersion.ToString()
        elapsed_sec         = [Math]::Round($sw.Elapsed.TotalSeconds, 2)
        summary             = $sumCbb
        results             = $cbbResults
    }
    Write-ReportFiles -Report $repCbb -OutRoot $OutFull
    if ($Pack) {
        $packPath = New-DeliverablePack -OutRoot $OutFull -PreferCbb $true
        Write-Host ("Deliverable: {0}" -f $packPath)
    }
    Write-Host "`n=== SUMMARY (-CbbOnly) ==="
    Write-Host ($sumCbb | ConvertTo-Json)
    exit 0
}

$client = Find-EasyEdaCli -RequestedEdition $Edition -OverrideExe $Executable
Write-Host ("[INFO] Detected {0} {1} at {2} (PS {3})" -f $client.Distribution, $client.Version, $client.Executable, $PSVersionTable.PSVersion.ToString())

$docRes = Invoke-ProcessUtf8 -FileName $client.Executable -ArgList @('doctor') -WaitMs 20000
if (-not $docRes.Json -or (-not $docRes.Json.ok) -or (-not $docRes.Json.value.connected)) {
    Write-Host ("[ERROR] {0} desktop client is not running or CLI bridge is disconnected." -f $client.Distribution) -ForegroundColor Red
    Write-Host "        Please open EasyEDA Pro / JLCEDA Pro desktop client (Half-Offline or Offline mode), wait 3 seconds, and re-run."
    Write-Host "        (请先打开嘉立创EDA专业版 / EasyEDA Pro 客户端，确保处于半离线或全离线模式后重试。)"
    exit 3
}

$SourcesRoot = Join-Path $OutFull 'sources'
$OutputSub = Join-Path $OutFull 'output'
foreach ($sub in @('eprj3', 'epro2', 'cbb', 'preview')) {
    [void](New-Item -ItemType Directory -Force -Path (Join-Path $OutputSub $sub))
}

# Load previous report if -Resume is enabled
$prevByKey = @{}
$prevJsonPath = Join-Path $OutFull 'conversion_report.json'
if ($Resume -and (Test-Path -LiteralPath $prevJsonPath)) {
    try {
        $prevRep = (Read-Utf8Text -Path $prevJsonPath) | ConvertFrom-Json
        if ($prevRep -and $prevRep.results) {
            foreach ($pr in @($prevRep.results)) {
                $k = ([string]$pr.category + '/' + [string]$pr.short_id)
                $prevByKey[$k] = $pr
            }
            Write-Host ("[INFO] -Resume loaded {0} existing record(s) from conversion_report.json" -f $prevByKey.Count)
        }
    } catch {
        Write-Warning "Could not read existing conversion_report.json for -Resume: $($_.Exception.Message)"
    }
}

$sevenZip = Find-SevenZip
$discovered = @(Discover-SourceProjects -InputItem ([System.IO.Path]::GetFullPath($InputPath)) -SourcesRoot $SourcesRoot -SevenZipExe $sevenZip)
if ($Only) {
    $discovered = @($discovered | Where-Object { $_.Id -eq $Only -or $_.ShortId -eq $Only })
}
if ($discovered.Count -eq 0) {
    throw "No EDA projects discovered under: $InputPath"
}
Write-Host ("[INFO] Discovered {0} project(s)" -f $discovered.Count)

# Open one headless CLI session
function Open-HeadlessSession {
    param([string]$CliExe)
    $r = Invoke-ProcessUtf8 -FileName $CliExe -ArgList @('open', '--headless', 'true') -WaitMs 60000
    if ($r.ExitCode -ne 0 -or (-not $r.Json) -or (-not $r.Json.ok)) {
        throw "Failed to open headless session: $($r.StdOut) $($r.StdErr)"
    }
    return [string]$r.Json.value.sessionId
}

function Close-HeadlessSession {
    param([string]$CliExe, [string]$SessionId)
    if ($SessionId) {
        $r = Invoke-ProcessUtf8 -FileName $CliExe -ArgList @('session', 'close', '--session', $SessionId, '--destroy') -WaitMs 20000
        Write-Host ("[INFO] Closed headless session {0}: {1}" -f $SessionId, $r.StdOut)
    }
}

$sid = Open-HeadlessSession -CliExe $client.Executable
Write-Host "[INFO] Opened headless session: $sid"

$stageRoot = $null
$results = New-Object System.Collections.ArrayList

try {
    # Query client's own projectsPaths at runtime (never hardcode username/edition dir)
    $envArgsJson = (@{ action = 'env' } | ConvertTo-Json -Compress)
    $envRes = Invoke-ProcessUtf8 -FileName $client.Executable -ArgList @('invoke', '--session', $sid, '--timeout', '30000', '--args', $envArgsJson, '--code-file', $ConvertJsPath) -WaitMs 45000
    if ($envRes.Json -and $envRes.Json.ok -and $envRes.Json.value.PSObject.Properties['needsOfflineMode'] -and
        $envRes.Json.value.needsOfflineMode) {
        throw 'NEEDS_OFFLINE_MODE: Full online mode detected. Save your work, switch the desktop client to Offline mode, then retry.'
    }
    $clientProjectsRoot = ''
    if ($envRes.Json -and $envRes.Json.ok -and $envRes.Json.value.projectsPaths.ok -and @($envRes.Json.value.projectsPaths.value).Count -gt 0) {
        $clientProjectsRoot = [string]$envRes.Json.value.projectsPaths.value[0]
    } else {
        $folderBrand = if ($client.Distribution -eq 'easyeda-pro') { 'EasyEDA-Pro' } else { 'LCEDA-Pro' }
        $clientProjectsRoot = Join-Path (Join-Path ([Environment]::GetFolderPath('MyDocuments')) $folderBrand) 'projects'
    }
    $proFileType = if ($client.Distribution -eq 'easyeda-pro') { 'EasyEDA Pro' } else { 'JLCEDA Pro' }

    $stageRoot = Join-Path $clientProjectsRoot '_e2e'
    Remove-DirSafe -Path $stageRoot
    [void](New-Item -ItemType Directory -Force -Path $stageRoot)

    $viewerExportJs = ''
    $nodeCmd = Get-Command node -ErrorAction SilentlyContinue
    if ($ViewerDir -and $nodeCmd) {
        $cand = Join-Path $ViewerDir 'scripts\export.mjs'
        if (Test-Path -LiteralPath $cand) { $viewerExportJs = $cand }
    }

    $idx = 0
    foreach ($proj in $discovered) {
        $idx++
        $resumeKey = ($proj.Category + '/' + $proj.ShortId)
        $outEpro2Check = Join-Path (Join-Path (Join-Path $OutputSub 'epro2') $proj.Category) ($proj.ShortId + '.epro2')
        $outCbbCheck = Join-Path (Join-Path (Join-Path $OutputSub 'cbb') $proj.Category) ($proj.ShortId + '_CBB.epro2')

        if ($Resume -and $prevByKey.ContainsKey($resumeKey)) {
            $prevRec = $prevByKey[$resumeKey]
            $filesOk = (Test-Path -LiteralPath $outEpro2Check) -and ((-not $Cbb) -or (Test-Path -LiteralPath $outCbbCheck))
            $drcOk = (-not $RunDrc) -or ($prevRec.PSObject.Properties['drc'] -and $prevRec.drc)
            if ($prevRec.status -eq 'SUCCESS' -and $filesOk -and $drcOk) {
                Write-Host ("`n[{0}/{1}] {2} -> RESUME SKIP (already SUCCESS)" -f $idx, $discovered.Count, $resumeKey)
                [void]$results.Add($prevRec)
                continue
            }
        }

        Write-Host ("`n[{0}/{1}] {2}/{3} ({4})" -f $idx, $discovered.Count, $proj.Category, $proj.ShortId, $proj.EdaFormat)

        $rec = [PSCustomObject]@{
            id             = $proj.Id
            short_id       = $proj.ShortId
            category       = $proj.Category
            eda_format     = $proj.EdaFormat
            status         = 'FAILED'
            cbb_verified   = $false
            reimport_board = $null
            repairs        = $null
            drc            = $null
            note           = ''
            previews       = @()
            outputs        = @{}
        }

        if ($proj.ImportMode -eq 'blocked') {
            $rec.status = 'BLOCKED_CADENCE_BINARY'
            $rec.note = 'Cadence binary .DSN/.brd cannot be parsed directly; export to ASCII (.edf/.ebrd) via Cadence plugin first.'
            Write-Host ('  -> ' + $rec.status)
            [void]$results.Add($rec)
            continue
        }
        if ($proj.EdaFormat -eq 'Unknown') {
            $rec.status = 'FAILED'
            $rec.note = 'No recognized EDA schematic or PCB files found.'
            [void]$results.Add($rec)
            continue
        }

        $pStage = Join-Path $stageRoot ('p' + $idx)
        $pEprj3Parent = Join-Path $pStage 'e'
        $pReimpParent = Join-Path $pStage 'r'
        Remove-DirSafe -Path $pStage
        [void](New-Item -ItemType Directory -Force -Path $pEprj3Parent)
        [void](New-Item -ItemType Directory -Force -Path $pReimpParent)

        $outEprj3Dir = Join-Path (Join-Path (Join-Path $OutputSub 'eprj3') $proj.Category) $proj.ShortId
        $outEpro2 = Join-Path (Join-Path (Join-Path $OutputSub 'epro2') $proj.Category) ($proj.ShortId + '.epro2')
        $outCbb = Join-Path (Join-Path (Join-Path $OutputSub 'cbb') $proj.Category) ($proj.ShortId + '_CBB.epro2')
        $outPrevDir = Join-Path (Join-Path $OutputSub 'preview') $proj.Category
        foreach ($d in @((Split-Path -Parent $outEpro2), (Split-Path -Parent $outCbb), $outPrevDir)) {
            if (-not (Test-Path -LiteralPath $d)) { [void](New-Item -ItemType Directory -Force -Path $d) }
        }

        try {
            $invArgs = @{
                action            = 'import_and_export'
                projectId         = $proj.ShortId
                importMode        = $proj.ImportMode
                fileType          = $proj.ApiFileType
                eprj3ParentFolder = (To-ForwardSlash $pEprj3Parent)
                outputEpro2       = (To-ForwardSlash $outEpro2)
            }

            if ($proj.ImportMode -eq 'single') {
                if (@($proj.BundleFiles).Count -eq 1) {
                    $srcOne = $proj.BundleFiles[0]
                    $extOne = [System.IO.Path]::GetExtension($srcOne)
                    $stName = $proj.ShortId + $extOne
                    $stPath = Join-Path $pStage $stName
                    [System.IO.File]::Copy($srcOne, $stPath, $true)
                    $invArgs['primaryPath'] = (To-ForwardSlash $stPath)
                    $invArgs['primaryName'] = $stName
                } else {
                    $zipName = $proj.ShortId + '.zip'
                    $zipStage = Join-Path $pStage $zipName
                    $fsZ = [System.IO.File]::Create($zipStage)
                    $zaZ = New-Object System.IO.Compression.ZipArchive($fsZ, [System.IO.Compression.ZipArchiveMode]::Create, $false)
                    try {
                        foreach ($bf in $proj.BundleFiles) {
                            $leaf = Split-Path -Leaf $bf
                            $ze = $zaZ.CreateEntry($leaf, [System.IO.Compression.CompressionLevel]::Optimal)
                            $bytes = [System.IO.File]::ReadAllBytes($bf)
                            $zs = $ze.Open()
                            try { $zs.Write($bytes, 0, $bytes.Length) } finally { $zs.Dispose() }
                        }
                    } finally {
                        $zaZ.Dispose(); $fsZ.Dispose()
                    }
                    $invArgs['primaryPath'] = (To-ForwardSlash $zipStage)
                    $invArgs['primaryName'] = $zipName
                }
            } else {
                $stagedSch = New-Object System.Collections.ArrayList
                $schCount = @($proj.SchFiles).Count
                for ($si = 0; $si -lt $schCount; $si++) {
                    $srcSch = $proj.SchFiles[$si]
                    $schExt = if ($proj.ApiFileType -eq 'Altium Designer') { '.SchDoc' } else { [System.IO.Path]::GetExtension($srcSch) }
                    if ($schCount -eq 1) {
                        $schName = $proj.ShortId + $schExt
                    } else {
                        $leafBase = Get-SafeSlug -Name ([System.IO.Path]::GetFileNameWithoutExtension($srcSch))
                        if ($leafBase.Length -gt 20) { $leafBase = $leafBase.Substring(0, 20) }
                        $schName = ('s{0}_{1}{2}' -f ($si + 1), $leafBase, $schExt)
                    }
                    $schStage = Join-Path $pStage $schName
                    [System.IO.File]::Copy($srcSch, $schStage, $true)
                    [void]$stagedSch.Add(@{ path = (To-ForwardSlash $schStage); name = $schName })
                }
                if ($stagedSch.Count -gt 0) {
                    $invArgs['schFiles'] = $stagedSch.ToArray()
                    $invArgs['schPath'] = $stagedSch[0]['path']
                    $invArgs['schName'] = $stagedSch[0]['name']
                }

                $stagedPcb = New-Object System.Collections.ArrayList
                $pcbCount = @($proj.PcbFiles).Count
                for ($pi = 0; $pi -lt $pcbCount; $pi++) {
                    $srcPcb = $proj.PcbFiles[$pi]
                    $pcbExt = if ($proj.ApiFileType -eq 'Altium Designer') { '.PcbDoc' } else { [System.IO.Path]::GetExtension($srcPcb) }
                    $pcbName = if ($pcbCount -eq 1) { $proj.ShortId + $pcbExt } else { ('p{0}_{1}{2}' -f ($pi + 1), $proj.ShortId, $pcbExt) }
                    $pcbStage = Join-Path $pStage $pcbName
                    [System.IO.File]::Copy($srcPcb, $pcbStage, $true)
                    [void]$stagedPcb.Add(@{ path = (To-ForwardSlash $pcbStage); name = $pcbName })
                }
                if ($stagedPcb.Count -gt 0) {
                    $invArgs['pcbFiles'] = $stagedPcb.ToArray()
                    $invArgs['pcbPath'] = $stagedPcb[0]['path']
                    $invArgs['pcbName'] = $stagedPcb[0]['name']
                }
            }

            $invArgsJson = $invArgs | ConvertTo-Json -Compress -Depth 6
            $lastErr = $null
            foreach ($attempt in @(1, 2)) {
                if ($attempt -eq 2) {
                    Write-Host ("  -> Retrying with fresh session after: {0}" -f $lastErr)
                    Close-HeadlessSession -CliExe $client.Executable -SessionId $sid
                    $sid = Open-HeadlessSession -CliExe $client.Executable
                    Remove-DirSafe -Path $pEprj3Parent
                    [void](New-Item -ItemType Directory -Force -Path $pEprj3Parent)
                }
                $rImp = Invoke-ProcessUtf8 -FileName $client.Executable -ArgList @(
                    'invoke', '--session', $sid, '--timeout', [string]$TimeoutMs,
                    '--args', $invArgsJson, '--code-file', $ConvertJsPath
                ) -WaitMs ($TimeoutMs + 30000)

                if ($rImp.ExitCode -eq 0 -and $rImp.Json -and $rImp.Json.ok) {
                    $lastErr = $null
                    break
                }
                if ($rImp.Json -and $rImp.Json.error) {
                    $lastErr = [string]$rImp.Json.error.message
                } else {
                    $lastErr = ($rImp.StdOut + ' ' + $rImp.StdErr).Trim()
                }
            }
            if ($null -ne $lastErr) {
                throw "Import/export failed: $lastErr"
            }

            # Copy .eprj3 folder and repair PCB -> Board binding (+ AD default via rule if enabled)
            $createdDirs = @(Get-ChildItem -LiteralPath $pEprj3Parent -Directory -ErrorAction SilentlyContinue)
            if ($createdDirs.Count -eq 0) {
                throw "No .eprj3 directory generated in $pEprj3Parent"
            }
            Copy-DirSafe -SourceDir $createdDirs[0].FullName -DestDir $outEprj3Dir
            [void](Repair-Eprj3BoardBinding -Eprj3Dir $outEprj3Dir -SyncViaRules (-not $NoSyncViaRules))

            # Fix Board binding, AD default via rules, and SCH->PCB footprint links in normal .epro2 (+ optional CBB .epro2)
            $cbbTarget = if ($Cbb) { $outCbb } else { $null }
            $pm = Process-Epro2Archive -SourceEpro2 $outEpro2 -NormalOutPath $outEpro2 -CbbOutPath $cbbTarget -SyncViaRules (-not $NoSyncViaRules) -LinkFootprints (-not $NoLinkFootprints)
            $rec.repairs = [PSCustomObject]@{
                board_bound       = $pm.BoundCount
                via_rule_synced   = $pm.ViaRuleSynced
                via_rule_summary  = $pm.ViaRuleSummary
                footprints_linked = $pm.FootprintsLinked
                footprints_total  = $pm.FootprintsTotal
                devices_cloned    = $pm.DevicesCloned
            }

            # Verify exported archive in client
            $verifySource = if ($Cbb) { $outCbb } else { $outEpro2 }
            $verifyLeaf = Split-Path -Leaf $verifySource
            $verifyStage = Join-Path $pStage $verifyLeaf
            [System.IO.File]::Copy($verifySource, $verifyStage, $true)
            $needReimp = (-not $SkipReimportVerify) -or $RunDrc
            $verArgs = @{
                action      = 'verify_cbb'
                cbbPath     = (To-ForwardSlash $verifyStage)
                cbbName     = $verifyLeaf
                proFileType = $proFileType
                reimpFolder = if ($needReimp) { (To-ForwardSlash $pReimpParent) } else { $null }
                runDrc      = [bool]$RunDrc
            }
            $verTimeout = if ($RunDrc) { 240000 } else { 120000 }
            $rVer = Invoke-ProcessUtf8 -FileName $client.Executable -ArgList @(
                'invoke', '--session', $sid, '--timeout', [string]$verTimeout,
                '--args', ($verArgs | ConvertTo-Json -Compress), '--code-file', $ConvertJsPath
            ) -WaitMs ($verTimeout + 30000)
            if ($rVer.ExitCode -eq 0 -and $rVer.Json -and $rVer.Json.ok) {
                $val = $rVer.Json.value
                if ($val.extractProjectInfo -and $val.extractProjectInfo.cbbProject -eq $true) {
                    $rec.cbb_verified = $true
                }
                if ($val.PSObject.Properties['boards'] -and $val.boards -and @($val.boards).Count -gt 0) {
                    $rec.reimport_board = $val.boards[0]
                }
                if ($val.PSObject.Properties['drc'] -and $val.drc) {
                    $rec.drc = $val.drc
                }
                # Sync repaired re-imported .eprj3 (contains native synced footprints + via rules + board binding)
                if ($needReimp) {
                    $reimpDirs = @(Get-ChildItem -LiteralPath $pReimpParent -Directory -ErrorAction SilentlyContinue)
                    if ($reimpDirs.Count -gt 0) {
                        $hasEprj3 = @(Get-ChildItem -LiteralPath $reimpDirs[0].FullName -Filter '*.eprj3' -File -ErrorAction SilentlyContinue).Count -gt 0
                        if ($hasEprj3) {
                            Copy-DirSafe -SourceDir $reimpDirs[0].FullName -DestDir $outEprj3Dir
                            Reset-Eprj3CbbFlag -Eprj3Dir $outEprj3Dir
                        }
                    }
                }
            }

            # Optional headless PNG previews via local easyeda-viewer
            $previewRel = @()
            if ($viewerExportJs) {
                $vList = Invoke-ProcessUtf8 -FileName $nodeCmd.Source -ArgList @($viewerExportJs, $verifySource, '--list') -WaitMs 60000
                if ($vList.ExitCode -eq 0 -and $vList.StdOut) {
                    $schIdx = 0; $pcbIdx = 0
                    foreach ($line in ($vList.StdOut -split "`r?`n")) {
                        if ($line -match '^\s*(\d+)\s+(.+?)\s+\[(SCH_PAGE|PCB)\]\s+(\S+)') {
                            $dNum = $Matches[1]
                            $dType = $Matches[3]
                            $outName = ''
                            if ($dType -eq 'SCH_PAGE') {
                                $schIdx++
                                $outName = $proj.ShortId + $(if ($schIdx -gt 1) { "_SCH$schIdx.png" } else { '_SCH.png' })
                            } else {
                                $pcbIdx++
                                $outName = $proj.ShortId + $(if ($pcbIdx -gt 1) { "_PCB$pcbIdx.png" } else { '_PCB.png' })
                            }
                            $pngFull = Join-Path $outPrevDir $outName
                            $rPng = Invoke-ProcessUtf8 -FileName $nodeCmd.Source -ArgList @($viewerExportJs, $verifySource, '--doc', $dNum, '-o', $pngFull, '--width', '1600') -WaitMs 90000
                            if ($rPng.ExitCode -eq 0 -and (Test-Path -LiteralPath $pngFull)) {
                                $previewRel += ('output/preview/' + $proj.Category + '/' + $outName)
                            }
                        }
                    }
                }
            }
            $rec.previews = $previewRel

            $notes = @()
            if ($proj.ShortId -ne $proj.Id) { $notes += ("short id from " + $proj.Id) }
            if ($proj.Warnings -contains 'LEGACY_SCH_UPGRADED_TO_SCHDOC') { $notes += 'legacy .Sch staged as .SchDoc' }
            if ($rec.repairs -and $rec.repairs.via_rule_synced) { $notes += ('viaRule: ' + $rec.repairs.via_rule_summary) }
            if ($rec.repairs -and $rec.repairs.footprints_linked -gt 0) {
                $fpN = ('fpLinked: {0}/{1}' -f $rec.repairs.footprints_linked, $rec.repairs.footprints_total)
                if ($rec.repairs.devices_cloned -gt 0) { $fpN += (' ({0} cloned)' -f $rec.repairs.devices_cloned) }
                $notes += $fpN
            }
            if ($proj.Warnings -contains 'MISSING_PCB') {
                $rec.status = 'PARTIAL_SCH_ONLY'
                $notes += 'source archive missing PCB file'
            } elseif ($proj.Warnings -contains 'MISSING_SCH') {
                $rec.status = 'PARTIAL_PCB_ONLY'
                $notes += 'source archive missing SCH file'
            } else {
                $rec.status = 'SUCCESS'
            }
            $rec.note = ($notes -join '; ')
            $rec.outputs = @{
                eprj3_dir = (To-ForwardSlash $outEprj3Dir)
                epro2     = (To-ForwardSlash $outEpro2)
                cbb_epro2 = if ($Cbb) { (To-ForwardSlash $outCbb) } else { $null }
            }
            $repLog = ''
            if ($rec.repairs) {
                $rp = @()
                if ($rec.repairs.via_rule_synced) { $rp += 'viaRule=synced' }
                if ($rec.repairs.footprints_linked -gt 0) { $rp += ('fp={0}/{1}' -f $rec.repairs.footprints_linked, $rec.repairs.footprints_total) }
                if ($rp.Count -gt 0) { $repLog = ' | ' + ($rp -join ', ') }
            }
            $drcLog = ''
            if ($rec.drc) {
                $dp = @()
                if ($rec.drc.PSObject.Properties['sch'] -and $rec.drc.sch -and $rec.drc.sch.ok) {
                    $dp += ('SCH={0}E/{1}W' -f ($rec.drc.sch.value.fatal + $rec.drc.sch.value.errors), $rec.drc.sch.value.warnings)
                }
                if ($rec.drc.PSObject.Properties['pcb'] -and $rec.drc.pcb -and $rec.drc.pcb.ok) {
                    $dp += ('PCB={0}' -f $rec.drc.pcb.value.totalCount)
                }
                if ($dp.Count -gt 0) { $drcLog = ' | drc=(' + ($dp -join ', ') + ')' }
            }
            Write-Host ("  -> {0} | cbbVerified={1} | previews={2}{3}{4}" -f $rec.status, $rec.cbb_verified, @($rec.previews).Count, $repLog, $drcLog)
        } catch {
            $rec.status = 'FAILED'
            $rec.note = $_.Exception.Message
            Write-Host ("  -> FAILED: {0}" -f $rec.note)
        } finally {
            Remove-DirSafe -Path $pStage
        }

        [void]$results.Add($rec)
    }
} finally {
    Close-HeadlessSession -CliExe $client.Executable -SessionId $sid
    if ($stageRoot) { Remove-DirSafe -Path $stageRoot }
}

$sw.Stop()
$viaSyncedCnt = @($results | Where-Object { $_.PSObject.Properties['repairs'] -and $_.repairs -and $_.repairs.via_rule_synced -eq $true }).Count
$fpLinkedTotal = 0
foreach ($rr in $results) {
    if ($rr.PSObject.Properties['repairs'] -and $rr.repairs -and $rr.repairs.footprints_linked) {
        $fpLinkedTotal += [int]$rr.repairs.footprints_linked
    }
}
$summary = [PSCustomObject]@{
    total             = $results.Count
    success_full      = @($results | Where-Object { $_.status -eq 'SUCCESS' }).Count
    partial           = @($results | Where-Object { $_.status -like 'PARTIAL*' }).Count
    blocked_cadence   = @($results | Where-Object { $_.status -eq 'BLOCKED_CADENCE_BINARY' }).Count
    failed            = @($results | Where-Object { $_.status -eq 'FAILED' }).Count
    cbb_verified      = @($results | Where-Object { $_.cbb_verified -eq $true }).Count
    via_rules_synced  = $viaSyncedCnt
    footprints_linked = $fpLinkedTotal
}

$report = [PSCustomObject]@{
    generated_at        = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    client_distribution = $client.Distribution
    client_version      = $client.Version
    client_executable   = (To-ForwardSlash $client.Executable)
    shell_version       = $PSVersionTable.PSVersion.ToString()
    elapsed_sec         = [Math]::Round($sw.Elapsed.TotalSeconds, 2)
    summary             = $summary
    results             = $results
}

Write-ReportFiles -Report $report -OutRoot $OutFull
if ($Pack) {
    $packPath = New-DeliverablePack -OutRoot $OutFull -PreferCbb ([bool]$Cbb)
    Write-Host ("Deliverable: {0}" -f $packPath)
}
Write-Host "`n=== SUMMARY ==="
Write-Host ($summary | ConvertTo-Json)
Write-Host ("Report   : {0}" -f (Join-Path $OutFull 'REPORT.md'))
Write-Host ("Dashboard: {0}" -f (Join-Path $OutFull 'dashboard.html'))

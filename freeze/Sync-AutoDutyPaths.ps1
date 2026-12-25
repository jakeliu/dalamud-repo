#Requires -Version 5.1
<#
.SYNOPSIS
    Downloads frozen AutoDuty dungeon paths from jakeliu/dalamud-repo (HTTPS, no git needed),
    verifies SHA-256, backs up AutoDutyConfigV2.json + paths/, extracts frozen path JSONs,
    and flips "updatePathsOnStartup": false atomically while no game process is running.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string[]]$ClientDirs,
    [ValidateSet('stable', 'canary')]
    [string]$Channel = 'stable',
    [string]$RawBaseUrl = 'https://raw.githubusercontent.com/jakeliu/dalamud-repo/main',
    [string]$BackupRoot,
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Hard refusal if FFXIV is running on Windows.
$running = @(Get-Process -Name 'ffxiv_dx11' -ErrorAction SilentlyContinue)
if ($running.Count -gt 0 -and -not $DryRun) {
    throw "Refusing to modify AutoDuty config/paths while ffxiv_dx11.exe is running ($($running.Count) process(es)). Close the game first."
}
if ($running.Count -gt 0 -and $DryRun) {
    Write-Warning "ffxiv_dx11.exe is running ($($running.Count) process(es)); continuing only because -DryRun is set."
}

Add-Type -AssemblyName System.IO.Compression.FileSystem

$base = $RawBaseUrl.TrimEnd('/')
$zipName = if ($Channel -eq 'canary') { 'canary-autoduty-paths.zip' } else { 'autoduty-paths.zip' }
$manifestName = if ($Channel -eq 'canary') { 'canary-paths-manifest.json' } else { 'paths-manifest.json' }

$tmpRoot = Join-Path ([IO.Path]::GetTempPath()) ('autoduty-paths-sync-' + [guid]::NewGuid().ToString('N'))
[void][System.IO.Directory]::CreateDirectory($tmpRoot)

function Get-RawZipEntryNames {
    param([Parameter(Mandatory = $true)][string]$ZipFilePath)
    $data = [System.IO.File]::ReadAllBytes($ZipFilePath)
    $eocd = -1
    for ($i = $data.Length - 22; $i -ge [Math]::Max(0, $data.Length - 65557); $i--) {
        if ($data[$i] -eq 0x50 -and $data[$i + 1] -eq 0x4B -and $data[$i + 2] -eq 0x05 -and $data[$i + 3] -eq 0x06) {
            $eocd = $i
            break
        }
    }
    if ($eocd -lt 0) { throw "Missing ZIP end-of-central-directory record: $ZipFilePath" }
    $total = [BitConverter]::ToUInt16($data, $eocd + 10)
    $pos = [BitConverter]::ToUInt32($data, $eocd + 16)
    $names = New-Object System.Collections.Generic.List[string]
    for ($n = 0; $n -lt $total; $n++) {
        if ($pos + 46 -gt $data.Length -or $data[$pos] -ne 0x50 -or $data[$pos + 1] -ne 0x4B -or $data[$pos + 2] -ne 0x01 -or $data[$pos + 3] -ne 0x02) {
            break
        }
        $flags = [BitConverter]::ToUInt16($data, $pos + 8)
        $fnameLen = [BitConverter]::ToUInt16($data, $pos + 28)
        $extraLen = [BitConverter]::ToUInt16($data, $pos + 30)
        $commentLen = [BitConverter]::ToUInt16($data, $pos + 32)
        $enc = if (($flags -band 0x800) -ne 0) { [System.Text.Encoding]::UTF8 } else { [System.Text.Encoding]::GetEncoding(437) }
        $names.Add($enc.GetString($data, $pos + 46, $fnameLen))
        $pos += 46 + $fnameLen + $extraLen + $commentLen
    }
    return $names
}

function Assert-SafeRelativeZipEntry {
    param([Parameter(Mandatory = $true)][string]$EntryName)
    if ($EntryName.Contains('\')) { throw "Unsafe zip entry contains backslash: '$EntryName'" }
    if ($EntryName.StartsWith('/') -or $EntryName -match '^[A-Za-z]:') { throw "Unsafe rooted zip entry: '$EntryName'" }
    $segments = $EntryName.Split('/')
    foreach ($seg in $segments) {
        if ($seg -eq '..') { throw "Unsafe zip entry contains path traversal segment: '$EntryName'" }
    }
}

try {
    $zipPath = Join-Path $tmpRoot $zipName
    $manifestPath = Join-Path $tmpRoot $manifestName
    $headers = @{ 'User-Agent' = 'FrozenStackManager-SyncPaths/1.0' }

    function Fetch-Url($url, $outFile) {
        foreach ($wait in @(0, 2, 5)) {
            if ($wait -gt 0) { Start-Sleep -Seconds $wait }
            try {
                Invoke-WebRequest -Uri $url -Headers $headers -UseBasicParsing -OutFile $outFile -TimeoutSec 30
                return
            } catch {
                $statusCode = $null
                if ($_.Exception.Response -and $_.Exception.Response.StatusCode) {
                    $statusCode = [int]$_.Exception.Response.StatusCode
                }
                if ($statusCode -in @(400, 401, 403, 404) -or $wait -eq 5) {
                    throw "Failed to download ${url}: $($_.Exception.Message)"
                }
            }
        }
    }

    Write-Host "[sync-paths] Downloading $Channel paths manifest and archive from $base/freeze/..."
    Fetch-Url "$base/freeze/$manifestName" $manifestPath
    Fetch-Url "$base/freeze/$zipName" $zipPath

    $manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $expectedSha = ([string]$manifest.zipSha256).ToUpperInvariant()
    if ([string]::IsNullOrWhiteSpace($expectedSha)) {
        throw "Manifest $manifestName is missing zipSha256."
    }
    $actualSha = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToUpperInvariant()
    if ($actualSha -cne $expectedSha) {
        throw "SHA-256 mismatch for $zipName (expected $expectedSha, got $actualSha)"
    }
    Write-Host "[sync-paths] Verified SHA-256: $actualSha"

    # Pre-validate ALL zip entries (raw central directory + JSON check) before touching any client folder.
    foreach ($rawName in (Get-RawZipEntryNames -ZipFilePath $zipPath)) {
        Assert-SafeRelativeZipEntry -EntryName $rawName
    }
    $expectedFileCount = if ($manifest.PSObject.Properties['fileCount']) { [int]$manifest.fileCount } else { -1 }

    $stamp = [DateTimeOffset]::UtcNow.ToString('yyyyMMdd-HHmmss')
    $idx = 0

    foreach ($clientDir in $ClientDirs) {
        $idx++
        if (-not (Test-Path -LiteralPath $clientDir -PathType Container)) {
            throw "Client directory not found: $clientDir"
        }
        $adDir = Join-Path $clientDir 'pluginConfigs\AutoDuty'
        $pathsDir = Join-Path $adDir 'paths'
        $cfgPath = Join-Path $adDir 'AutoDutyConfigV2.json'
        $clientTag = (Split-Path -Leaf $clientDir.TrimEnd('\', '/')) -replace '[^A-Za-z0-9._-]', '_'
        $bRoot = if ($BackupRoot) { $BackupRoot } else { Join-Path $clientDir '_archive' }
        $backupDir = Join-Path $bRoot "autoduty-paths-backup-${clientTag}-${idx}-${stamp}"

        Write-Host "[sync-paths] Client: $clientTag ($adDir)"
        if ($DryRun) {
            $countLabel = if ($expectedFileCount -ge 0) { "$expectedFileCount" } else { 'all' }
            Write-Host "  [DRY RUN] Would back up to: $backupDir"
            Write-Host "  [DRY RUN] Would extract $countLabel path JSONs into: $pathsDir"
            if (Test-Path -LiteralPath $cfgPath -PathType Leaf) {
                $rawCfg = Get-Content -LiteralPath $cfgPath -Raw -Encoding UTF8
                $m = [regex]::Match($rawCfg, '"updatePathsOnStartup"\s*:\s*(true|false)')
                $curVal = if ($m.Success) { $m.Groups[1].Value } else { 'missing' }
                Write-Host "  [DRY RUN] AutoDutyConfigV2.json updatePathsOnStartup=$curVal -> false"
            } else {
                Write-Host "  [DRY RUN] AutoDutyConfigV2.json not found yet (skipped)"
            }
            continue
        }

        [void][System.IO.Directory]::CreateDirectory($pathsDir)
        $pathsRootFull = ([System.IO.Path]::GetFullPath($pathsDir)).TrimEnd('\') + '\'

        # Validate every destination stays strictly inside paths/ before extracting any file.
        $zip = [System.IO.Compression.ZipFile]::OpenRead($zipPath)
        try {
            $toExtract = New-Object System.Collections.Generic.List[object]
            foreach ($entry in $zip.Entries) {
                if ([string]::IsNullOrEmpty($entry.Name)) { continue }
                Assert-SafeRelativeZipEntry -EntryName $entry.FullName
                if (-not $entry.FullName.ToLowerInvariant().EndsWith('.json')) {
                    throw "Unexpected non-JSON file in paths zip: $($entry.FullName)"
                }
                $destFile = [System.IO.Path]::GetFullPath((Join-Path $pathsDir ($entry.FullName -replace '/', '\')))
                if (-not $destFile.StartsWith($pathsRootFull, [System.StringComparison]::OrdinalIgnoreCase)) {
                    throw "Zip entry escapes paths directory: $($entry.FullName)"
                }
                $toExtract.Add([pscustomobject]@{ Entry = $entry; Dest = $destFile })
            }
            if ($expectedFileCount -ge 0 -and $toExtract.Count -ne $expectedFileCount) {
                throw "Extracted path count ($($toExtract.Count)) does not match manifest fileCount ($expectedFileCount)."
            }

            [void][System.IO.Directory]::CreateDirectory($backupDir)
            if (Test-Path -LiteralPath $cfgPath -PathType Leaf) {
                Copy-Item -LiteralPath $cfgPath -Destination (Join-Path $backupDir 'AutoDutyConfigV2.json') -Force
            }
            if (Test-Path -LiteralPath $pathsDir -PathType Container) {
                Copy-Item -LiteralPath $pathsDir -Destination (Join-Path $backupDir 'paths') -Recurse -Force
            }

            foreach ($item in $toExtract) {
                $destSub = Split-Path -Parent $item.Dest
                [void][System.IO.Directory]::CreateDirectory($destSub)
                [System.IO.Compression.ZipFileExtensions]::ExtractToFile($item.Entry, $item.Dest, $true)
            }
            $extractedCount = $toExtract.Count
        } finally {
            $zip.Dispose()
        }

        if (Test-Path -LiteralPath $cfgPath -PathType Leaf) {
            $rawBytes = [System.IO.File]::ReadAllBytes($cfgPath)
            $hasBom = ($rawBytes.Length -ge 3 -and $rawBytes[0] -eq 0xEF -and $rawBytes[1] -eq 0xBB -and $rawBytes[2] -eq 0xBF)
            $utf8Enc = New-Object System.Text.UTF8Encoding($hasBom)
            $rawCfg = if ($hasBom) {
                $utf8Enc.GetString($rawBytes, 3, $rawBytes.Length - 3)
            } else {
                $utf8Enc.GetString($rawBytes)
            }
            $m = [regex]::Match($rawCfg, '"updatePathsOnStartup"\s*:\s*(true|false)')
            if (-not $m.Success) {
                Write-Warning "  'updatePathsOnStartup' key not found in $cfgPath; left unchanged."
            } elseif ($m.Groups[1].Value -eq 'false') {
                Write-Host "  updatePathsOnStartup already false (left AutoDutyConfigV2.json untouched; backup: $backupDir)"
            } else {
                $updated = [regex]::Replace($rawCfg, '("updatePathsOnStartup"\s*:\s*)(true|false)', '${1}false', 1)
                $tmpCfg = "$cfgPath.tmp-$([guid]::NewGuid().ToString('N'))"
                try {
                    [System.IO.File]::WriteAllText($tmpCfg, $updated, $utf8Enc)
                    [System.IO.File]::Replace($tmpCfg, $cfgPath, [NullString]::Value, $true)
                } finally {
                    if (Test-Path -LiteralPath $tmpCfg) {
                        Remove-Item -LiteralPath $tmpCfg -Force -ErrorAction SilentlyContinue
                    }
                }
                Write-Host "  Updated updatePathsOnStartup -> false (BOM preserved=$hasBom, backup: $backupDir)"
            }
        }
        Write-Host "  Extracted $extractedCount frozen path JSONs into $pathsDir"
    }
} finally {
    if (Test-Path -LiteralPath $tmpRoot) {
        Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# Zips the repo plus Redis and the gate into one download, for people whose work network
# won't let them reach GitHub releases. No keys, no certs, no data. Those get made on first run.
# Usage: tools\bundle.ps1 [label]
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
trap { Write-Host "error: $($_.Exception.Message)" -ForegroundColor Red; exit 1 }

$Root = Split-Path -Parent $PSScriptRoot
Add-Type -AssemblyName System.IO.Compression.FileSystem
$v = Get-Content "$Root\config\versions.json" -Raw | ConvertFrom-Json
$label = if ($args.Count) { $args[0] } else { 'local' }

$runtime = @("runtime\gate\$($v.gate.version)") + @($v.redis.PSObject.Properties.Name | ForEach-Object { "runtime\redis\$_" })
foreach ($r in $runtime) { if (-not (Test-Path "$Root\$r")) { throw "$r is missing. Run: cache use azure-cache, then cache use azure-managed" } }

$name = "azcachelocal-$label-win-x64"
$zip = "$Root\dist\$name.zip"
if (-not (Test-Path "$Root\dist")) { New-Item -ItemType Directory "$Root\dist" | Out-Null }
if (Test-Path $zip) { Remove-Item $zip -Force }

$files = @()
foreach ($d in @('scripts', 'config', 'tools', 'gate') + $runtime) { $files += Get-ChildItem "$Root\$d" -Recurse -File | Where-Object { $_.FullName -notmatch '\\(bin|obj)\\' } }
$files += Get-ChildItem "$Root\tests" -Recurse -File | Where-Object { $_.FullName -notmatch '\\(bin|obj)\\' }
foreach ($f in 'cache.cmd', 'README.md', 'LICENSE', 'THIRD_PARTY_NOTICES.md', '.env.example', '.gitignore') {
    if (Test-Path "$Root\$f") { $files += Get-Item "$Root\$f" -Force }
}

Write-Host "Compressing $name.zip"
$z = [IO.Compression.ZipFile]::Open($zip, 'Create')
try {
    foreach ($f in $files) {
        $rel = "$name/" + ($f.FullName.Substring($Root.Length + 1) -replace '\\', '/')
        [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($z, $f.FullName, $rel, 'Optimal')
    }
}
finally { $z.Dispose() }
Write-Host "Bundle: dist\$name.zip ($([math]::Round((Get-Item $zip).Length / 1MB)) MB)"
exit 0

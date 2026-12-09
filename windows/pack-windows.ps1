param([string]$Output = (Join-Path $PSScriptRoot 'dist'))
$ErrorActionPreference = 'Stop'
$version = '45.6.2'
$asset = "electron-v$version-win32-x64.zip"
$expected = '0aa6bf239dec143cff672ff7e86ff8c1d4ff27b6539f604758d0607403905290'
$work = Join-Path ([System.IO.Path]::GetTempPath()) ('BuddyDesk-pack-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory $work | Out-Null
try {
 if (!(Test-Path (Join-Path $PSScriptRoot 'assets/roles')) -and (Test-Path (Join-Path $PSScriptRoot 'role-assets.zip'))) {
   Expand-Archive -LiteralPath (Join-Path $PSScriptRoot 'role-assets.zip') -DestinationPath (Join-Path $PSScriptRoot 'assets') -Force
 }
 $runtime = Join-Path $work $asset
 Invoke-WebRequest -UseBasicParsing "https://github.com/electron/electron/releases/download/v$version/$asset" -OutFile $runtime
 if ((Get-FileHash $runtime -Algorithm SHA256).Hash.ToLowerInvariant() -ne $expected) { throw 'Unexpected Electron runtime digest' }
 $dir = Join-Path $work 'BuddyDesk-Windows-x64'
 Expand-Archive -LiteralPath $runtime -DestinationPath $dir
 Rename-Item (Join-Path $dir 'electron.exe') 'BuddyDesk.exe'
 $appSource = Join-Path $dir 'resources/app'
 New-Item -ItemType Directory $appSource | Out-Null
 foreach ($name in @('package.json','core.cjs','main.cjs','scan.cjs','ci-smoke.cjs','workbuddy-log.cjs','route.cjs','shell.cjs','preload.cjs','index.html','renderer.js','roles.js','role-styles.css','style.css','assets')) {
   Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) -Destination $appSource -Recurse
 }
 Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'README.md') -Destination $dir
 New-Item -ItemType Directory -Path $Output -Force | Out-Null
 $dest = Join-Path $Output 'BuddyDesk-Windows-0.2.0-x64.zip'
 Compress-Archive -Path $dir -DestinationPath $dest -Force
 Get-FileHash $dest -Algorithm SHA256
} finally { Remove-Item $work -Recurse -Force }

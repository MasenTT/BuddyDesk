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
 $appVersion = (Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot 'package.json') | ConvertFrom-Json).version
 if ($appVersion -ne '0.6.25') { throw 'Package version does not match release version' }
 $editor = Join-Path $work 'rcedit-x64.exe'
 Invoke-WebRequest -UseBasicParsing 'https://github.com/electron/rcedit/releases/download/v2.0.0/rcedit-x64.exe' -OutFile $editor
 if ((Get-FileHash $editor -Algorithm SHA256).Hash.ToLowerInvariant() -ne '3e7801db1a5edbec91b49a24a094aad776cb4515488ea5a4ca2289c400eade2a') { throw 'Unexpected Electron resource editor digest' }
 $exe = Join-Path $dir 'BuddyDesk.exe'
 & $editor $exe --set-file-version $appVersion --set-product-version $appVersion --set-version-string ProductName BuddyDesk --set-version-string FileDescription BuddyDesk
 if ($LASTEXITCODE -ne 0) { throw "Unable to write BuddyDesk executable version ($LASTEXITCODE)" }
 $exeInfo = (Get-Item -LiteralPath $exe).VersionInfo
 if ($exeInfo.FileVersion -notmatch '^0[.]6[.]25([.]0)?$' -or $exeInfo.ProductVersion -notmatch '^0[.]6[.]25([.]0)?$') { throw 'Executable version metadata did not match 0.6.25' }
 Write-Host "BuddyDesk.exe FileVersion=$($exeInfo.FileVersion); ProductVersion=$($exeInfo.ProductVersion)"

 $appSource = Join-Path $dir 'resources/app'
 New-Item -ItemType Directory $appSource | Out-Null
 foreach ($name in @('package.json','core.cjs','main.cjs','scan.cjs','ci-smoke.cjs','workbuddy-log.cjs','route.cjs','windows-default-route.cjs','shell.cjs','preload.cjs','index.html','renderer.js','roles.js','role-styles.css','style.css','assets')) {
   Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) -Destination $appSource -Recurse
 }
 Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'README.md') -Destination $dir
 New-Item -ItemType Directory -Path $Output -Force | Out-Null
 $dest = Join-Path $Output 'BuddyDesk-Windows-0.6.25-x64.zip'
 Compress-Archive -Path $dir -DestinationPath $dest -Force
 Get-FileHash $dest -Algorithm SHA256
} finally { Remove-Item $work -Recurse -Force }

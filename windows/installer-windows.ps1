param(
 [Parameter(Mandatory)][string]$PortableZip,
 [Parameter(Mandatory)][string]$Output,
 [switch]$Verify,
 [string]$ReportDirectory
)
$ErrorActionPreference = 'Stop'
if ($Verify -and !$ReportDirectory) { throw 'Provide -ReportDirectory with -Verify' }
$zip = (Resolve-Path -LiteralPath $PortableZip).Path
$dist = (New-Item -ItemType Directory -Path $Output -Force).FullName
$compiler = (Get-Command ISCC.exe -ErrorAction SilentlyContinue).Source
if (!$compiler -and -not [string]::IsNullOrEmpty(${env:ProgramFiles(x86)})) {
 $compiler = Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 6\ISCC.exe'
}
if (!$compiler -or !(Test-Path -LiteralPath $compiler)) { throw 'Inno Setup 6 was not found on this Windows host' }
$work = Join-Path ([IO.Path]::GetTempPath()) ('BuddyDesk-setup-' + [guid]::NewGuid().ToString('N'))
New-Item -Path $work -ItemType Directory | Out-Null
function Start-Checked([string]$Executable,[string]$Arguments,[int]$TimeoutMs) {
 $p = Start-Process -FilePath $Executable -ArgumentList $Arguments -PassThru
 if (!$p.WaitForExit($TimeoutMs)) {
  Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
  throw "Timed out: $Executable"
 }
 if ($p.ExitCode -ne 0) { throw "Exit $($p.ExitCode): $Executable" }
}
try {
 Expand-Archive -LiteralPath $zip -DestinationPath $work
 $payload = Join-Path $work 'BuddyDesk-Windows-x64'
 if (!(Test-Path -LiteralPath (Join-Path $payload 'resources\app\ci-smoke.cjs'))) { throw 'Unexpected package structure' }
 & $compiler "/DPayload=$payload" "/O$dist" (Join-Path $PSScriptRoot 'installer.iss')
 if ($LASTEXITCODE -ne 0) { throw "Inno compiler exit $LASTEXITCODE" }
 $setup = Join-Path $dist 'BuddyDesk-Windows-0.6.23-x64-Setup.exe'
 if (!(Test-Path -LiteralPath $setup)) { throw 'Setup EXE missing' }
 $metadata = (Get-Item -LiteralPath $setup).VersionInfo
 $fileVersion = '{0}.{1}.{2}.{3}' -f $metadata.FileMajorPart,$metadata.FileMinorPart,$metadata.FileBuildPart,$metadata.FilePrivatePart
 $productVersion = ([string]$metadata.ProductVersion).Trim()
 if ($fileVersion -ne '0.6.23.0' -or $productVersion -notmatch '^0[.]6[.]23([.]0)?$') {
  throw "Installer version mismatch: file=$fileVersion product=$productVersion"
 }
 Write-Host "Setup.exe FileVersion=$fileVersion; ProductVersion=$productVersion"

 if ($Verify) {
  if ($env:GITHUB_ACTIONS -ne 'true') { throw '-Verify is restricted to an isolated GitHub Actions runner' }
  $reports = (New-Item -ItemType Directory -Path $ReportDirectory -Force).FullName
  $dest = Join-Path $work 'Install with space'
  $smoke = Join-Path $reports 'installed-smoke.json'
  Start-Checked $setup ('/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /DIR="' + $dest + '"') 90000
  $app = Join-Path $dest 'BuddyDesk.exe'
  $uninstaller = Join-Path $dest 'unins000.exe'
  if (!(Test-Path -LiteralPath $app) -or !(Test-Path -LiteralPath $uninstaller)) { throw 'Installed EXE or uninstaller missing' }
  try {
   $env:BUDDYDESK_SMOKE_REPORT=$smoke
   Start-Checked $app '--ci-smoke' 45000
   $result = Get-Content -LiteralPath $smoke -Raw | ConvertFrom-Json
   if (!$result.ok -or $result.platform -ne 'win32' -or $result.arch -ne 'x64' -or $result.appVersion -ne '0.6.23' -or !$result.noWorkBuddy) {
    throw 'Installed demo smoke did not confirm Windows x64 and no WorkBuddy access'
   }
  } finally {
   Remove-Item Env:\BUDDYDESK_SMOKE_REPORT -ErrorAction SilentlyContinue
   Start-Checked $uninstaller '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART' 90000
  }
  if (Test-Path -LiteralPath $app) { throw 'Installed EXE survived uninstall' }
  @{ install=$true; launch=$true; uninstall=$true; noWorkBuddy=$true } | ConvertTo-Json | Set-Content (Join-Path $reports 'installer.json')
 }
 Get-FileHash -LiteralPath $setup -Algorithm SHA256
} finally {
 # Inno may finish deleting a temp file just after its launcher exits.
 # Cleanup must not overwrite a confirmed install/launch/uninstall result.
 for ($attempt = 0; $attempt -lt 4; $attempt++) {
  if (!(Test-Path -LiteralPath $work)) { break }
  try {
   Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction Stop
   break
  } catch {
   if (!(Test-Path -LiteralPath $work)) { break }
   if ($attempt -eq 3) { Write-Warning 'Some temporary build files remain in this runner'; break }
   Start-Sleep -Milliseconds 350
  }
 }
}

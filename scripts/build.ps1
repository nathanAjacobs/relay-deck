<#
.SYNOPSIS
  Builds Relay Deck: the core, the Windows desktop app and the Android APK.

.DESCRIPTION
  Targets (default: all):
    core     cargo build in core\           -> core\target\<mode>\relay-deck-core.exe
    desktop  the core, then flutter build windows, with the matching core
             copied next to the GUI          -> apps\desktop\build\windows\x64\runner\<Mode>\
    mobile   flutter build apk               -> apps\mobile\build\app\outputs\flutter-apk\app-<mode>.apk

  A running Relay Deck (core or desktop app) locks the files being replaced,
  so the script stops it first. Start it again from the desktop app.

  For the Windows installer, use installer\windows\build.ps1.

.EXAMPLE
  .\scripts\build.ps1
  Builds everything in release mode.
.EXAMPLE
  .\scripts\build.ps1 desktop -Mode debug
.EXAMPLE
  .\scripts\build.ps1 mobile -Install
  Builds the APK and installs it on the connected phone.
#>
[CmdletBinding()]
param(
  [Parameter(Position = 0)]
  [ValidateSet('all', 'core', 'desktop', 'mobile')]
  [string[]]$Target = 'all',

  [ValidateSet('release', 'debug')]
  [string]$Mode = 'release',

  # After building the APK, install it on the connected Android device.
  [switch]$Install
)

$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$core = Join-Path $repo 'core'
$desktop = Join-Path $repo 'apps\desktop'
$mobile = Join-Path $repo 'apps\mobile'
$config = if ($Mode -eq 'release') { 'Release' } else { 'Debug' }

function Invoke-Checked([string]$what, [scriptblock]$cmd) {
  Write-Host "==> $what" -ForegroundColor Cyan
  # Windows PowerShell 5.1 turns a native tool's stderr (cargo's progress
  # output) into errors under 'Stop'; judge success by the exit code instead.
  $saved = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try { & $cmd 2>&1 | ForEach-Object { "$_" } } finally { $ErrorActionPreference = $saved }
  if ($LASTEXITCODE -ne 0) { throw "$what failed (exit code $LASTEXITCODE)" }
}

function Stop-RelayDeck {
  $running = Get-Process -Name 'relay-deck-core', 'relay_deck_desktop' -ErrorAction SilentlyContinue
  foreach ($p in $running) {
    Write-Host "Stopping $($p.Name) (pid $($p.Id)) so its files can be replaced" -ForegroundColor Yellow
    Stop-Process -Id $p.Id -Force
    $p.WaitForExit(5000) | Out-Null
  }
}

if ($Target -contains 'all') { $Target = 'core', 'desktop', 'mobile' }
$wantCore = ($Target -contains 'core') -or ($Target -contains 'desktop')
$outputs = @()
$started = Get-Date

if ($wantCore) { Stop-RelayDeck }

if ($wantCore) {
  $cargoArgs = @('build')
  if ($Mode -eq 'release') { $cargoArgs += '--release' }
  Push-Location $core
  try { Invoke-Checked "Building the core ($Mode)" { cargo @cargoArgs } } finally { Pop-Location }
  $outputs += Join-Path $core "target\$Mode\relay-deck-core.exe"
}

if ($Target -contains 'desktop') {
  Push-Location $desktop
  try { Invoke-Checked "Building the desktop app ($Mode)" { flutter build windows "--$Mode" } } finally { Pop-Location }
  $bundle = Join-Path $desktop "build\windows\x64\runner\$config"
  # The desktop build bundles whichever core it finds first (release before
  # debug); make sure it's the one just built.
  Copy-Item (Join-Path $core "target\$Mode\relay-deck-core.exe") $bundle -Force
  $outputs += Join-Path $bundle 'relay_deck_desktop.exe'
}

if ($Target -contains 'mobile') {
  Push-Location $mobile
  try {
    Invoke-Checked "Building the Android APK ($Mode)" { flutter build apk "--$Mode" }
    if ($Install) { Invoke-Checked 'Installing the APK on the connected phone' { flutter install "--$Mode" } }
  } finally { Pop-Location }
  $outputs += Join-Path $mobile "build\app\outputs\flutter-apk\app-$Mode.apk"
}

$took = [int]((Get-Date) - $started).TotalSeconds
Write-Host "Done in ${took}s:" -ForegroundColor Green
$outputs | ForEach-Object { Write-Host "  $_" }

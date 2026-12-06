<#
.SYNOPSIS
  Builds the Relay Deck Windows installer: dist\RelayDeck-Setup-<version>.exe.

.DESCRIPTION
  1. Builds the core (cargo build --release).
  2. Builds the desktop app (flutter build windows --release), which bundles the core.
  3. Stages the bundle plus the Visual C++ runtime DLLs, so the PC needs no
     separate VC++ redistributable.
  4. Compiles installer\windows\relay-deck.iss with Inno Setup 6.

  The version comes from apps\desktop\pubspec.yaml unless -Version is given.

.EXAMPLE
  .\installer\windows\build.ps1
.EXAMPLE
  .\installer\windows\build.ps1 -SkipBuild -Version 1.2.0
#>
[CmdletBinding()]
param(
  [string]$Version,
  # Reuse the existing release builds instead of rebuilding.
  [switch]$SkipBuild
)

$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$desktop = Join-Path $repo 'apps\desktop'
$bundle = Join-Path $desktop 'build\windows\x64\runner\Release'
$stage = Join-Path $repo 'build\installer\stage'
$dist = Join-Path $repo 'dist'

function Invoke-Checked([string]$what, [scriptblock]$cmd) {
  Write-Host "==> $what" -ForegroundColor Cyan
  # Windows PowerShell 5.1 turns a native tool's stderr (cargo's progress
  # output) into errors under 'Stop'; judge success by the exit code instead.
  $saved = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try { & $cmd 2>&1 | ForEach-Object { "$_" } } finally { $ErrorActionPreference = $saved }
  if ($LASTEXITCODE -ne 0) { throw "$what failed (exit code $LASTEXITCODE)" }
}

if (-not $Version) {
  $line = Select-String -Path (Join-Path $desktop 'pubspec.yaml') -Pattern '^version:\s*([0-9]+\.[0-9]+\.[0-9]+)' | Select-Object -First 1
  if (-not $line) { throw 'Cannot read the version from apps\desktop\pubspec.yaml; pass -Version.' }
  $Version = $line.Matches[0].Groups[1].Value
}
Write-Host "Relay Deck $Version"

if (-not $SkipBuild) {
  Push-Location (Join-Path $repo 'core')
  try { Invoke-Checked 'Building the core' { cargo build --release } } finally { Pop-Location }
  Push-Location $desktop
  try { Invoke-Checked 'Building the desktop app' { flutter build windows --release } } finally { Pop-Location }
}

foreach ($exe in 'relay_deck_desktop.exe', 'relay-deck-core.exe') {
  if (-not (Test-Path (Join-Path $bundle $exe))) { throw "Missing $exe in $bundle. Build without -SkipBuild." }
}
# The desktop build copies whichever core it finds; make sure it's the release one.
Copy-Item (Join-Path $repo 'core\target\release\relay-deck-core.exe') $bundle -Force

Write-Host '==> Staging files' -ForegroundColor Cyan
if (Test-Path $stage) { Remove-Item $stage -Recurse -Force }
New-Item -ItemType Directory -Force $stage | Out-Null
Copy-Item (Join-Path $bundle '*') $stage -Recurse
Get-ChildItem $stage -Recurse -Include *.pdb, *.lib, *.exp | Remove-Item -Force

# App-local Visual C++ runtime, from the Visual Studio redist folder.
$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
$vs = if (Test-Path $vswhere) { & $vswhere -latest -products * -property installationPath } else { $null }
$crt = if ($vs) {
  Get-ChildItem (Join-Path $vs 'VC\Redist\MSVC') -Directory -ErrorAction SilentlyContinue |
    Sort-Object { try { [version]$_.Name } catch { [version]'0.0' } } -Descending |
    ForEach-Object { Get-ChildItem (Join-Path $_.FullName 'x64') -Directory -Filter 'Microsoft.VC*.CRT' -ErrorAction SilentlyContinue } |
    Select-Object -First 1
}
if (-not $crt) { throw 'Cannot find the Visual C++ redist DLLs (VC\Redist\MSVC\<ver>\x64\Microsoft.VC*.CRT). Install the VS C++ workload.' }
Copy-Item (Join-Path $crt.FullName '*.dll') $stage
Write-Host "Bundled VC++ runtime from $($crt.FullName)"

$iscc = (Get-Command iscc.exe -ErrorAction SilentlyContinue).Source
if (-not $iscc) {
  $iscc = @(
    (Join-Path $env:LOCALAPPDATA 'Programs\Inno Setup 6\ISCC.exe'),
    (Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 6\ISCC.exe'),
    (Join-Path $env:ProgramFiles 'Inno Setup 6\ISCC.exe')
  ) | Where-Object { Test-Path $_ } | Select-Object -First 1
}
if (-not $iscc) { throw 'Inno Setup 6 not found. Install it with: winget install JRSoftware.InnoSetup' }

New-Item -ItemType Directory -Force $dist | Out-Null
$iss = Join-Path $PSScriptRoot 'relay-deck.iss'
Invoke-Checked 'Compiling the installer' { & $iscc "/DAppVersion=$Version" "/DStageDir=$stage" "/DOutputDir=$dist" $iss }

$out = Join-Path $dist "RelayDeck-Setup-$Version.exe"
Write-Host "Done: $out" -ForegroundColor Green

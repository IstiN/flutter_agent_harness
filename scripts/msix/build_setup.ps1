# Builds fa-setup-windows-x64.exe from the Flutter Release bundle with
# Inno Setup, then signs it when Azure Trusted Signing is configured.
#
# gh-2535: the per-user installer (fa_setup.iss - no UAC, update =
# re-run the new installer). Signing is env-gated: with TRUSTED_SIGNING_*
# repo secrets set, the setup exe is signed and SmartScreen stops
# warning; without them the script succeeds and the exe ships unsigned
# (the pre-existing zip behavior - nothing regresses).
#
# NOTE: this file is intentionally ASCII-only (gh-1945 rule) - Windows
# PowerShell 5.1 decodes BOM-less scripts as ANSI and UTF-8 punctuation
# inside string literals breaks the parser.
#
# CI usage (build-windows.yml):
#   powershell -File scripts/msix/build_setup.ps1 `
#     -BuildDir 'flutter_app/build/windows/x64/runner/Release' `
#     -Version $msixVersion -OutExe 'fa-setup-windows-x64.exe'
param(
  [Parameter(Mandatory = $true)][string]$BuildDir,
  [Parameter(Mandatory = $true)][string]$Version,
  [string]$OutExe = 'fa-setup-windows-x64.exe'
)

$ErrorActionPreference = 'Stop'

# --- Locate (or install) Inno Setup --------------------------------------
$isccCandidates = @(
  "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe",
  "$env:ProgramFiles\Inno Setup 6\ISCC.exe",
  # winget's per-user install (JRSoftware.InnoSetup defaults to
  # %LOCALAPPDATA%\Programs when the session is not elevated) - gh-2535
  "$env:LOCALAPPDATA\Programs\Inno Setup 6\ISCC.exe"
)
$iscc = $isccCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $iscc) {
  if (Get-Command choco -ErrorAction SilentlyContinue) {
    Write-Host 'ISCC not found - installing innosetup via chocolatey'
    choco install innosetup -y --no-progress --limit-output
    $iscc = $isccCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1
  }
}
if (-not $iscc) {
  throw 'Inno Setup 6 (ISCC.exe) not found and chocolatey is unavailable'
}
Write-Host "ISCC: $iscc"

# --- Sanity: the bundle must exist (fail loud like the zip verify step) ---
$exe = Join-Path $BuildDir 'Fa.exe'
if (-not (Test-Path $exe)) {
  throw "Fa.exe not found in $BuildDir - build before the installer"
}

# --- Compile --------------------------------------------------------------
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$iss = Join-Path $PSScriptRoot 'fa_setup.iss'
$outDir = Join-Path $repoRoot 'build\setup'
New-Item -ItemType Directory -Force -Path $outDir | Out-Null
# Resolve the build dir to an absolute path BEFORE invoking ISCC: the .iss
# embeds it via /D and the process cwd is the script dir, not the repo root.
$absBuild = (Resolve-Path $BuildDir).Path

& $iscc /Qp `
  "/DAPP_VERSION=$Version" `
  "/DBUILD_DIR=$absBuild" `
  "/O$outDir" `
  $iss
if ($LASTEXITCODE -ne 0) {
  throw "ISCC failed with exit code $LASTEXITCODE"
}
$setupExe = Join-Path $outDir 'fa-setup-windows-x64.exe'
if (-not (Test-Path $setupExe)) {
  throw "Installer not produced: $setupExe"
}

# --- Optional: Azure Trusted Signing (warnings-free install) ---------------
# Configure via repo secrets: TRUSTED_SIGNING_ACCOUNT, TRUSTED_SIGNING_ENDPOINT,
# TRUSTED_SIGNING_TENANT_ID, TRUSTED_SIGNING_CLIENT_ID, TRUSTED_SIGNING_CLIENT_SECRET,
# TRUSTED_SIGNING_CERT_NAME. Absent -> skip silently (unsigned artifact).
$tsAccount = $env:TRUSTED_SIGNING_ACCOUNT
if ($tsAccount) {
  Write-Host 'Trusted Signing configured - signing the installer'
  if (-not (Get-Command azuresigntool -ErrorAction SilentlyContinue)) {
    # Pinned: AzureSignTool majors routinely break flags (README's own
    # advice) — the signing leg must not drift under us.
    dotnet tool install --global AzureSignTool --version 7.0.*
    if (-not (Get-Command azuresigntool -ErrorAction SilentlyContinue)) {
      throw 'azuresigntool unavailable - cannot sign (dotnet tool install failed)'
    }
  }
  # AzureSignTool verb map:
  #   -kvu vault url  -kvi client id  -kvs client secret  -kvt tenant id
  #   -kvc certificate name  -tr RFC3161 timestamp server  -td timestamp digest
  $vaultUrl = $env:TRUSTED_SIGNING_ENDPOINT
  if (-not $vaultUrl) {
    # The codesigning endpoint is account-specific and always known for a
    # Trusted Signing account — guessing a vault.azure.net shape would sign
    # into a nonexistent vault (round-1 review, gh-2535).
    throw 'TRUSTED_SIGNING_ENDPOINT is not set - cannot sign without it'
  }
  & azuresigntool sign `
    -kvu $vaultUrl `
    -kvi $env:TRUSTED_SIGNING_CLIENT_ID `
    -kvs $env:TRUSTED_SIGNING_CLIENT_SECRET `
    -kvt $env:TRUSTED_SIGNING_TENANT_ID `
    -kvc $env:TRUSTED_SIGNING_CERT_NAME `
    -tr http://timestamp.digicert.com `
    -td sha256 `
    $setupExe
  if ($LASTEXITCODE -ne 0) {
    throw "azuresigntool failed with exit code $LASTEXITCODE"
  }
} else {
  Write-Host 'TRUSTED_SIGNING_ACCOUNT not set - shipping UNSIGNED installer'
}

# --- Publish next to the zip so the release attach finds it ---------------
$target = Join-Path $repoRoot $OutExe
Move-Item -Force -Path $setupExe -Destination $target
Get-Item $target | Select-Object Name, Length | Format-List | Out-String | Write-Host

<#
  PACKAGE REGISTRY (npm + pip) - send package installs through the Koi gateway.

  Docs ref: "Deploying Registry Configuration", "NPM", "Python".

  WHY THIS IS SEPARATE FROM THE PAC FILE
    npm and pip do NOT read PAC files. With only 04-pac-proxy.ps1 applied, `npm install`
    still goes straight to registry.npmjs.org and Koi never sees it (test case 18 shows
    this). These CLIs have to be pointed at Koi's registry endpoints directly.

  TRUST
    None needed. Koi's registry endpoints use a publicly trusted certificate, so the
    Koi Root CA from 04 is not involved here.

  RUN AS THE LOGGED-ON USER (not SYSTEM). `npm config set` and `pip config set` write
  user-level config (%USERPROFILE%\.npmrc and %APPDATA%\pip\pip.ini). This is why the
  Intune instructions say "Run this script using the logged-on credentials = Yes".
  Admin is NOT required.

  USAGE
    ./05-registry-config.ps1 -Subdomain "<customer_subdomain>"
    ./05-registry-config.ps1 -NpmRegistry "https://..." -PypiIndex "https://.../simple"
    ./05-registry-config.ps1 -Remove     # back to the public registries
#>
[CmdletBinding()]
param(
  [string]$Subdomain   = $env:KOI_SUBDOMAIN,
  [string]$NpmRegistry = "",
  [string]$PypiIndex   = "",
  [switch]$Remove
)

$ErrorActionPreference = "Stop"

# Make sure node/npm/python from 01-install-base.ps1 are on PATH in this session.
$env:Path = [Environment]::GetEnvironmentVariable("Path", "Machine") + ";" +
            [Environment]::GetEnvironmentVariable("Path", "User")

$hasNpm = [bool](Get-Command npm -ErrorAction SilentlyContinue)
$hasPy  = [bool](Get-Command python -ErrorAction SilentlyContinue)
if (-not $hasNpm) { Write-Warning "npm not found - run provisioning\01-install-base.ps1 first. Skipping npm." }
if (-not $hasPy)  { Write-Warning "python not found - run provisioning\01-install-base.ps1 first. Skipping pip." }

# =================================================================================
if ($Remove) {
  Write-Host "Removing Koi registry configuration for $env:USERNAME ..." -ForegroundColor Cyan
  if ($hasNpm) {
    cmd /c "npm config delete registry 2>&1" | Out-Null
    cmd /c "npm config delete replace-registry-host 2>&1" | Out-Null
    Write-Host "  npm registry -> $(cmd /c 'npm config get registry 2>&1')"
  }
  if ($hasPy) {
    cmd /c "python -m pip config --user unset global.index-url 2>&1" | Out-Null
    Write-Host "  pip index-url -> (default: https://pypi.org/simple)"
  }
  Write-Host "Done." -ForegroundColor Green
  return
}

# =================================================================================
if (-not $Subdomain -and (-not $NpmRegistry -or -not $PypiIndex)) {
  throw "Pass -Subdomain (or set KOI_SUBDOMAIN), or pass -NpmRegistry and -PypiIndex. The URLs are in the AES portal."
}
if (-not $NpmRegistry) { $NpmRegistry = "https://koi-npmjs-$Subdomain.gateway.koi.security" }
if (-not $PypiIndex)   { $PypiIndex   = "https://koi-pypi-$Subdomain.gateway.koi.security/simple" }

if ($env:NPM_CONFIG_REGISTRY) {
  Write-Warning "NPM_CONFIG_REGISTRY is set ($env:NPM_CONFIG_REGISTRY) and will override .npmrc. Remove it for this test."
}

if ($hasNpm) {
  Write-Host "npm" -ForegroundColor Cyan
  cmd /c "npm config set registry `"$NpmRegistry`" 2>&1" | Out-Null
  # Write the Koi registry into lock files instead of keeping registry.npmjs.org URLs.
  cmd /c "npm config set replace-registry-host always 2>&1" | Out-Null
  $got = (cmd /c "npm config get registry 2>&1" | Select-Object -Last 1).Trim()
  Write-Host "  registry = $got"
  if ($got.TrimEnd("/") -ne $NpmRegistry.TrimEnd("/")) { Write-Warning "npm registry did not take - check for an NPM_CONFIG_REGISTRY variable or a project .npmrc." }
}

if ($hasPy) {
  Write-Host "pip" -ForegroundColor Cyan
  cmd /c "python -m pip config --user set global.index-url `"$PypiIndex`" 2>&1" | Out-Null
  $got = (cmd /c "python -m pip config get global.index-url 2>&1" | Select-Object -Last 1).Trim()
  Write-Host "  index-url = $got"
}

Write-Host "`nNext: run .\06-validate-routing.ps1 -AllowedPackage <pkg> -BlockedPackage <pkg>" -ForegroundColor Yellow

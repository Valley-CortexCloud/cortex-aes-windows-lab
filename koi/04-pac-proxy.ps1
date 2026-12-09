<#
  NETWORK PROXY (PAC) - route marketplace traffic through the Koi gateway.

  Docs ref: "PAC File Integration" -> Method 3 (Manual Setup) + "Establishing Trust"
  -> Method 2 (Koi-provided Root CA). In the AES portal set
  Settings -> Advanced Settings -> Network integration (Proxy) = "Self deployed".

  There is no proxy server to build in this lab: the PAC file sends ONLY marketplace
  domains (VS Code Marketplace, Open VSX, Cursor, Chrome Web Store, ...) straight to
  Koi's hosted proxy (<sub>.gateway.koi.security, TCP 8090-8100). Everything else
  stays DIRECT. The lab security group already allows all egress.

  WHAT IT DOES
    1. Imports the Koi Root CA into LocalMachine\Root (trust for Koi's TLS interception).
    2. Sets the PAC URL for the current user (HKCU AutoConfigURL - same value the
       Settings -> Proxy -> "Use setup script" UI writes) and tells WinINet to reload.
    3. Saves the previous PAC value so -Remove can put it back.

  PREREQUISITES
    - Run elevated (cert import needs admin). Run it as the user you RDP in as, because
      the PAC setting is per user.
    - From the AES portal (Network Integration): the PAC file URL, and the Koi Root CA
      saved as koi\artifacts\koi-root-ca.crt (any .crt/.cer/.pem name works).
    - Leave the Koi script package's own network-config deployment OFF (test case 10),
      otherwise it and this script will both manage the PAC setting.

  AFTER RUNNING
    Fully restart VS Code / Cursor / Chrome / Edge so they pick up the new proxy
    settings, then run 06-validate-routing.ps1.

  USAGE
    ./04-pac-proxy.ps1 -PacUrl "https://assets.koi.security/pac/<id>.pac"
    ./04-pac-proxy.ps1 -Remove          # restore previous PAC + remove the Koi CA
#>
[CmdletBinding()]
param(
  [string]$PacUrl     = $env:KOI_PAC_URL,
  [string]$RootCaPath = "",
  [switch]$Remove
)

$ErrorActionPreference = "Stop"
$here      = Split-Path -Parent $MyInvocation.MyCommand.Path
$inetKey   = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings"
$backupKey = "HKCU:\Software\KoiLab"

if (-not (([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
         ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator))) {
  throw "Run this elevated (Administrator)."
}

# --- Locate the Koi Root CA file -------------------------------------------------
if (-not $RootCaPath) {
  $found = Get-ChildItem -Path (Join-Path $here "artifacts") -File -ErrorAction SilentlyContinue |
           Where-Object { $_.Extension -in ".crt", ".cer", ".pem" } |
           Sort-Object { $_.Name -notlike "koi-root-ca*" } | Select-Object -First 1
  if ($found) { $RootCaPath = $found.FullName }
}

# --- Tell WinINet (browsers, Electron apps) the proxy settings changed -------------
if (-not ("KoiLab.WinInet" -as [type])) {
  Add-Type -Namespace KoiLab -Name WinInet -MemberDefinition @'
[DllImport("wininet.dll", SetLastError = true)]
public static extern bool InternetSetOption(IntPtr hInternet, int dwOption, IntPtr lpBuffer, int dwBufferLength);
'@
}
function Update-ProxySettings {
  [void][KoiLab.WinInet]::InternetSetOption([IntPtr]::Zero, 39, [IntPtr]::Zero, 0) # SETTINGS_CHANGED
  [void][KoiLab.WinInet]::InternetSetOption([IntPtr]::Zero, 37, [IntPtr]::Zero, 0) # REFRESH
}

# =================================================================================
if ($Remove) {
  Write-Host "Removing Koi PAC configuration ..." -ForegroundColor Cyan
  $prev = (Get-ItemProperty -Path $backupKey -Name PrevAutoConfigURL -ErrorAction SilentlyContinue).PrevAutoConfigURL
  if ($prev) {
    Set-ItemProperty -Path $inetKey -Name AutoConfigURL -Value $prev
    Write-Host "  restored previous PAC URL: $prev"
  } else {
    Remove-ItemProperty -Path $inetKey -Name AutoConfigURL -ErrorAction SilentlyContinue
    Write-Host "  removed AutoConfigURL (there was no previous value)"
  }
  Remove-Item -Path $backupKey -Recurse -ErrorAction SilentlyContinue
  Update-ProxySettings

  if ($RootCaPath -and (Test-Path $RootCaPath)) {
    $thumb = (New-Object Security.Cryptography.X509Certificates.X509Certificate2($RootCaPath)).Thumbprint
    $c = Get-ChildItem Cert:\LocalMachine\Root | Where-Object Thumbprint -eq $thumb
    if ($c) { $c | Remove-Item; Write-Host "  removed Koi Root CA ($thumb) from LocalMachine\Root" }
  } else {
    Write-Warning "Root CA file not found, so the CA was not removed from LocalMachine\Root. Remove it by hand if needed."
  }
  Write-Host "Done. Restart VS Code / browsers." -ForegroundColor Green
  return
}

# =================================================================================
if (-not $PacUrl) {
  throw "Pass -PacUrl (or set KOI_PAC_URL). Copy it from the AES portal -> Network Integration."
}
if (-not $RootCaPath -or -not (Test-Path $RootCaPath)) {
  throw "Koi Root CA not found. Download it from the AES portal and save it as koi\artifacts\koi-root-ca.crt (or pass -RootCaPath)."
}

# 1. Trust ------------------------------------------------------------------------
$ca = New-Object Security.Cryptography.X509Certificates.X509Certificate2($RootCaPath)
Write-Host "Koi Root CA" -ForegroundColor Cyan
Write-Host "  subject    : $($ca.Subject)"
Write-Host "  thumbprint : $($ca.Thumbprint)"
Write-Host "  expires    : $($ca.NotAfter)"
if (Get-ChildItem Cert:\LocalMachine\Root | Where-Object Thumbprint -eq $ca.Thumbprint) {
  Write-Host "  already trusted in LocalMachine\Root" -ForegroundColor Green
} else {
  Import-Certificate -FilePath $RootCaPath -CertStoreLocation Cert:\LocalMachine\Root | Out-Null
  Write-Host "  imported into LocalMachine\Root" -ForegroundColor Green
}

# 2. Route ------------------------------------------------------------------------
$current = (Get-ItemProperty -Path $inetKey -Name AutoConfigURL -ErrorAction SilentlyContinue).AutoConfigURL
if ($current -and $current -ne $PacUrl -and -not (Test-Path $backupKey)) {
  New-Item -Path $backupKey -Force | Out-Null
  Set-ItemProperty -Path $backupKey -Name PrevAutoConfigURL -Value $current
  Write-Host "Saved previous PAC URL for rollback: $current" -ForegroundColor DarkYellow
}
Set-ItemProperty -Path $inetKey -Name AutoConfigURL -Value $PacUrl
Update-ProxySettings
Write-Host "PAC URL set for $env:USERNAME" -ForegroundColor Cyan
Write-Host "  $PacUrl"

# 3. Quick check that the PAC file can be fetched ---------------------------------
try {
  [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
  $pac = (New-Object Net.WebClient).DownloadString($PacUrl)
  if ($pac -match "FindProxyForURL") {
    Write-Host "  PAC file downloaded OK ($($pac.Length) bytes)" -ForegroundColor Green
  } else {
    Write-Warning "Downloaded the PAC URL, but it does not look like a PAC file (no FindProxyForURL)."
  }
} catch {
  Write-Warning "Could not download the PAC file: $($_.Exception.Message)"
}

Write-Host "`nNext: FULLY restart VS Code / Cursor / Chrome / Edge, then run .\06-validate-routing.ps1" -ForegroundColor Yellow

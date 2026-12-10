<#
  VALIDATE - prove marketplace and npm traffic actually goes through Koi.

  Prints a PASS / FAIL / INFO table you can screenshot for the POV. Run it:
    - BEFORE 05-registry-config.ps1 to show the gap: PAC is active, but npm still goes
      direct (test case 18).
    - AFTER 04 + 05 for the full picture (test cases 15-17).

  CHECKS
    PAC file
      1. A PAC URL is set for this user
      2. The PAC file downloads and is valid
      3. The PAC sends marketplace.visualstudio.com to the Koi gateway
         (evaluated by Windows' own PAC engine, WinHttpGetProxyForUrl)
      4. Apps using the system proxy get the same answer
      5. The PAC sends registry.npmjs.org DIRECT (PAC does not cover npm)
    Koi gateway + trust
      6. The Koi gateway host:port is reachable
      7. The Koi Root CA is trusted in LocalMachine\Root
      8. Direct TLS to the marketplace: who issued the certificate (baseline)
      9. TLS through Koi: certificate chains to the Koi Root CA (interception works)
     10. https://marketplace.visualstudio.com/koi shows the Koi page
    Package registry
     11. npm registry points at Koi
     12. pip index-url points at Koi
     13. -AllowedPackage installs, and npm's own request log shows it came from Koi
     14. -BlockedPackage is refused by Koi (npm 403 "blocked by organizational policy")
     15. -AllowedPipPackage installs from the Koi index
     16. -BlockedPipPackage is refused by Koi (pip: "from versions: none")

  USAGE
    ./06-validate-routing.ps1
    ./06-validate-routing.ps1 -AllowedPackage is-number -BlockedPackage left-pad
    ./06-validate-routing.ps1 -AllowedPackage is-number -BlockedPackage lodash `
                              -AllowedPipPackage six -BlockedPipPackage wheel
#>
[CmdletBinding()]
param(
  [string]$PacUrl         = "",
  [string]$RootCaPath     = "",
  [string]$MarketplaceUrl = "https://marketplace.visualstudio.com/koi",
  [string]$AllowedPackage = "",
  [string]$BlockedPackage = "",
  [string]$AllowedPipPackage = "",
  [string]$BlockedPipPackage = ""
)

$ErrorActionPreference = "Continue"
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$env:Path = [Environment]::GetEnvironmentVariable("Path", "Machine") + ";" +
            [Environment]::GetEnvironmentVariable("Path", "User")
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$ts  = Get-Date -Format "yyyyMMdd-HHmmss"
$log = Join-Path $here "validate-$ts.transcript.log"
Start-Transcript -Path $log -Force | Out-Null

$results = New-Object System.Collections.Generic.List[object]
function Add-Result([string]$Id, [string]$Check, [string]$Status, [string]$Detail) {
  $results.Add([pscustomobject]@{ "#" = $Id; Check = $Check; Result = $Status; Detail = $Detail })
  $color = @{ PASS = "Green"; FAIL = "Red"; WARN = "Yellow"; INFO = "Cyan"; SKIP = "DarkGray" }[$Status]
  Write-Host ("[{0,-4}] {1,-3} {2}" -f $Status, $Id, $Check) -ForegroundColor $color
  if ($Detail) { Write-Host "            $Detail" -ForegroundColor DarkGray }
}

# --- Windows' PAC engine: which proxy would WinHTTP use for a URL? ----------------
if (-not ("KoiLab.Pac" -as [type])) {
Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
namespace KoiLab {
  public static class Pac {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct AUTOPROXY_OPTIONS {
      public int dwFlags; public int dwAutoDetectFlags; public string lpszAutoConfigUrl;
      public IntPtr lpvReserved; public int dwReserved; public bool fAutoLogonIfChallenged;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct PROXY_INFO { public int dwAccessType; public IntPtr lpszProxy; public IntPtr lpszProxyBypass; }

    [DllImport("winhttp.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr WinHttpOpen(string agent, int accessType, string proxy, string bypass, int flags);
    [DllImport("winhttp.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool WinHttpGetProxyForUrl(IntPtr session, string url, ref AUTOPROXY_OPTIONS opts, out PROXY_INFO info);
    [DllImport("winhttp.dll")] static extern bool WinHttpCloseHandle(IntPtr h);
    [DllImport("kernel32.dll")] static extern IntPtr GlobalFree(IntPtr p);

    // Returns "host:port" of the proxy the PAC picks for url, or "DIRECT".
    public static string Resolve(string pacUrl, string url) {
      IntPtr s = WinHttpOpen("koi-lab-validate", 1, null, null, 0);
      if (s == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error());
      try {
        AUTOPROXY_OPTIONS o = new AUTOPROXY_OPTIONS();
        o.dwFlags = 2;  // WINHTTP_AUTOPROXY_CONFIG_URL
        o.lpszAutoConfigUrl = pacUrl;
        PROXY_INFO i;
        if (!WinHttpGetProxyForUrl(s, url, ref o, out i)) throw new Win32Exception(Marshal.GetLastWin32Error());
        string p = i.lpszProxy == IntPtr.Zero ? null : Marshal.PtrToStringUni(i.lpszProxy);
        if (i.lpszProxy != IntPtr.Zero) GlobalFree(i.lpszProxy);
        if (i.lpszProxyBypass != IntPtr.Zero) GlobalFree(i.lpszProxyBypass);
        if (i.dwAccessType != 3 || string.IsNullOrEmpty(p)) return "DIRECT";
        return p.Split(new char[] { ';', ' ' }, StringSplitOptions.RemoveEmptyEntries)[0];
      } finally { WinHttpCloseHandle(s); }
    }
  }
}
'@
}

# --- HTTPS probe: status, body, and the TLS certificate the client was shown -------
function Invoke-Probe([string]$Url, [string]$Proxy) {
  $r = [ordered]@{ Status = $null; Body = ""; Issuer = $null; RootThumb = $null; RootSubject = $null; Error = $null }
  $req = [Net.HttpWebRequest]::Create($Url)
  $req.Timeout = 20000; $req.KeepAlive = $false; $req.AllowAutoRedirect = $true
  $req.UserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) koi-lab-validate"
  if ($Proxy) { $req.Proxy = New-Object Net.WebProxy("http://$Proxy") } else { $req.Proxy = $null }
  $resp = $null
  try { $resp = $req.GetResponse() }
  catch {
    $e = $_.Exception
    while ($e -and -not ($e -is [Net.WebException])) { $e = $e.InnerException }
    if ($e) { $resp = $e.Response; $r.Error = "$($e.Status): $($e.Message)" } else { $r.Error = $_.Exception.Message }
  }
  if ($resp) {
    $r.Status = [int]$resp.StatusCode
    try { $r.Body = (New-Object IO.StreamReader($resp.GetResponseStream())).ReadToEnd() } catch {}
    $resp.Close()
  }
  $cert = $req.ServicePoint.Certificate
  if ($cert) {
    $c2 = New-Object Security.Cryptography.X509Certificates.X509Certificate2($cert)
    $r.Issuer = $c2.Issuer
    $chain = New-Object Security.Cryptography.X509Certificates.X509Chain
    $chain.ChainPolicy.RevocationMode = "NoCheck"
    [void]$chain.Build($c2)
    $root = $chain.ChainElements[$chain.ChainElements.Count - 1].Certificate
    $r.RootThumb = $root.Thumbprint; $r.RootSubject = $root.Subject
  }
  [pscustomobject]$r
}

function Short([string]$dn) { if ($dn -match "CN=([^,]+)") { $Matches[1] } else { $dn } }
function Test-Tcp([string]$HostName, [int]$Port) {
  $c = New-Object Net.Sockets.TcpClient
  try { $ok = $c.ConnectAsync($HostName, $Port).Wait(5000); $ok -and $c.Connected } catch { $false } finally { $c.Close() }
}

Write-Host "`nKoi routing validation - $env:COMPUTERNAME / $env:USERNAME - $(Get-Date)`n" -ForegroundColor White

# =================================================================================
# PAC file
# =================================================================================
$inetKey = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings"
$userPac = (Get-ItemProperty -Path $inetKey -Name AutoConfigURL -ErrorAction SilentlyContinue).AutoConfigURL
if (-not $PacUrl) { $PacUrl = $userPac }
if (-not $PacUrl) { $PacUrl = $env:KOI_PAC_URL }

if ($userPac) { Add-Result "1" "PAC URL set for this user" "PASS" $userPac }
else          { Add-Result "1" "PAC URL set for this user" "FAIL" "No AutoConfigURL in HKCU. Run 04-pac-proxy.ps1." }

$gateway = $null
if ($PacUrl) {
  try {
    $pacText = (New-Object Net.WebClient).DownloadString($PacUrl)
    if ($pacText -match "FindProxyForURL") { Add-Result "2" "PAC file downloads and is valid" "PASS" "$($pacText.Length) bytes" }
    else { Add-Result "2" "PAC file downloads and is valid" "FAIL" "Downloaded, but there is no FindProxyForURL in it" }
  } catch { Add-Result "2" "PAC file downloads and is valid" "FAIL" $_.Exception.Message }

  try {
    $mkt = [KoiLab.Pac]::Resolve($PacUrl, "https://marketplace.visualstudio.com/")
    if ($mkt -ne "DIRECT" -and $mkt -match "koi") { $gateway = $mkt; Add-Result "3" "PAC: marketplace.visualstudio.com -> Koi" "PASS" "PROXY $mkt" }
    else { Add-Result "3" "PAC: marketplace.visualstudio.com -> Koi" "FAIL" "PAC returned $mkt" }
  } catch { Add-Result "3" "PAC: marketplace.visualstudio.com -> Koi" "FAIL" "WinHTTP PAC evaluation failed: $($_.Exception.Message)" }

  try {
    $sys = [Net.WebRequest]::GetSystemWebProxy().GetProxy([Uri]"https://marketplace.visualstudio.com/")
    if ($sys.Host -match "koi") { Add-Result "4" "System proxy (what apps see) -> Koi" "PASS" "$($sys.Host):$($sys.Port)" }
    else { Add-Result "4" "System proxy (what apps see) -> Koi" "FAIL" "System proxy returned $sys. Is the PAC set for THIS user? Restart apps after 04." }
  } catch { Add-Result "4" "System proxy (what apps see) -> Koi" "WARN" $_.Exception.Message }

  try {
    $npmRoute = [KoiLab.Pac]::Resolve($PacUrl, "https://registry.npmjs.org/")
    Add-Result "5" "PAC: registry.npmjs.org (npm is not covered by PAC)" "INFO" "PAC returned $npmRoute - npm needs its own registry config (05)"
  } catch { Add-Result "5" "PAC: registry.npmjs.org" "WARN" $_.Exception.Message }
} else {
  foreach ($i in 2..5) { Add-Result "$i" "PAC checks" "SKIP" "No PAC URL" }
}

# =================================================================================
# Koi gateway + trust
# =================================================================================
if ($gateway) {
  $gwHost, $gwPort = $gateway -split ":"
  if (-not $gwPort) { $gwPort = 80 }
  if (Test-Tcp $gwHost ([int]$gwPort)) { Add-Result "6" "Koi gateway reachable" "PASS" "${gwHost}:$gwPort" }
  else { Add-Result "6" "Koi gateway reachable" "FAIL" "Cannot connect to ${gwHost}:$gwPort. Check egress to TCP 8090-8100." }
} else { Add-Result "6" "Koi gateway reachable" "SKIP" "No gateway from PAC" }

if (-not $RootCaPath) {
  $f = Get-ChildItem -Path (Join-Path $here "artifacts") -File -ErrorAction SilentlyContinue |
       Where-Object { $_.Extension -in ".crt", ".cer", ".pem" } |
       Sort-Object { $_.Name -notlike "koi-root-ca*" } | Select-Object -First 1
  if ($f) { $RootCaPath = $f.FullName }
}
$koiThumb = $null
if ($RootCaPath -and (Test-Path $RootCaPath)) {
  $koiCa = New-Object Security.Cryptography.X509Certificates.X509Certificate2($RootCaPath)
  $koiThumb = $koiCa.Thumbprint
  if (Get-ChildItem Cert:\LocalMachine\Root | Where-Object Thumbprint -eq $koiThumb) {
    Add-Result "7" "Koi Root CA trusted (LocalMachine\Root)" "PASS" "$(Short $koiCa.Subject) [$koiThumb]"
  } else { Add-Result "7" "Koi Root CA trusted (LocalMachine\Root)" "FAIL" "Not in the store. Run 04-pac-proxy.ps1." }
} else { Add-Result "7" "Koi Root CA trusted" "WARN" "No CA file in koi\artifacts - cannot check by thumbprint" }

$direct = Invoke-Probe $MarketplaceUrl $null
if ($direct.Issuer) { Add-Result "8" "Direct (no proxy): marketplace cert issuer" "INFO" "$(Short $direct.Issuer)  <- the real Microsoft certificate" }
else { Add-Result "8" "Direct (no proxy): marketplace cert issuer" "WARN" $direct.Error }

if ($gateway) {
  $via = Invoke-Probe $MarketplaceUrl $gateway
  if (-not $via.Issuer) {
    Add-Result "9" "Via Koi: TLS intercepted by Koi" "FAIL" "No TLS handshake through the proxy. $($via.Error)"
  } elseif ($koiThumb -and $via.RootThumb -eq $koiThumb) {
    Add-Result "9" "Via Koi: TLS intercepted by Koi" "PASS" "issuer $(Short $via.Issuer) -> root $(Short $via.RootSubject)"
  } elseif ($via.Error -match "Trust") {
    Add-Result "9" "Via Koi: TLS intercepted by Koi" "FAIL" "Koi presented $(Short $via.Issuer) but it is NOT trusted - import the Koi Root CA (04)"
  } elseif ($via.Issuer -ne $direct.Issuer) {
    Add-Result "9" "Via Koi: TLS intercepted by Koi" "PASS" "issuer changed: $(Short $direct.Issuer) -> $(Short $via.Issuer)"
  } else {
    Add-Result "9" "Via Koi: TLS intercepted by Koi" "FAIL" "Same issuer as direct ($(Short $via.Issuer)) - traffic is not being intercepted"
  }

  if ($via.Status -eq 200 -and $via.Body -match "koi") { Add-Result "10" "$MarketplaceUrl shows the Koi page" "PASS" "HTTP 200, Koi page returned" }
  else { Add-Result "10" "$MarketplaceUrl shows the Koi page" "FAIL" "HTTP $($via.Status) $($via.Error)" }
} else {
  Add-Result "9"  "Via Koi: TLS intercepted by Koi" "SKIP" "No gateway from PAC"
  Add-Result "10" "Koi page" "SKIP" "No gateway from PAC"
}

# =================================================================================
# Package registry
# =================================================================================
$hasNpm = [bool](Get-Command npm -ErrorAction SilentlyContinue)
$npmReg = $null
if ($hasNpm) {
  $npmReg = (cmd /c "npm config get registry 2>&1" | Select-Object -Last 1).Trim()
  if ($npmReg -match "koi-npmjs-") { Add-Result "11" "npm registry -> Koi" "WARN" "$npmReg - generic host: traffic is logged but block policies did NOT apply in the lab. Re-run 05 (reads the tenant _custom_registry URL from the Koi agent)." }
  elseif ($npmReg -match "koi") { Add-Result "11" "npm registry -> Koi" "PASS" $npmReg }
  else { Add-Result "11" "npm registry -> Koi" "FAIL" "$npmReg - npm BYPASSES Koi, even with the PAC active. Run 05-registry-config.ps1." }
} else { Add-Result "11" "npm registry -> Koi" "SKIP" "npm not installed" }

if (Get-Command python -ErrorAction SilentlyContinue) {
  $pipIdx = (cmd /c "python -m pip config get global.index-url 2>&1" | Select-Object -Last 1)
  if ($LASTEXITCODE -eq 0 -and $pipIdx -match "koi") { Add-Result "12" "pip index-url -> Koi" "PASS" $pipIdx.Trim() }
  else { Add-Result "12" "pip index-url -> Koi" "FAIL" "Not set (default pypi.org) - run 05-registry-config.ps1" }
} else { Add-Result "12" "pip index-url -> Koi" "SKIP" "python not installed" }

function Invoke-NpmInstall([string]$Pkg) {
  # Fresh project + private cache, so nothing is served from an earlier install.
  # --loglevel http prints every request npm makes ("npm http fetch GET 200 <url>").
  # That is the real proof of where packages came from. package-lock.json is NOT:
  # npm records the upstream registry.npmjs.org tarball URL there even when it
  # downloaded through the Koi registry.
  $dir = Join-Path $env:TEMP ("koi-npm-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
  New-Item -ItemType Directory -Path $dir | Out-Null
  Push-Location $dir
  cmd /c "npm init -y 2>&1" | Out-Null
  $out = cmd /c "npm install $Pkg --prefer-online --no-audit --no-fund --loglevel http --cache `"$dir\.cache`" 2>&1"
  $code = $LASTEXITCODE
  Pop-Location
  Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue

  $name = ($Pkg -replace "(?<=.)@.*$", "")
  $fetches = @(foreach ($line in $out) {
    if ("$line" -match "http fetch GET (\d{3}) (\S+)") { [pscustomobject]@{ Status = [int]$Matches[1]; Url = $Matches[2] } }
  })
  # The package's own metadata request (".../<name>"), else any request mentioning it.
  $pkgFetch = $fetches | Where-Object { $_.Url -match ("/" + [regex]::Escape($name.Replace("/", "%2f")) + "$") -or $_.Url -match ("/" + [regex]::Escape($name) + "$") } | Select-Object -First 1
  if (-not $pkgFetch) { $pkgFetch = $fetches | Where-Object { $_.Url -match [regex]::Escape(($name -split "/")[-1]) } | Select-Object -First 1 }
  $errLines = (($out | Where-Object { "$_" -match "ERR" } | Select-Object -First 4) -join " | ")
  $policy = $null
  foreach ($line in $out) { if ("$line" -match "POLICY:\s*(.+)$") { $policy = $Matches[1].Trim(); break } }
  [pscustomobject]@{
    ExitCode = $code; ErrLines = $errLines; Policy = $policy
    KoiBlock = [bool](($out -join "`n") -match "blocked by organizational policy")
    Url = $(if ($pkgFetch) { $pkgFetch.Url } else { "" })
    Status = $(if ($pkgFetch) { $pkgFetch.Status } else { $null })
    ViaKoi = [bool]($pkgFetch -and $pkgFetch.Url -match "koi")
  }
}

if ($AllowedPackage -and $hasNpm) {
  Write-Host "`n  npm install $AllowedPackage (expect: allowed) ..." -ForegroundColor DarkGray
  $a = Invoke-NpmInstall $AllowedPackage
  $t = "npm install $AllowedPackage (allowed) via Koi"
  if ($a.ExitCode -eq 0 -and $a.ViaKoi) { Add-Result "13" $t "PASS" "GET $($a.Status) $($a.Url)" }
  elseif ($a.ExitCode -eq 0)            { Add-Result "13" $t "FAIL" "Installed, but npm fetched it from $($a.Url) - not Koi" }
  else                                  { Add-Result "13" $t "FAIL" "Install failed (exit $($a.ExitCode)) GET $($a.Status) $($a.Url): $($a.ErrLines)" }
} elseif ($AllowedPackage) { Add-Result "13" "npm allowed package" "SKIP" "npm not installed" }

if ($BlockedPackage -and $hasNpm) {
  Write-Host "`n  npm install $BlockedPackage (expect: BLOCKED by Koi policy) ..." -ForegroundColor DarkGray
  $b = Invoke-NpmInstall $BlockedPackage
  $t = "npm install $BlockedPackage refused by Koi"
  if ($b.ExitCode -ne 0 -and $b.ViaKoi -and $b.KoiBlock) { Add-Result "14" $t "PASS" "GET $($b.Status) - Koi: 'Installation blocked by organizational policy' (policy: $($b.Policy))" }
  elseif ($b.ExitCode -ne 0 -and $b.ViaKoi) { Add-Result "14" $t "PASS" "GET $($b.Status) $($b.Url) | $($b.ErrLines)" }
  elseif ($b.ExitCode -ne 0)            { Add-Result "14" $t "WARN" "Install failed, but not via Koi ($($b.Url)), so Koi did not block it: $($b.ErrLines)" }
  elseif ($b.ViaKoi -and $b.Url -match "koi-npmjs-") { Add-Result "14" $t "FAIL" "Koi SERVED it via the generic host ($($b.Url)), which does not enforce policy. Re-run 05 to switch to the tenant _custom_registry URL." }
  elseif ($b.ViaKoi)                    { Add-Result "14" $t "FAIL" "Koi SERVED it (GET $($b.Status) $($b.Url)) - routing works, the policy did not block. Check: item type = Code packages, action = Block, scope = all endpoints (or use the global block list)." }
  else                                  { Add-Result "14" $t "FAIL" "Installed from $($b.Url) - not via Koi; check the npm registry config" }
} elseif ($BlockedPackage) { Add-Result "14" "npm blocked package" "SKIP" "npm not installed" }

function Invoke-PipInstall([string]$Pkg) {
  # Throwaway target folder and no cache, so the Koi index is always consulted.
  $dir = Join-Path $env:TEMP ("koi-pip-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
  $out = cmd /c "python -m pip install --no-cache-dir --disable-pip-version-check --target `"$dir`" $Pkg 2>&1"
  $code = $LASTEXITCODE
  Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue
  $index = ""
  foreach ($line in $out) { if ("$line" -match "Looking in indexes:\s*(\S+)") { $index = $Matches[1]; break } }
  $text = $out -join "`n"
  [pscustomobject]@{
    ExitCode = $code; Index = $index; ViaKoi = [bool]($index -match "koi")
    # Koi blocks PyPI packages by hiding them from the index, so pip sees no versions.
    Hidden   = [bool]($text -match "from versions: none|No matching distribution|403")
    ErrLines = (($out | Where-Object { "$_" -match "ERROR" } | Select-Object -First 2) -join " | ")
  }
}

$hasPy = [bool](Get-Command python -ErrorAction SilentlyContinue)
if ($AllowedPipPackage -and $hasPy) {
  Write-Host "`n  pip install $AllowedPipPackage (expect: allowed) ..." -ForegroundColor DarkGray
  $pa = Invoke-PipInstall $AllowedPipPackage
  $t = "pip install $AllowedPipPackage (allowed) via Koi"
  if ($pa.ExitCode -eq 0 -and $pa.ViaKoi) { Add-Result "15" $t "PASS" "index: $($pa.Index)" }
  elseif ($pa.ExitCode -eq 0)             { Add-Result "15" $t "FAIL" "Installed, but the index was $($pa.Index) - not Koi" }
  else                                    { Add-Result "15" $t "FAIL" "Install failed (exit $($pa.ExitCode)): $($pa.ErrLines)" }
} elseif ($AllowedPipPackage) { Add-Result "15" "pip allowed package" "SKIP" "python not installed" }

if ($BlockedPipPackage -and $hasPy) {
  Write-Host "`n  pip install $BlockedPipPackage (expect: BLOCKED by Koi policy) ..." -ForegroundColor DarkGray
  $pb = Invoke-PipInstall $BlockedPipPackage
  $t = "pip install $BlockedPipPackage refused by Koi"
  if ($pb.ExitCode -ne 0 -and $pb.ViaKoi -and $pb.Hidden) { Add-Result "16" $t "PASS" "Koi index returned no versions: $($pb.ErrLines)" }
  elseif ($pb.ExitCode -ne 0 -and $pb.ViaKoi) { Add-Result "16" $t "WARN" "Failed via Koi, but not with the expected 'no versions' error: $($pb.ErrLines)" }
  elseif ($pb.ExitCode -ne 0)                 { Add-Result "16" $t "WARN" "Failed, but the index was $($pb.Index) - not Koi: $($pb.ErrLines)" }
  elseif ($pb.ViaKoi)                         { Add-Result "16" $t "FAIL" "Koi SERVED it ($($pb.Index)) - check the policy (item type = Code packages, action = Block) or the global block list" }
  else                                        { Add-Result "16" $t "FAIL" "Installed from $($pb.Index) - not via Koi; run 05-registry-config.ps1" }
} elseif ($BlockedPipPackage) { Add-Result "16" "pip blocked package" "SKIP" "python not installed" }

# =================================================================================
Write-Host ""
$results | Format-Table -AutoSize -Wrap | Out-String -Width 220 | Write-Host
$fails = @($results | Where-Object Result -eq "FAIL").Count
if ($fails) { Write-Host "$fails check(s) FAILED. Transcript: $log" -ForegroundColor Red }
else        { Write-Host "All checks passed. Transcript: $log" -ForegroundColor Green }
Stop-Transcript | Out-Null
exit $fails

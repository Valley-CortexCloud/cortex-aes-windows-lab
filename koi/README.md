# Deploying Koi / Cortex AES on the lab box

Three ways to run the Koi script package on Windows. For a POV where the goal is
to *understand* the product, run them in this order.

> You supply the artifacts. `Koi.msi` and `mdm.ps1` come from your AES deployment
> portal (**Settings → Deployment**) with your `customer_id` / `customer_slug`.
> Put them in [`artifacts/`](./artifacts) (gitignored).

> **What the portal MSI actually is (verified in the lab).** Choosing **Persistent Koi
> script package** in the portal gives you an MSI whose product is the **Cortex XDR
> agent** (e.g. `ProductName = Cortex XDR 9.4.0.498`), not a standalone "KoiService".
> The agent runs the Koi script package itself:
> - **No `INTERVAL` property.** The cadence is hourly, set on the Cortex side (support
>   exception rule or Palo Alto support). `02-install-service.ps1 -IntervalMinutes` does
>   not apply to this MSI.
> - **The first run happens one interval after install** (installed 19:54, first run
>   20:54). Nothing shows in the console for the first hour.
> - **No `KoiService.exe` / `KoiService.log`.** Look in `C:\ProgramData\Koi\` for
>   `settings.json` (tenant config), `discovery_delta_state.json` (what was sent),
>   `file_index.db` and `agent_*` (AIDR hooks). Their timestamps show when it last ran.
> - **To scan right now**, download the non-persistent **Koi script package** (`mdm.ps1`)
>   and run `01-run-script-manual.ps1`. `cytool checkin` (in
>   `C:\Program Files\Palo Alto Networks\Traps`) syncs the agent but is not confirmed
>   to start a scan.

## What actually runs

The payload is a **Python script package** wrapped in a **PowerShell wrapper** on
Windows. The wrapper handles UAC/admin, downloads a signed **WinPython** portable
runtime, and runs the Python. Each run:

1. **Discovery** — enumerates every local user profile for IDE/browser extensions,
   MCP server configs, and AI tools, with versions.
2. **Risk scoring** — the AES engine scores what it found (reputation, exploitability,
   intent, privilege).
3. **Remediation** (only when you’ve set policy) — deletes prohibited extension files,
   cleans registry, and deploys block policies to stop reinstalls.

Network-config deployment (PAC file + hosts-file grouping) is **off by default** and
only runs if you explicitly enable it.

## The three methods

| | **1. Agentless (manual / scheduled)** | **2. Installed (Windows Service)** | **3. AES agent (persistent)** |
|---|---|---|---|
| What it is | Run `mdm.ps1` yourself or via a scheduler | `KoiService` installed from `Koi.msi`, self-schedules | Persistent Cortex binary, self-schedules, content-managed |
| Scheduler | You / MDM / a scheduled task | The service (default hourly) | The agent (default hourly) |
| Install effort | None (just run it) | One `msiexec` | One-time deploy |
| Updates | Manual re-download **or** auto wrapper | Follows script-package mode (managed/manual) | Fully managed by Palo Alto content releases |
| Visibility while learning | **Highest** — you see each run | Medium — check `KoiService.log` | Lowest — it just works |
| Best for | Understanding behaviour | Prod-like single-box without MDM | Real fleet / ADP production |
| Lab script | `01-run-script-manual.ps1`, `03-scheduled-task.ps1` | `02-install-service.ps1` | n/a in this lab (needs Cortex content infra) |

**Recommended lab path:** `01` (watch one manual run) → `03` (prove the scheduled
cadence) → `02` (production-like service). Save method 3 for the ADP production design
conversation — it leans on the broader Cortex content pipeline rather than a single VM.

## Prerequisites (Windows)

- **Administrator** — the wrapper manages UAC and needs admin to discover all
  profiles and to remediate. (Full Disk Access / PPPC is a *macOS* concept; on
  Windows it’s just admin + UAC.)
- **Outbound HTTPS** — first run pulls the signed WinPython runtime (and, in managed
  update mode, the latest signed script). The lab’s security group already allows egress.

## Run it

```powershell
# Method 1 - manual single run (max visibility)
./01-run-script-manual.ps1 -CustomerId "<id>" -CustomerSlug "<slug>"

# Method 1b - scheduled cadence (simulate an MDM), every 15 min for fast feedback
./03-scheduled-task.ps1 -IntervalMinutes 15

# Method 2 - install the Windows Service (prod-like). INTERVAL in MINUTES, 5 = fast lab loop
./02-install-service.ps1 -CustomerId "<id>" -CustomerSlug "<slug>" -IntervalMinutes 5
```

## Network integration: PAC proxy + package registry

The methods above cover **discovery and remediation** on the endpoint. These scripts
add the **network** side: install-time traffic goes through Koi's gateway so Koi can
inspect it and block it inline.

| Script | Routes | How | Trust |
|---|---|---|---|
| `04-pac-proxy.ps1` (admin) | Extension marketplaces (VS Code, Open VSX, Cursor, Chrome Web Store) | PAC file sends those domains to `<sub>.gateway.koi.security:8090-8100`; everything else stays DIRECT | **Koi Root CA** imported into `LocalMachine\Root` |
| `05-registry-config.ps1` (logged-on user) | npm + pip | Points `npm config registry` at your **tenant URL** (`<sub>.gateway.koi.security/_custom_registry/npm/<id>/`, read automatically from the Koi agent) and `pip global.index-url` at `koi-pypi-<sub>` | None needed (publicly trusted certificate) |
| `06-validate-routing.ps1` | — | Runs PASS/FAIL checks proving traffic goes through Koi, plus allowed and blocked installs for npm and pip | — |

**There is no proxy server to build.** Koi's gateway *is* the proxy. The EC2 box
reaches it directly; the security group already allows the egress.

**PAC files don't cover npm or pip.** Those CLIs ignore PAC files, which is why
the registry config (05) is a separate step. Running `06` between steps 04 and 05
shows this gap.

### Before you start (AES portal)

1. **Settings → Advanced Settings → Network integration (Proxy)** = **Self deployed**
   (the lab script deploys the PAC file, not the Koi script package).
2. **Network Integration** page: copy the **PAC file URL** and download the **Koi Root
   CA** to `koi\artifacts\koi-root-ca.crt` (gitignored).
3. Install the Koi agent first (the portal MSI), so `05` can read your tenant's registry
   URLs from `C:\ProgramData\Koi\settings.json`. Otherwise copy them from the portal.
4. Block one harmless **npm** package (e.g. `lodash`) and one harmless **PyPI** package
   (e.g. `wheel`), so the block demo gives the same result every time. Either:
   - add them to the **global block list** (simplest, no scoping to get wrong), or
   - create a policy with **Item type = Code packages** (only), **Action = Block** (not
     alert mode), and **no groups** in the scope (= all endpoints and registries).
     Rules match the exact package name.
5. Optionally block one **VS Code extension** too, for the extension-block test.

### Demo flow

```powershell
# 0. Baseline - nothing routed yet (most checks FAIL; that's the "before" picture)
./06-validate-routing.ps1

# 1. Proxy: Koi Root CA + PAC. Then FULLY restart VS Code / browsers.
./04-pac-proxy.ps1 -PacUrl "https://assets.koi.security/pac/<id>.pac"

# 2. Show the gap: marketplace checks PASS, npm checks FAIL (PAC doesn't cover npm)
./06-validate-routing.ps1 -AllowedPackage is-number -BlockedPackage lodash

# 3. Registry: point npm + pip at Koi (URLs read from the Koi agent's settings.json)
./05-registry-config.ps1

# 4. Everything green: allowed packages come from Koi, blocked ones are refused
./06-validate-routing.ps1 -AllowedPackage is-number -BlockedPackage lodash `
                          -AllowedPipPackage six -BlockedPipPackage wheel
```

### Use the tenant npm URL, not the generic host

The registry docs show `koi-npmjs-<sub>.gateway.koi.security`. In the lab, that host
**logged npm requests but never enforced policy** (Koi log: `Allowed`, Name = `-`).
The tenant URL from the Koi agent, `https://<sub>.gateway.koi.security/_custom_registry/npm/<id>/`,
enforced the same policy right away. For PyPI, the generic `koi-pypi-<sub>` host did
enforce. `05` handles this for you; `06` check 11 warns if npm is on the generic host.
Worth raising with Koi.

### What a block looks like

| Client | What the user sees |
|---|---|
| **npm** | `npm error code E403` ... `Installation blocked by organizational policy`, the policy name, and a **request approval** link |
| **pip** | `ERROR: Could not find a version that satisfies the requirement <pkg> (from versions: none)`. Koi hides blocked packages from the index |

The Koi log shows the request as **Blocked**, with Name and Item ID filled in.

### Blocking is install-time only

A block policy stops **new installs**. It does **not** remove packages already on the
endpoint, even when the policy's impact check lists that endpoint. Removing installed
packages is the separate **Code package remediation** (preview) feature: turn it on in
**Settings → Advanced**, then trigger it by hand from **Remediations → Open queue**. It
only covers **critical-risk** packages.

The Koi agent's endpoint inventory also skips **project** packages (anything listed in a
`package-lock.json`): `npm_lockfile_packages` is off by default in `settings.json`.
Global installs (`npm install -g`) and Python `site-packages` are collected.

### Rolling the registry config out to every developer

Developers never type the URL: it is set once in npm's config, and every `npm install`
uses it. Ways to set it at scale:

| Option | Covers | How |
|---|---|---|
| **Koi sets it** | Every endpoint with the agent | `settings.json` has `npm_use_koi_registry` / `pypi_use_koi_registry` (off by default). Ask Koi to turn them on, or look for the toggle in the portal |
| **MDM / GPO script** | Per user | `npm config set registry <url>` run as the logged-on user (what `05` does) |
| **Machine-wide npm config** | All users of that Node install | `npm config set registry <url> --global` |
| **Machine environment variable** | All users and npm-based tools | `NPM_CONFIG_REGISTRY=<url>` at machine level. Overrides `.npmrc` |
| **Upstream registry** | Orgs with Artifactory / Nexus | Point the internal registry at Koi, no endpoint change |

Then do the browser and VS Code UI checks in test cases 15–18 of
[`../use-cases/test-plan.md`](../use-cases/test-plan.md).

### Roll back

```powershell
./05-registry-config.ps1 -Remove   # npm/pip back to public registries
./04-pac-proxy.ps1 -Remove         # restore previous PAC + remove Koi Root CA
```

> The PAC setting is **per user** (HKCU, same as the Settings → Proxy UI). Run `04`
> as the user you RDP in as. A second lab user needs `04` and `05` run as them too.

## Updating (managed vs manual)

- **Managed/Automatic** — a lightweight wrapper fetches the latest signed script
  automatically; zero maintenance.
- **Manual** — re-download `mdm.ps1` from the portal and drop it in
  `C:\ProgramData\Koi\` (for the service) or `artifacts\` (for manual runs).

Re-running the MSI (`msiexec /i Koi.msi /qn`) updates the service in place.

## Debugging

**Cortex XDR agent (portal MSI)**
- `Get-ChildItem C:\ProgramData\Koi | Sort-Object LastWriteTime -Desc`: timestamps on
  `discovery_delta_state.json` / `settings.json` show the last run.
- `settings.json` shows which features are on for your tenant (e.g. `npm_discovery`,
  `npm_lockfile_packages`, `code_packages_remediate`) and your registry URLs
  (`known_koi_urls`).
- Remember the time zones: the box may be in UTC while the console shows local time.

**Standalone KoiService MSI (if you have one)**
- `C:\ProgramData\Koi\` exists and contains `KoiService.exe` + `mdm.ps1`.
- `sc.exe query KoiService` shows the service (or open `services.msc`).
- `C:\ProgramData\Koi\KoiService.log` appears once the service runs.
- Verbose MSI log: add `/l*v install.log` (method 2 script does this automatically).
- Manual runs write a full transcript next to the script (method 1).

## Tear down

```powershell
./uninstall.ps1              # remove service + scheduled task
./uninstall.ps1 -Rollback    # roll back deployed config first, then remove
```

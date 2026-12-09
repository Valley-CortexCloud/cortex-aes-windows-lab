<#
  06 - AI CODING AGENTS (for Runtime Agent Activity / AIDR).

  Koi's Runtime Agent Activity (AIDR) captures *coding agent* sessions via each
  agent's NATIVE HOOKS - every shell command, file access, and MCP tool call,
  correlated into the session that produced it.

  IMPORTANT: Claude DESKTOP (the chat app - not installed by this lab) is NOT a
  coding agent and generates NO AIDR activity. The supported agents are Cursor,
  Claude Code, Codex CLI, GitHub Copilot CLI, Kiro, Antigravity, and OpenCode (v2).

  This step installs Claude Code CLI, Gemini CLI, OpenCode v2 and Antigravity, so
  you can generate real agent sessions. Koi already deploys its enforcement hooks
  (for OpenCode, a plugin). See
  use-cases/aidr-runtime-activity.md for how to produce a session.
#>
$ErrorActionPreference = "Continue"

# Make sure npm (from step 01 / nodejs-lts) is on PATH for this session.
$env:Path = [System.Environment]::GetEnvironmentVariable("Path","Machine") + ";" +
            [System.Environment]::GetEnvironmentVariable("Path","User")

$haveWinget = [bool](Get-Command winget -ErrorAction SilentlyContinue)
function Try-Winget($id) {
  if (-not $haveWinget) { return $false }
  Write-Host "  winget install $id ..." -ForegroundColor DarkCyan
  try {
    winget install --id $id -e --silent --accept-package-agreements --accept-source-agreements --disable-interactivity 2>&1 | Out-Null
    return ($LASTEXITCODE -eq 0)
  } catch { return $false }
}

if (-not (Get-Command npm -ErrorAction SilentlyContinue)) {
  Write-Warning "npm not found - run 01-install-base.ps1 first (installs Node.js). Skipping coding agents."
  return
}

if (Get-Command claude -ErrorAction SilentlyContinue) {
  Write-Host "Claude Code CLI already installed - skipping." -ForegroundColor DarkGray
} else {
  Write-Host "Installing Claude Code CLI (npm -g @anthropic-ai/claude-code) ..." -ForegroundColor Yellow
  # --allow-scripts lets the package's own postinstall run (npm blocks it by
  # default now). Capture combined output as strings so npm's stderr warnings
  # don't surface as a red PowerShell NativeCommandError.
  $npmOut = cmd /c "npm install -g --allow-scripts=@anthropic-ai/claude-code 2>&1"
  $npmOut | ForEach-Object { Write-Host "  $_" }
  # Refresh PATH so the freshly-installed global bin resolves this session.
  $env:Path = [System.Environment]::GetEnvironmentVariable("Path","Machine") + ";" +
              [System.Environment]::GetEnvironmentVariable("Path","User")
}

if (Get-Command claude -ErrorAction SilentlyContinue) {
  Write-Host ("Claude Code CLI: " + ((claude --version 2>$null) -join ' ')) -ForegroundColor Green
} else {
  Write-Warning "Claude Code CLI not on PATH yet - open a NEW shell and check 'claude --version'."
}

# --- Gemini CLI (FREE with a personal Google account - best no-cost demo path) ---
if (Get-Command gemini -ErrorAction SilentlyContinue) {
  Write-Host "Gemini CLI already installed - skipping." -ForegroundColor DarkGray
} else {
  Write-Host "Installing Gemini CLI (npm -g @google/gemini-cli) - FREE tier, ~1000 req/day ..." -ForegroundColor Yellow
  $gOut = cmd /c "npm install -g --allow-scripts=@google/gemini-cli 2>&1"
  $gOut | ForEach-Object { Write-Host "  $_" }
  $env:Path = [System.Environment]::GetEnvironmentVariable("Path","Machine") + ";" +
              [System.Environment]::GetEnvironmentVariable("Path","User")
}
if (Get-Command gemini -ErrorAction SilentlyContinue) {
  Write-Host ("Gemini CLI: " + ((gemini --version 2>$null) -join ' ')) -ForegroundColor Green
} else {
  Write-Warning "Gemini CLI not on PATH yet - open a NEW shell and check 'gemini --version'."
}

# --- OpenCode v2 (AIDR via a Koi-managed plugin, not native hooks) ---------------
# Koi supports OpenCode v2 ONLY: v2 is a new implementation and does not load v1
# plugins. v2 is the npm package @opencode/cli. The old v1 package (opencode-ai)
# installs the same `opencode` command, so remove it first if it is present.
# Koi drops its plugin at C:\ProgramData\opencode\plugins\koi-security.ts and
# registers it in C:\ProgramData\opencode\opencode.jsonc on its next run.
function Get-OpenCodeMajor {
  if (-not (Get-Command opencode -ErrorAction SilentlyContinue)) { return 0 }
  $v = (cmd /c "opencode --version 2>&1" | Select-Object -First 1)
  if ("$v" -match "(\d+)\.\d+") { return [int]$Matches[1] } else { return -1 }
}
$ocMajor = Get-OpenCodeMajor
if ($ocMajor -ge 2) {
  Write-Host "OpenCode v2 already installed - skipping." -ForegroundColor DarkGray
} else {
  if ($ocMajor -ne 0) {
    Write-Host "Found OpenCode v1 - removing it (Koi only supports v2) ..." -ForegroundColor Yellow
    cmd /c "npm uninstall -g opencode-ai 2>&1" | ForEach-Object { Write-Host "  $_" }
  }
  Write-Host "Installing OpenCode v2 (npm -g @opencode/cli) ..." -ForegroundColor Yellow
  # postinstall selects the native binary for this platform, so allow its scripts.
  $ocOut = cmd /c "npm install -g --allow-scripts=@opencode/cli @opencode/cli 2>&1"
  $ocOut | ForEach-Object { Write-Host "  $_" }
  $env:Path = [System.Environment]::GetEnvironmentVariable("Path","Machine") + ";" +
              [System.Environment]::GetEnvironmentVariable("Path","User")
}
$ocMajor = Get-OpenCodeMajor
if ($ocMajor -ge 2) {
  Write-Host ("OpenCode: " + ((cmd /c "opencode --version 2>&1") -join ' ')) -ForegroundColor Green
} elseif ($ocMajor -eq 0) {
  Write-Warning "OpenCode not on PATH yet - open a NEW shell and check 'opencode --version' (must be 2.x)."
} else {
  Write-Warning "'opencode --version' is not 2.x - Koi will not capture it. Check 'where.exe opencode' for a leftover v1 binary."
}

# --- Antigravity (FREE agentic IDE - the ONLY free agent that reports to Koi) ---
# NOTE: install is automated via winget, but the Google-account SIGN-IN is manual
# and interactive (and required - an API-key session silently disables Koi hooks).
$agInstalled = (Test-Path "$env:LOCALAPPDATA\Programs\Antigravity\Antigravity.exe") -or
               (Test-Path "$env:LOCALAPPDATA\Antigravity") -or
               (Test-Path "$env:LOCALAPPDATA\Programs\antigravity\Antigravity.exe")
if ($agInstalled) {
  Write-Host "Antigravity already installed - skipping." -ForegroundColor DarkGray
} else {
  Write-Host "Installing Antigravity (winget Google.Antigravity) ..." -ForegroundColor Yellow
  if (-not (Try-Winget "Google.Antigravity")) {
    Write-Warning "Antigravity not installed (winget unavailable or failed). Download from https://antigravity.google - it's the FREE path that reports to Koi (needs Google-account login, NOT an API key)."
  }
}

Write-Host @"

AIDR will stay EMPTY until a supported coding agent actually RUNS a task.
Claude Desktop chats do NOT count. Generate a session with whichever you have creds for:

  *** CRITICAL KOI GOTCHA ***
  A GEMINI_API_KEY session loads Koi's hooks but NEVER dispatches them - so any
  Gemini/Antigravity run on an API key reports NOTHING to Koi, with no error.
  Hook dispatch requires a GOOGLE ACCOUNT sign-in. And Gemini CLI's free Google
  login is deprecated. Net result: the only FREE agent that actually reports to
  Koi is Antigravity signed in with a Google account.

  FREE working path -> Antigravity (Google's free agentic IDE), GOOGLE ACCOUNT login:
    1. Install from https://antigravity.google   (do NOT set GEMINI_API_KEY/modeProvider)
    2. Sign in with a Google account (free)
    3. Ask it to read/edit a file -> hooks dispatch -> Koi records the session

  OpenCode v2 -> works with any provider OpenCode supports; Koi records the
  provider and auth method (API key, OAuth, env, external) on each session:
    opencode                                        # sign in to a provider, then
    > create a file koi-oc-test.txt with hello      # ask it to do a tool action
  Verify the Koi plugin: C:\ProgramData\opencode\plugins\koi-security.ts

  Paid path -> Claude Code (needs Anthropic creds). Deliver managed settings
  file-based; do NOT also set Claude Code settings in the claude.ai admin console,
  which overrides file-based settings and silently stops Koi's hooks:
    claude                                          # then /login
    claude -p "create a file koi-test.txt with hello" --dangerously-skip-permissions

(--dangerously-skip-permissions auto-approves actions - lab use only.)
"@ -ForegroundColor Cyan

# =====================================================================
#  setup-base.ps1  --  Local AI base for Windows: WSL2 Ubuntu + Docker + Ollama
#  Generic, single-file, no secrets. Run in a NON-admin PowerShell:
#     irm <public-url> | iex
#  Installs a clean local stack so you can run containers and local models.
#  Ollama is set to listen on 127.0.0.1 only (localhost).
#
#  STATUS: not yet validated on a clean Win11 24H2 VM. Test there before publishing.
# =====================================================================
# Why NON-admin: registering a WSL distribution is an MSIX/AppX operation that
# fails when launched elevated. Enabling the WSL feature itself needs admin ONCE
# (the script prints the one-time admin step if WSL is missing).
# =====================================================================

$ErrorActionPreference = 'Stop'
function Say($m, $tag = 'STEP') { Write-Host ("[{0}] {1}" -f $tag, $m) }
# wsl.exe emits UTF-16LE; normalize so -match / parsing work.
function WslList { ((& wsl.exe -l -q) -join "`n") -replace "`0", "" }

function Main {
    # --- 0. Guard: must NOT be elevated -------------------------------
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $isAdmin = (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if ($isAdmin) {
        throw "Run this in a NON-admin PowerShell (admin breaks WSL distro registration). Open a normal PowerShell and run it again."
    }

    $distro = 'Ubuntu'

    # --- 1. WSL availability -----------------------------------------
    Say "Checking WSL..."
    $wslOk = $false
    if (Get-Command wsl.exe -ErrorAction SilentlyContinue) {
        try { & wsl.exe --status *> $null; if ($LASTEXITCODE -eq 0) { $wslOk = $true } } catch {}
    }
    if (-not $wslOk) {
        Say "WSL is not enabled yet. One-time ADMIN step required, then re-run THIS script non-admin:" 'NOTE'
        Write-Host "    1) Open PowerShell AS ADMIN:  wsl --install --no-distribution"
        Write-Host "    2) Reboot."
        Write-Host "    3) Re-run this script in a normal (non-admin) PowerShell."
        return
    }

    # --- 2. Register + initialize Ubuntu (non-admin AppX) ------------
    if (WslList -match [regex]::Escape($distro)) {
        Say "$distro already present." 'OK'
    } else {
        Say "Installing the $distro distribution (non-admin)..."
        & wsl.exe --install -d $distro --no-launch
        # --no-launch only stages the package; poll until it is registered.
        $registered = $false
        for ($i = 0; $i -lt 12; $i++) {
            Start-Sleep -Seconds 5
            if (WslList -match [regex]::Escape($distro)) { $registered = $true; break }
        }
        if (-not $registered) { throw "$distro did not register after wsl --install --no-launch. Try once: wsl --install -d $distro" }
    }
    # First root command creates/initializes the rootfs (no interactive user prompt under -u root).
    Say "Initializing $distro rootfs..."
    & wsl.exe -d $distro -u root -- /bin/true
    if ($LASTEXITCODE -ne 0) { throw "Could not initialize $distro (rootfs not ready). Try: wsl --install -d $distro" }

    # --- 3. Enable systemd inside WSL (idempotent, no clobber) -------
    Say "Enabling systemd in $distro..."
    $enableSystemd = (@'
set -e
if ! grep -q "^systemd=true" /etc/wsl.conf 2>/dev/null; then
  if grep -q "^\[boot\]" /etc/wsl.conf 2>/dev/null; then
    sed -i "/^\[boot\]/a systemd=true" /etc/wsl.conf
  else
    printf "\n[boot]\nsystemd=true\n" >> /etc/wsl.conf
  fi
fi
'@) -replace "`r", ""
    & wsl.exe -d $distro -u root -- bash -lc $enableSystemd
    Say "Restarting $distro to apply systemd..."
    & wsl.exe --terminate $distro
    # Wait until pid 1 is systemd (readiness), with retries.
    $sdReady = $false
    for ($i = 0; $i -lt 10; $i++) {
        & wsl.exe -d $distro -u root -- bash -lc 'ps -p 1 -o comm= 2>/dev/null | grep -q systemd' 2>$null
        if ($LASTEXITCODE -eq 0) { $sdReady = $true; break }
        Start-Sleep -Seconds 3
    }
    if ($sdReady) { Say "systemd is up." 'OK' } else { Say "systemd not confirmed; continuing (Docker step will tell)." 'NOTE' }

    # --- 4. Install Docker CE inside WSL -----------------------------
    & wsl.exe -d $distro -u root -- bash -lc 'command -v docker >/dev/null 2>&1'
    if ($LASTEXITCODE -ne 0) {
        Say "Installing Docker CE inside $distro (get.docker.com)..."
        & wsl.exe -d $distro -u root -- bash -lc 'set -e; command -v curl >/dev/null 2>&1 || (apt-get update && apt-get install -y curl); curl -fsSL https://get.docker.com | sh'
        if ($LASTEXITCODE -ne 0) { throw "Docker install failed inside $distro." }
        & wsl.exe -d $distro -u root -- bash -lc 'systemctl enable docker && systemctl start docker'
    } else {
        Say "Docker already installed." 'OK'
        & wsl.exe -d $distro -u root -- bash -lc 'systemctl start docker 2>/dev/null || true'
    }
    # Verify the DAEMON, not just the client.
    & wsl.exe -d $distro -u root -- bash -lc 'docker info >/dev/null 2>&1'
    if ($LASTEXITCODE -eq 0) { Say "Docker daemon is running." 'OK' } else { Say "Docker installed but daemon not confirmed (check 'wsl -d $distro -u root -- systemctl status docker')." 'WARN' }

    # --- 5. Install Ollama (Windows), pin to localhost ---------------
    Say "Checking Ollama..."
    $ollama = (Get-Command ollama.exe -ErrorAction SilentlyContinue).Source
    if (-not $ollama) { foreach ($p in @("$env:LOCALAPPDATA\Programs\Ollama\ollama.exe", "$env:ProgramFiles\Ollama\ollama.exe")) { if (Test-Path $p) { $ollama = $p } } }
    if (-not $ollama) {
        if (Get-Command winget -ErrorAction SilentlyContinue) {
            Say "Installing Ollama via winget..."
            winget install --id Ollama.Ollama -e --silent --accept-package-agreements --accept-source-agreements
            foreach ($p in @("$env:LOCALAPPDATA\Programs\Ollama\ollama.exe", "$env:ProgramFiles\Ollama\ollama.exe")) { if (Test-Path $p) { $ollama = $p } }
        } else {
            Say "winget not found. Download Ollama from https://ollama.com/download, then re-run." 'NOTE'
        }
    } else {
        Say "Ollama already installed." 'OK'
    }
    # Pin to localhost (user scope) and warn if a wider bind is inherited.
    [Environment]::SetEnvironmentVariable('OLLAMA_HOST', '127.0.0.1', 'User')
    $machineHost = [Environment]::GetEnvironmentVariable('OLLAMA_HOST', 'Machine')
    if ($machineHost -and $machineHost -notmatch '^127\.0\.0\.1') {
        Say "A machine-level OLLAMA_HOST=$machineHost is set (wider than localhost). Review it if you want local-only." 'WARN'
    }

    # --- 6. Done -----------------------------------------------------
    Say "Base stack ready: WSL2 + $distro + Docker (in WSL) + Ollama (localhost)." 'OK'
    Write-Host ""
    Write-Host "Next (optional), in a fresh terminal so OLLAMA_HOST applies:"
    Write-Host "    ollama pull qwen2.5:3b"
    Write-Host "    ollama run  qwen2.5:3b  'hello'"
}

Main

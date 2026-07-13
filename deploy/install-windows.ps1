#Requires -RunAsAdministrator
<#
StackPI Windows installer — provisions a hardened WSL2 Ubuntu distro and
installs StackPI inside it, then wires up boot/keep-alive/firewall/power so
the station stays up for days.

Windows 11 22H2+ (build 22621) only — older builds lack mirrored WSL
networking, which is how the FX9600 readers reach port 80 on this laptop.

Idempotent: safe to re-run (and a re-run IS required if `wsl --install`
asks for a reboot on first run).

Usage (Administrator PowerShell, from the repo or a downloaded copy):
  powershell -ExecutionPolicy Bypass -File install-windows.ps1
#>
[CmdletBinding()]
param(
    [string]$Distro  = "Ubuntu-24.04",
    [string]$RepoUrl = "https://github.com/encondata/StackPI.git",
    [string]$Branch  = "main"
)

$ErrorActionPreference = "Stop"
function Info($m) { Write-Host ""; Write-Host ">>> $m" -ForegroundColor Blue }
function Ok($m)   { Write-Host "  + $m" -ForegroundColor Green }
function Fail($m) { Write-Host "  x $m" -ForegroundColor Red; exit 1 }

# --- 1. Version gate --------------------------------------------------------
Info "Checking Windows version"
$build = [int](Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').CurrentBuildNumber
if ($build -lt 22621) {
    Fail "Windows 11 22H2+ (build 22621) required; this is build $build. Mirrored WSL networking needs it."
}
Ok "Windows build $build"

# --- 2. .wslconfig: mirrored networking + never idle-terminate ---------------
Info "Configuring .wslconfig (mirrored networking, no idle shutdown)"
$wslConfigPath = Join-Path $env:USERPROFILE ".wslconfig"
$desired = "[wsl2]`nnetworkingMode=mirrored`nvmIdleTimeout=-1`n"
if (Test-Path $wslConfigPath) {
    $existing = Get-Content $wslConfigPath -Raw
    if ($existing -notmatch 'networkingMode\s*=\s*mirrored' -or $existing -notmatch 'vmIdleTimeout\s*=\s*-1') {
        Fail ".wslconfig exists but lacks StackPI settings. Merge these lines into it, then re-run:`n$desired"
    }
    Ok ".wslconfig already configured"
} else {
    Set-Content -Path $wslConfigPath -Value $desired -Encoding ascii
    Ok ".wslconfig written"
}

# --- 3. WSL2 + distro ---------------------------------------------------------
Info "Ensuring WSL2 distro '$Distro'"
$installed = @()
try { $installed = (wsl.exe --list --quiet) -replace "`0", "" | Where-Object { $_ } } catch {}
if ($installed -notcontains $Distro) {
    Info "Installing $Distro — if Windows asks to reboot, reboot and RE-RUN this script"
    wsl.exe --install -d $Distro --no-launch
    if ($LASTEXITCODE -ne 0) { Fail "wsl --install failed (rc=$LASTEXITCODE). Reboot and re-run if WSL was just enabled." }
    # --no-launch skips the interactive first-run user-creation prompt; we
    # create the csg user ourselves below and set it as default via wsl.conf.
}
Ok "$Distro present"

# --- 4. csg user + wsl.conf (systemd, default user, drvfs metadata) ----------
Info "Configuring distro (csg user, systemd, drvfs metadata)"
wsl.exe -d $Distro -u root -- bash -c "id -u csg >/dev/null 2>&1 || (useradd -m -s /bin/bash csg && usermod -aG sudo csg)"
if ($LASTEXITCODE -ne 0) { Fail "could not create csg user in $Distro" }
# Passwordless sudo: bootstrap.sh needs sudo and there's no interactive TTY here.
wsl.exe -d $Distro -u root -- bash -c "printf 'csg ALL=(ALL) NOPASSWD:ALL\n' > /etc/sudoers.d/csg && chmod 0440 /etc/sudoers.d/csg"
if ($LASTEXITCODE -ne 0) { Fail "could not write passwordless-sudo drop-in for csg in $Distro" }
$wslConfScript = @'
cat > /etc/wsl.conf <<'EOF'
[boot]
systemd=true

[user]
default=csg

[automount]
options="metadata"
EOF
'@
wsl.exe -d $Distro -u root -- bash -c $wslConfScript
if ($LASTEXITCODE -ne 0) { Fail "could not write /etc/wsl.conf" }
Ok "distro configured"

Info "Restarting WSL to apply systemd + mirrored networking"
wsl.exe --shutdown
Start-Sleep -Seconds 3
$sysState = (wsl.exe -d $Distro -u root -- systemctl is-system-running --wait) -replace "`0", "" | Select-Object -First 1
if ($LASTEXITCODE -ne 0 -and $sysState -ne "degraded") {
    Fail "systemd did not come up inside $Distro (state: $sysState). Check: wsl -d $Distro -u root -- systemctl status"
}
if ($sysState -eq "degraded") {
    Write-Host "  ! systemd is up but degraded (some unit failed) - continuing; check: wsl -d $Distro -u root -- systemctl --failed" -ForegroundColor Yellow
}
Ok "systemd is up inside $Distro (state: $sysState)"

# --- 5. Keep-alive scheduled task at machine boot -----------------------------
Info "Registering boot-time keep-alive task"
$action    = New-ScheduledTaskAction -Execute "wsl.exe" -Argument "-d $Distro --exec /bin/true"
$trigger   = New-ScheduledTaskTrigger -AtStartup
$principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType S4U -RunLevel Highest
Register-ScheduledTask -TaskName "StackPI WSL keep-alive" -Action $action -Trigger $trigger `
    -Principal $principal -Force | Out-Null
Ok "task 'StackPI WSL keep-alive' registered (starts the distro at boot; vmIdleTimeout=-1 keeps it up)"

# --- 6. Firewall ---------------------------------------------------------------
Info "Opening firewall (80 readers; 8000/8081 LAN admin)"
foreach ($port in 80, 8000, 8081) {
    $name = "StackPI $port"
    if (-not (Get-NetFirewallRule -DisplayName $name -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -DisplayName $name -Direction Inbound -Action Allow `
            -Protocol TCP -LocalPort $port | Out-Null
    }
}
# Mirrored mode routes inbound through the Hyper-V firewall too — allow it.
Set-NetFirewallHyperVVMSetting -Name '{40E0AC32-46A5-438A-A0B2-2B479E8F2E90}' `
    -DefaultInboundAction Allow
Ok "firewall rules in place"

# --- 7. Power hardening ---------------------------------------------------------
Info "Disabling sleep/hibernate on AC (a sleeping laptop is a dead station)"
powercfg /change standby-timeout-ac 0
powercfg /change hibernate-timeout-ac 0
powercfg /setacvalueindex SCHEME_CURRENT SUB_BUTTONS LIDACTION 0   # lid close on AC: do nothing
powercfg /setactive SCHEME_CURRENT
Ok "power settings hardened (AC)"

# --- 8. Bootstrap StackPI inside the distro -------------------------------------
Info "Running StackPI bootstrap inside $Distro (this builds everything — takes a while)"
$bootstrap = "set -e; sudo apt-get update -y >/dev/null; sudo apt-get install -y git curl >/dev/null; " +
             "if [ ! -d /home/csg/StackPI_v2/.git ]; then git clone --branch $Branch $RepoUrl /home/csg/StackPI_v2; fi; " +
             "BRANCH=$Branch REPO_URL=$RepoUrl bash /home/csg/StackPI_v2/deploy/bootstrap.sh --windows"
wsl.exe -d $Distro -u csg --cd /home/csg -- bash -c $bootstrap
if ($LASTEXITCODE -ne 0) { Fail "bootstrap failed inside $Distro (rc=$LASTEXITCODE) — see output above" }
Ok "StackPI installed inside $Distro"

# --- 9. Fullscreen portal at login ----------------------------------------------
Info "Installing Startup shortcut (Edge fullscreen portal)"
$startupDir = [Environment]::GetFolderPath('Startup')
Set-Content -Path (Join-Path $startupDir "StackPI.cmd") `
    -Value 'start "" msedge --start-fullscreen http://localhost' -Encoding ascii
Ok "Startup shortcut written"

Info "Install complete"
Write-Host ""
Write-Host "Verify: reboot the laptop, do NOT log in, wait ~2 min, then from another"
Write-Host "machine:  curl http://<this-laptop-ip>/  — the portal should answer."

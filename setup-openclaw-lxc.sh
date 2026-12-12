#!/usr/bin/env bash
#
# setup-openclaw-lxc.sh — Automated OpenClaw AI assistant setup in a Proxmox LXC container
#
# Run this script directly on the Proxmox host.
# It creates a Debian 13 LXC, installs OpenClaw + LXQt desktop + Google Chrome + VNC/noVNC,
# and prints connection info when done.
#

set -euo pipefail

# ─── Colors ───────────────────────────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

info()  { echo -e "${CYAN}[INFO]${NC}  $*"; }
ok()    { echo -e "${GREEN}[OK]${NC}    $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
err()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }
fatal() { err "$@"; exit 1; }

# ─── Pre-flight checks ───────────────────────────────────────────────────────
command -v pct  >/dev/null 2>&1 || fatal "pct not found — this script must run on a Proxmox host."
command -v pvesh >/dev/null 2>&1 || fatal "pvesh not found — this script must run on a Proxmox host."
command -v pveam >/dev/null 2>&1 || fatal "pveam not found — this script must run on a Proxmox host."
[[ $(id -u) -eq 0 ]] || fatal "This script must be run as root."

# ─── User prompts ────────────────────────────────────────────────────────────
echo -e "${BOLD}╔═══════════════════════════════════════════════════╗${NC}"
echo -e "${BOLD}║     OpenClaw LXC Setup for Proxmox               ║${NC}"
echo -e "${BOLD}╚═══════════════════════════════════════════════════╝${NC}"
echo

read -rp "Container password: " -s CT_PASSWORD
echo
[[ -n "$CT_PASSWORD" ]] || fatal "Password cannot be empty."

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${OPENCLAW_CONFIG_FILE:-${SCRIPT_DIR}/openclaw.json}"
CONFIG_SOURCE_TMP=""
CONFIG_TMP=""
trap 'rm -f "${CONFIG_TMP:-}" "${CONFIG_SOURCE_TMP:-}"' EXIT
if [[ ! -f "$CONFIG_FILE" ]]; then
    CONFIG_SOURCE_TMP=$(mktemp)
    CONFIG_URL="https://raw.githubusercontent.com/UwUtismXD/Openclaw-Proxmox/main/openclaw.json"
    info "Downloading OpenClaw config from the repository..."
    curl -fsSL "$CONFIG_URL" -o "$CONFIG_SOURCE_TMP" || fatal "Could not download openclaw.json from $CONFIG_URL."
    CONFIG_FILE="$CONFIG_SOURCE_TMP"
fi

read -rsp "Discord bot token: " DISCORD_TOKEN
echo
[[ -n "$DISCORD_TOKEN" ]] || fatal "Discord bot token cannot be empty."

read -rsp "Brave Search API key: " BRAVE_API_KEY
echo
[[ -n "$BRAVE_API_KEY" ]] || fatal "Brave Search API key cannot be empty."

read -rp "Apt-Cacher NG host[:port] (blank to skip) [port 3142]: " APT_PROXY_HOST
APT_PROXY_URL=""
if [[ -n "$APT_PROXY_HOST" ]]; then
    [[ "$APT_PROXY_HOST" =~ ^[A-Za-z0-9.-]+(:[0-9]{1,5})?$ ]] || fatal "Enter a hostname or IPv4 address, optionally followed by :port."
    if [[ "$APT_PROXY_HOST" == *:* ]]; then
        APT_PROXY_PORT="${APT_PROXY_HOST##*:}"
        ((10#$APT_PROXY_PORT >= 1 && 10#$APT_PROXY_PORT <= 65535)) || fatal "Apt-Cacher NG port must be between 1 and 65535."
        APT_PROXY_URL="http://${APT_PROXY_HOST}/"
    else
        APT_PROXY_URL="http://${APT_PROXY_HOST}:3142/"
    fi
fi

AUTH_TOKEN=$(openssl rand -hex 16)
CONFIG_TMP=$(mktemp)
OPENCLAW_DISCORD_TOKEN="$DISCORD_TOKEN" OPENCLAW_BRAVE_API_KEY="$BRAVE_API_KEY" OPENCLAW_GATEWAY_TOKEN="$AUTH_TOKEN" \
python3 - "$CONFIG_FILE" "$CONFIG_TMP" <<'PY'
import json
import os
import sys

with open(sys.argv[1], encoding="utf-8") as source:
    config = json.load(source)
if not isinstance(config, dict) or not isinstance(config.get("models", {}).get("providers"), dict):
    raise SystemExit("openclaw.json must define models.providers")

config.setdefault("gateway", {}).setdefault("auth", {})["token"] = os.environ["OPENCLAW_GATEWAY_TOKEN"]
config["gateway"]["mode"] = "local"
config["gateway"]["bind"] = "lan"
config["gateway"].setdefault("controlUi", {})["dangerouslyAllowHostHeaderOriginFallback"] = True

discord = config.setdefault("channels", {}).setdefault("discord", {})
discord["enabled"] = True
discord["token"] = os.environ["OPENCLAW_DISCORD_TOKEN"]

plugins = config.setdefault("plugins", {}).setdefault("entries", {})
plugins.setdefault("discord", {})["enabled"] = True
brave = plugins.setdefault("brave", {})
brave["enabled"] = True
brave.setdefault("config", {}).setdefault("webSearch", {})["apiKey"] = os.environ["OPENCLAW_BRAVE_API_KEY"]

with open(sys.argv[2], "w", encoding="utf-8") as destination:
    json.dump(config, destination, indent=2)
    destination.write("\n")
PY
unset DISCORD_TOKEN BRAVE_API_KEY

read -rp "Disk size in GB [32]: " DISK_SIZE
DISK_SIZE="${DISK_SIZE:-32}"

read -rp "Memory in MB [4096]: " MEMORY
MEMORY="${MEMORY:-4096}"

read -rp "CPU cores [4]: " CORES
CORES="${CORES:-4}"

read -rp "VNC resolution [1920x1080]: " VNC_RES
VNC_RES="${VNC_RES:-1920x1080}"

echo

# ─── Auto-detect next VMID ───────────────────────────────────────────────────
info "Detecting next available VMID..."
VM_RESOURCES_JSON=$(pvesh get /cluster/resources --type vm --output-format json 2>/dev/null) \
    || fatal "Could not retrieve the Proxmox VM/CT list."
VM_IDS=$(python3 -c '
import json, sys
data = json.load(sys.stdin)
ids = [r["vmid"] for r in data if "vmid" in r]
print(" ".join(str(i) for i in ids))
' <<< "$VM_RESOURCES_JSON") || fatal "Could not parse the Proxmox VM/CT list."
VMID_DEFAULT=$(python3 -c '
import json, sys
data = json.loads(sys.argv[1])
ids = [r["vmid"] for r in data if "vmid" in r]
print(max(ids) + 1 if ids else 100)
' "$VM_RESOURCES_JSON") || fatal "Could not select a default container ID."
read -rp "Container ID [$VMID_DEFAULT]: " VMID
VMID="${VMID:-$VMID_DEFAULT}"
[[ "$VMID" =~ ^[0-9]{1,9}$ ]] || fatal "Container ID must be a number between 100 and 999999999."
VMID=$((10#$VMID))
((VMID >= 100 && VMID <= 999999999)) || fatal "Container ID must be between 100 and 999999999."
[[ " $VM_IDS " != *" $VMID "* ]] || fatal "Container ID $VMID is already in use. Choose another ID."
ok "Using VMID: $VMID"

read -rp "Container name/hostname [openclaw-agentname]: " CT_HOSTNAME
CT_HOSTNAME="${CT_HOSTNAME:-openclaw-agentname}"
[[ "$CT_HOSTNAME" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] || fatal "Container name must be 1-63 letters, numbers, or hyphens, and start and end with a letter or number."

# ─── Auto-detect storage ─────────────────────────────────────────────────────
info "Detecting storage..."

# Find template storage (supports vztmpl content)
TMPL_STORAGE=$(pvesh get /storage --output-format json 2>/dev/null \
  | python3 -c '
import json, sys
stores = json.load(sys.stdin)
for s in stores:
    content = s.get("content", "")
    if "vztmpl" in content:
        print(s["storage"])
        break
' 2>/dev/null || echo "local")

# Find storage backends with rootdir content (required for an LXC root disk)
STORAGE_JSON=$(pvesh get /storage --output-format json 2>/dev/null) \
    || fatal "Could not retrieve Proxmox storage configuration."
ROOT_STORAGES=$(python3 -c '
import json, sys
stores = json.loads(sys.argv[1])
candidates = [s["storage"] for s in stores if "rootdir" in s.get("content", "").split(",")]
print(" ".join(candidates))
' "$STORAGE_JSON") || fatal "Could not parse Proxmox storage configuration."
[[ -n "$ROOT_STORAGES" ]] || fatal "No configured storage supports LXC root disks (rootdir content)."
if [[ " $ROOT_STORAGES " == *" local-lvm "* ]]; then
    ROOT_STORAGE_DEFAULT="local-lvm"
else
    ROOT_STORAGE_DEFAULT="${ROOT_STORAGES%% *}"
fi
read -rp "Storage for the container disk [$ROOT_STORAGE_DEFAULT] (choices: $ROOT_STORAGES): " ROOT_STORAGE
ROOT_STORAGE="${ROOT_STORAGE:-$ROOT_STORAGE_DEFAULT}"
[[ " $ROOT_STORAGES " == *" $ROOT_STORAGE "* ]] || fatal "Storage '$ROOT_STORAGE' does not support LXC root disks. Choose one of: $ROOT_STORAGES"

read -rp "Static IPv4 address/CIDR (blank for DHCP): " CT_STATIC_CIDR
CT_GATEWAY=""
NET0="name=eth0,bridge=vmbr0,ip=dhcp"
if [[ -n "$CT_STATIC_CIDR" ]]; then
    read -rp "IPv4 gateway: " CT_GATEWAY
    [[ -n "$CT_GATEWAY" ]] || fatal "An IPv4 gateway is required when using a static IP."
    python3 - "$CT_STATIC_CIDR" "$CT_GATEWAY" <<'PY' || fatal "Invalid static IP or gateway. Use an IPv4 CIDR address and a gateway on the same subnet."
import ipaddress
import sys

interface = ipaddress.ip_interface(sys.argv[1])
gateway = ipaddress.ip_address(sys.argv[2])
if interface.version != 4 or gateway.version != 4 or gateway not in interface.network:
    raise SystemExit(1)
PY
    NET0="name=eth0,bridge=vmbr0,ip=${CT_STATIC_CIDR},gw=${CT_GATEWAY}"
fi

ok "Template storage: $TMPL_STORAGE"
ok "Rootfs storage:   $ROOT_STORAGE"

# ─── Download Debian 13 template ─────────────────────────────────────────────
info "Checking for Debian 13 template..."
pveam update >/dev/null 2>&1 || true

TEMPLATE=$(pveam available --section system 2>/dev/null | grep -oP 'debian-13-standard_\S+' | head -1 || true)
if [[ -z "$TEMPLATE" ]]; then
    TEMPLATE=$(pveam available 2>/dev/null | grep -oP 'debian-13-standard_\S+' | head -1 || true)
fi
[[ -n "$TEMPLATE" ]] || fatal "Could not find Debian 13 template. Check 'pveam available'."

if pveam list "$TMPL_STORAGE" 2>/dev/null | grep -q "$TEMPLATE"; then
    ok "Template already downloaded: $TEMPLATE"
else
    info "Downloading $TEMPLATE to $TMPL_STORAGE..."
    pveam download "$TMPL_STORAGE" "$TEMPLATE"
    ok "Template downloaded."
fi

# ─── Create the LXC container ────────────────────────────────────────────────
info "Creating LXC container $VMID..."
pct create "$VMID" "${TMPL_STORAGE}:vztmpl/${TEMPLATE}" \
    --hostname "$CT_HOSTNAME" \
    --password "$CT_PASSWORD" \
    --rootfs "${ROOT_STORAGE}:${DISK_SIZE}" \
    --memory "$MEMORY" \
    --cores "$CORES" \
    --net0 "$NET0" \
    --unprivileged 0 \
    --start 0
ok "Container $VMID created."

info "Starting container $VMID..."
pct start "$VMID"
ok "Container started."

info "Waiting for container to boot..."
sleep 3

# Helper: run a command inside the container
ct_exec() {
    pct exec "$VMID" -- bash -euo pipefail -c "$1"
}

# ─── Wait for network ────────────────────────────────────────────────────────
CT_IP=""
if [[ -n "$CT_STATIC_CIDR" ]]; then
    CT_IP="${CT_STATIC_CIDR%%/*}"
else
    info "Waiting for DHCP lease (up to 30s)..."
    for i in $(seq 1 30); do
        CT_IP=$(ct_exec "hostname -I 2>/dev/null" | awk '{print $1}' || true)
        if [[ -n "$CT_IP" && "$CT_IP" != "127.0.0.1" ]]; then
            break
        fi
        CT_IP=""
        sleep 1
    done
    [[ -n "$CT_IP" ]] || warn "Could not detect container IP — continuing anyway."
fi
ok "Container IP: ${CT_IP:-unknown}"

# ─── Install packages inside the container ────────────────────────────────────
info "Updating packages and installing prerequisites..."
ct_exec "
    export DEBIAN_FRONTEND=noninteractive

    if [[ -n '${APT_PROXY_URL}' ]]; then
        printf 'Acquire::http::Proxy \"%s\";\\n' '${APT_PROXY_URL}' > /etc/apt/apt.conf.d/00aptcacherng
    fi

    # Fix locale warnings
    apt-get update
    apt-get install -y locales 2>&1 | sed '/Failed to write/d'
    sed -i 's/^# *en_US.UTF-8/en_US.UTF-8/' /etc/locale.gen
    locale-gen en_US.UTF-8 >/dev/null 2>&1
    update-locale LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8
    export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8

    apt-get upgrade -y 2>&1 | sed '/Failed to write/d'
    apt-get install -y curl ca-certificates gnupg git 2>&1 | sed '/Failed to write/d'
"
ok "Prerequisites installed."

info "Installing Node.js 22..."
ct_exec "
    export DEBIAN_FRONTEND=noninteractive
    curl -fsSL https://deb.nodesource.com/setup_22.x | bash - 2>&1 | tail -3
    apt-get install -y nodejs 2>&1 | sed '/Failed to write/d'
    command -v node >/dev/null
    command -v npm >/dev/null
"
ok "Node.js installed."

info "Installing Homebrew (required for OpenClaw skills)..."
ct_exec "
    export DEBIAN_FRONTEND=noninteractive
    apt-get install -y build-essential procps file sudo 2>&1 | sed -E '/Failed to write|Permission denied/d'

    # Homebrew must be installed as a non-root user
    useradd -m -s /bin/bash brewuser 2>/dev/null || true
    mkdir -p /etc/sudoers.d /home/linuxbrew
    chown brewuser:brewuser /home/linuxbrew
    echo 'brewuser ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/brewuser
    chmod 440 /etc/sudoers.d/brewuser

    # Install Homebrew as brewuser
    su - brewuser -c 'NONINTERACTIVE=1 /bin/bash -c \"\$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)\"' 2>&1 | tail -5
    [[ -x /home/linuxbrew/.linuxbrew/bin/brew ]]

    # Make brew available system-wide for root
    echo '[ -x /home/linuxbrew/.linuxbrew/bin/brew ] && eval \"\$(/home/linuxbrew/.linuxbrew/bin/brew shellenv)\"' >> /root/.bashrc
    ln -sf /home/linuxbrew/.linuxbrew/bin/brew /usr/local/bin/brew
"
ok "Homebrew installed."

info "Installing OpenClaw..."
ct_exec "npm install -g openclaw@latest 2>&1 | tail -5"
ct_exec "command -v openclaw >/dev/null"
ok "OpenClaw installed."

info "Installing LXQt, TigerVNC, noVNC (this takes a few minutes)..."
ct_exec "
    export DEBIAN_FRONTEND=noninteractive
    export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8
    apt-get install -y lxqt openbox lxterminal tigervnc-standalone-server novnc websockify dbus-x11 fonts-noto-color-emoji 2>&1 \
        | sed -E '/Failed to write|Failed to send reload|Permission denied|Cannot set LC_/d'
"
ok "Desktop environment installed."

info "Installing Google Chrome..."
ct_exec "
    export DEBIAN_FRONTEND=noninteractive
    curl -fsSL https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb -o /tmp/chrome.deb
    apt-get install -y /tmp/chrome.deb 2>&1 | sed -E '/Failed to write|Permission denied/d'
    rm -f /tmp/chrome.deb
"
ok "Google Chrome installed."

# ─── Configure OpenClaw ──────────────────────────────────────────────────────
info "Configuring OpenClaw..."
ct_exec "mkdir -p /root/.openclaw"
pct push "$VMID" "$CONFIG_TMP" /root/.openclaw/openclaw.json
ct_exec "chmod 600 /root/.openclaw/openclaw.json"
ok "OpenClaw config imported and credentials configured."

info "Installing OpenClaw browser extension..."
ct_exec "openclaw browser extension install 2>&1 | tail -5 || true"
ok "OpenClaw browser extension installed."

# ─── Configure VNC ───────────────────────────────────────────────────────────
info "Configuring VNC..."
ct_exec "
    mkdir -p /root/.config/tigervnc
    echo '${CT_PASSWORD}' | vncpasswd -f > /root/.config/tigervnc/passwd
    chmod 600 /root/.config/tigervnc/passwd
"

ct_exec "cat > /root/.config/tigervnc/xstartup << 'XSTARTUP'
#!/bin/bash
unset SESSION_MANAGER
unset DBUS_SESSION_BUS_ADDRESS
exec dbus-launch --exit-with-session startlxqt
XSTARTUP
chmod +x /root/.config/tigervnc/xstartup"

# Configure lxterminal with dark theme
ct_exec "
    mkdir -p /root/.config/lxterminal
    cat > /root/.config/lxterminal/lxterminal.conf << 'CONF'
[general]
fontname=Monospace 12
bgcolor=#1e1e2e
fgcolor=#cdd6f4
palette_color_0=#45475a
palette_color_1=#f38ba8
palette_color_2=#a6e3a1
palette_color_3=#f9e2af
palette_color_4=#89b4fa
palette_color_5=#f5c2e7
palette_color_6=#94e2d5
palette_color_7=#bac2de
palette_color_8=#585b70
palette_color_9=#f38ba8
palette_color_10=#a6e3a1
palette_color_11=#f9e2af
palette_color_12=#89b4fa
palette_color_13=#f5c2e7
palette_color_14=#94e2d5
palette_color_15=#a6adc8
scrollback=10000
CONF
"

# Set noVNC scaling to auto by default
ct_exec "sed -i \"s/UI.initSetting('resize', 'off')/UI.initSetting('resize', 'scale')/\" /usr/share/novnc/app/ui.js"
ok "VNC configured (auto-scaling enabled)."

# ─── Disable LXC-incompatible LXQt components ───────────────────────────────
info "Disabling LXC-incompatible LXQt components..."
ct_exec "
    mkdir -p /root/.config/autostart
    # Disable power management (no hardware in LXC)
    cat > /root/.config/autostart/lxqt-powermanagement.desktop << 'NOAUTO'
[Desktop Entry]
Type=Application
Name=LXQt Power Management
Hidden=true
NOAUTO
    # Disable screen saver (not needed in VNC)
    cat > /root/.config/autostart/lxqt-xscreensaver-autostart.desktop << 'NOAUTO'
[Desktop Entry]
Type=Application
Name=LXQt Screen Saver
Hidden=true
NOAUTO
"
ok "LXC-incompatible components disabled."

# ─── Configure Google Chrome for root user ───────────────────────────────────
info "Configuring Google Chrome..."
ct_exec "
    # Chrome requires --no-sandbox when running as root
    sed -i 's|Exec=/usr/bin/google-chrome-stable|Exec=/usr/bin/google-chrome-stable --no-sandbox|g' /usr/share/applications/google-chrome.desktop

    mkdir -p /root/Desktop
    cp /usr/share/applications/google-chrome.desktop /root/Desktop/
    chmod +x /root/Desktop/google-chrome.desktop

    # Wrapper so CLI calls also get --no-sandbox
    cat > /usr/local/bin/google-chrome << 'WRAPPER'
#!/bin/bash
exec /usr/bin/google-chrome-stable --no-sandbox \"\$@\"
WRAPPER
    chmod +x /usr/local/bin/google-chrome

    update-alternatives --set x-www-browser /usr/bin/google-chrome-stable 2>/dev/null || true
    update-alternatives --set gnome-www-browser /usr/bin/google-chrome-stable 2>/dev/null || true
    xdg-mime default google-chrome.desktop x-scheme-handler/http 2>/dev/null || true
    xdg-mime default google-chrome.desktop x-scheme-handler/https 2>/dev/null || true
    xdg-mime default google-chrome.desktop text/html 2>/dev/null || true
"
ok "Google Chrome configured."

# ─── Configure LXQt default terminal ─────────────────────────────────────────
info "Setting lxterminal as default terminal..."
ct_exec "
    mkdir -p /root/.config/lxqt
    cat > /root/.config/lxqt/session.conf << 'CONF'
[General]
__userfile__=true

[Environment]
TERM=xterm-256color

[Preferred Applications]
terminal_emulator=lxterminal
CONF
"
ok "Default terminal configured."

# ─── Create desktop shortcuts ────────────────────────────────────────────────
info "Creating desktop shortcuts..."

# Terminal shortcut
ct_exec "cat > /root/Desktop/terminal.desktop << 'SHORTCUT'
[Desktop Entry]
Version=1.0
Type=Application
Name=Terminal
Comment=Open a terminal
Exec=lxterminal
Icon=utilities-terminal
Terminal=false
Categories=System;TerminalEmulator;
StartupNotify=true
SHORTCUT
chmod +x /root/Desktop/terminal.desktop"

# OpenClaw Onboarding wizard (runs in terminal)
ct_exec "cat > /root/Desktop/openclaw-onboard.desktop << 'SHORTCUT'
[Desktop Entry]
Version=1.0
Type=Application
Name=OpenClaw Setup Wizard
Comment=Run the OpenClaw onboarding wizard to configure your AI assistant
Exec=lxterminal --title='OpenClaw Onboarding' -e sh -c 'openclaw onboard; exec bash'
Icon=utilities-terminal
Terminal=false
Categories=Utility;
StartupNotify=true
SHORTCUT
chmod +x /root/Desktop/openclaw-onboard.desktop"

# OpenClaw Dashboard (opens in Chrome with token)
ct_exec "cat > /root/Desktop/openclaw-dashboard.desktop << SHORTCUT
[Desktop Entry]
Version=1.0
Type=Application
Name=OpenClaw Dashboard
Comment=Open the OpenClaw Control UI in Google Chrome
Exec=google-chrome-stable --no-sandbox http://127.0.0.1:18789/#token=${AUTH_TOKEN}
Icon=web-browser
Terminal=false
Categories=Network;WebBrowser;
StartupNotify=true
SHORTCUT
chmod +x /root/Desktop/openclaw-dashboard.desktop"

ok "Desktop shortcuts created."

# ─── Create systemd services ─────────────────────────────────────────────────
info "Creating systemd services..."

ct_exec "cat > /etc/systemd/system/openclaw-gateway.service << 'SVC'
[Unit]
Description=OpenClaw Gateway
After=network.target

[Service]
Type=simple
ExecStart=/bin/openclaw gateway run --bind lan --auth token
Restart=always
RestartSec=5
Environment=NODE_ENV=production
WorkingDirectory=/root

[Install]
WantedBy=multi-user.target
SVC"

ct_exec "cat > /etc/systemd/system/vncserver.service << SVC
[Unit]
Description=TigerVNC Server
After=network.target

[Service]
Type=forking
Environment=HOME=/root
ExecStartPre=/bin/sh -c \"/usr/bin/vncserver -kill :1 > /dev/null 2>&1 || :\"
ExecStart=/usr/bin/vncserver :1 -geometry ${VNC_RES} -depth 24 -localhost yes
ExecStop=/usr/bin/vncserver -kill :1
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
SVC"

ct_exec "cat > /etc/systemd/system/novnc.service << 'SVC'
[Unit]
Description=noVNC WebSocket Proxy
After=vncserver.service
Requires=vncserver.service

[Service]
Type=simple
ExecStart=/bin/websockify --web=/usr/share/novnc/ 6080 localhost:5901
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
SVC"

ct_exec "
    systemctl daemon-reload
    systemctl enable --now openclaw-gateway.service
    systemctl enable --now vncserver.service
    systemctl enable --now novnc.service
"
ok "All services enabled and started."

sleep 3

# ─── Verify services ─────────────────────────────────────────────────────────
info "Verifying services..."
for svc in openclaw-gateway vncserver novnc; do
    if ct_exec "systemctl is-active --quiet $svc"; then
        ok "$svc is running."
    else
        warn "$svc failed to start. Check with: pct exec $VMID -- systemctl status $svc"
    fi
done

# Re-detect a DHCP address in case it changed
if [[ -z "$CT_STATIC_CIDR" ]]; then
    CT_IP=$(ct_exec "hostname -I 2>/dev/null" | awk '{print $1}' || echo "unknown")
fi

# ─── Print connection info ────────────────────────────────────────────────────
echo
echo -e "${BOLD}╔═══════════════════════════════════════════════════╗${NC}"
echo -e "${BOLD}║           OpenClaw LXC Setup Complete!            ║${NC}"
echo -e "${BOLD}╚═══════════════════════════════════════════════════╝${NC}"
echo
echo -e "  ${BOLD}Container ID:${NC}  $VMID"
echo -e "  ${BOLD}Container IP:${NC}  $CT_IP"
echo
echo -e "  ${BOLD}OpenClaw Dashboard:${NC}"
echo -e "    http://${CT_IP}:18789/"
echo -e "    Auth token: ${CYAN}${AUTH_TOKEN}${NC}"
echo
echo -e "  ${BOLD}noVNC (remote desktop):${NC}"
echo -e "    http://${CT_IP}:6080/vnc.html"
echo -e "    VNC password: (same as container password)"
echo
echo -e "  ${BOLD}Browser Extension:${NC}"
echo -e "    Open Chrome → chrome://extensions → Enable Developer Mode"
echo -e "    Click 'Load unpacked' and select the OpenClaw extension directory"
echo
echo -e "  ${BOLD}SSH:${NC}"
echo -e "    ssh root@${CT_IP}"
echo
echo -e "  ${BOLD}Manage container:${NC}"
echo -e "    pct enter $VMID"
echo -e "    pct stop $VMID"
echo -e "    pct start $VMID"
echo

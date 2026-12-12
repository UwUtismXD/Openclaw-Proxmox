# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

OpenClaw on Proxmox is a single-script deployment tool (`setup-openclaw-lxc.sh`) that automates creating a Proxmox LXC container with a fully configured OpenClaw AI assistant, LXQt desktop, Google Chrome, and VNC/noVNC remote access. It targets Proxmox VE 8.x+ hosts running as root.

## Architecture

The entire project is one ~460-line Bash script with this flow:

1. **Pre-flight** — Verify Proxmox CLI tools (`pct`, `pvesh`, `pveam`) and root access
2. **User prompts** — Collect container password, Discord bot token, Brave Search API key, optional Apt-Cacher NG host/port, container name, and disk/memory/CPU/resolution settings; allow choosing VMID, root disk storage, and DHCP or static IPv4 networking
3. **Auto-detection** — Find a free default VMID and eligible storage backends via `pvesh` JSON + Python parsing
4. **Template management** — Download Debian 13 template if missing
5. **Container creation** — Privileged LXC using the selected VMID, root disk storage, and network configuration
6. **Package installation** — Optionally route APT HTTP repository requests through the supplied Apt-Cacher NG proxy, then install Node.js 22, Homebrew (as non-root `brewuser`), OpenClaw (npm global), LXQt, TigerVNC, noVNC, Google Chrome, and the OpenClaw browser extension
7. **Configuration** — Import `openclaw.json` (from beside the script or the repository), inject Discord/Brave credentials and a generated gateway token, configure VNC password/xstartup, apply the noVNC auto-scaling patch, and set Chrome as the default browser
8. **Desktop integration** — Desktop shortcuts for onboarding wizard and dashboard
9. **Systemd services** — Three auto-starting services: `openclaw-gateway` (port 18789), `vncserver` (:1/5901), `novnc` (port 6080)
10. **Verification** — Check all services are active, print connection info

Key helper: `ct_exec()` wraps `pct exec $VMID -- bash -euo pipefail -c` for all in-container commands so failed installs stop the script instead of printing false success messages.

## Development Notes

- No build system, test suite, or linter — this is a standalone Bash script
- Uses `set -euo pipefail` for strict error handling
- All in-container operations use heredoc-embedded config files (systemd units, desktop files, wrapper scripts)
- Colorized output via `info()`, `ok()`, `warn()`, `err()`, `fatal()` helper functions
- Homebrew is installed under a dedicated `brewuser` account (non-root requirement); `/home/linuxbrew` is created and owned by that user, with a symlink at `/usr/local/bin/brew` for root access
- The noVNC auto-scaling patch modifies `/usr/share/novnc/app/ui.js` in-place via `sed`
- `openclaw.json` defines the model providers and agent settings; setup injects the prompted Discord and Brave credentials and the generated gateway token before pushing it into the container
- Auth token is generated with `openssl rand -hex 16`

## Testing Changes

There is no automated test infrastructure. To test changes, run the script on a Proxmox host:

```bash
bash setup-openclaw-lxc.sh
```

Verify by checking: container creation, all three systemd services running, noVNC web access, and OpenClaw dashboard reachability.

## Shell Style

- Bash with `set -euo pipefail`
- Double-quoted variables throughout
- Heredocs for multi-line content (both quoted `'EOF'` and unquoted `EOF` depending on variable expansion needs)
- `grep -v` to suppress noisy apt/install output
- Python3 one-liners for JSON parsing of Proxmox API output

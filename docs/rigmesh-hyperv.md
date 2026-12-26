# Running t3os with the Rigmesh Profile on Hyper-V

The opt-in `RIGMESH_PROFILE=1` build adds a dedicated Rigmesh worker environment on top of Ubuntu 26.04 while keeping stock `t3os` unchanged when `RIGMESH_PROFILE` is unset or `0`.

## What `RIGMESH_PROFILE=1` changes

- **Privacy default:** defaults `T3OS_INSTALL_PING=0` unless explicitly overridden (and `DO_NOT_TRACK=1` still disables it).
- **Stricter LAN firewall:** replaces `/etc/t3os/firewall.nft` with `firewall.rigmesh.nft`. Loopback (`lo`) and `tailscale0` remain open, while private LAN networks (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`, `fc00::/7`) reach only SSH (`22`), any explicitly configured `RIGMESH_ALLOWED_TCP` ports, and mDNS (`5353/udp`).
- **Unprivileged worker account:** creates a locked system user (`RIGMESH_USER`, default `rigmesh`, no `sudo`) with `/var/lib/rigmesh` (`0750`), `/var/lib/rigmesh/workspaces` (`0750`), `/var/lib/rigmesh/cache` (`0750`), and `/var/lib/rigmesh/identity` (`0700`).
- **Runtime & build toolchains:** installs `cmake`, `ninja-build`, `libsodium-dev`, `libvulkan-dev`, PHP `8.6` CLI (`curl`, `mbstring`, `openssl`, `sockets`, `sodium`, `zip`, `zlib` — via apt when available, otherwise built from official `php.net` SHA-256-verified source), and Composer 2 (SHA-384 verified).
- **Antigravity CLI (`agy`):** installs `agy` via `https://antigravity.google/cli/install.sh`, symlinks `~/.gemini/config/AGENTS.md` → `/etc/t3os/AGENTS.md`, registers the `desktop` MCP server in `~/.gemini/config/mcp_config.json`, adds `agy` to `t3os-update-agents`, and keeps `agy` processes protected from `t3os-space` sweeps.
- **Agent guidance:** appends `AGENTS.rigmesh.md` to `/etc/t3os/AGENTS.md`.

## 1. Build the ISO (Linux or WSL2)

`stick/build.sh` requires `xorriso`, `curl`, `python3`, and `ssh-keygen`. Create a private build config outside the repo (for example `~/.config/t3os/rigmesh.env`):

```sh
SSH_KEYS_FILE=/path/to/id_ed25519.pub
T3OS_USER=tester
T3OS_HOSTNAME=t3os-rigmesh
RIGMESH_PROFILE=1
RIGMESH_USER=rigmesh
# Optional comma-separated LAN TCP ports (1-65535) added to private_tcp:
# RIGMESH_ALLOWED_TCP=47820
```

Build the ISO:

```sh
T3OS_CONFIG=~/.config/t3os/rigmesh.env stick/build.sh
```

By default, `RIGMESH_PROFILE=1` validates that:
- `RIGMESH_PROFILE` is `0` or `1`
- `RIGMESH_USER` is a valid non-reserved Linux username distinct from `T3OS_USER`
- every entry in `RIGMESH_ALLOWED_TCP` is a numeric port between `1` and `65535`

## 2. Create and boot the Hyper-V Gen2 VM (Windows PowerShell)

Preview first with `-WhatIf` (no elevation required):

```powershell
.\tools\new-hyperv-vm.ps1 -VmName t3os-rigmesh -IsoPath 'D:\path\to\t3os-rigmesh.iso' -WhatIf
```

Create and start the VM (requires Hyper-V permissions):

```powershell
.\tools\new-hyperv-vm.ps1 -VmName t3os-rigmesh -IsoPath 'D:\path\to\t3os-rigmesh.iso' -DiskSizeGB 128 -MemoryStartupGB 8 -ProcessorCount 4 -SwitchName 'Default Switch' -Start
```

Notes:
- The helper refuses to overwrite an existing `.vhdx` and rejects physical disk paths.
- Firmware boot order puts the blank VHDX before the DVD drive so initial boot installs from the ISO and the subsequent reboot boots directly into the installed system.
- `stick/late.sh` matches Hyper-V synthetic NICs (`eth*`), so `Default Switch` DHCP works automatically.

## 3. Verify after first boot

1. Connect to the console: `vmconnect.exe localhost t3os-rigmesh`
2. Wait for `t3os: ready: ssh <user>@<host>`
3. Eject the ISO: `Set-VMDvdDrive -VMName t3os-rigmesh -Path $null`
4. SSH in and verify:

```sh
php -v
php -m
composer --version
agy --version
id rigmesh
sudo nft list table inet t3os
```

Run `agy` once over SSH (or on the agent screen) to complete Google sign-in, and verify MCP registration with `agy mcp list`. Then run `php components/rigmesh-env/bin/rigmesh-env doctor` inside your [Rigmesh](https://github.com/Valgorithms/rigmesh) checkout.

## Security and provenance rules

- Keep the Ed25519 identity (`0600`) under `/var/lib/rigmesh/identity` and `PathConfinement` jails under `/var/lib/rigmesh/workspaces`.
- Never store `.env`, production Discord tokens, SSIDs/BSSIDs, MAC/IP addresses, hostnames, or usernames in tracked files.
- Label benchmark outputs from this VM honestly as virtualized/VM Linux (and WSL2 runs as `wsl2`), never as bare-metal hardware.

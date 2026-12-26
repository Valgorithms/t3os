# Running t3os with the Rigmesh Profile on Hyper-V

The opt-in `RIGMESH_PROFILE=1` build adds a dedicated Rigmesh worker environment on top of Ubuntu 26.04 while keeping stock `t3os` unchanged when `RIGMESH_PROFILE` is unset or `0`.

## What `RIGMESH_PROFILE=1` changes

- **Privacy default:** defaults `T3OS_INSTALL_PING=0` unless explicitly overridden (and `DO_NOT_TRACK=1` still disables it).
- **Stricter LAN firewall:** replaces `/etc/t3os/firewall.nft` with `firewall.rigmesh.nft`. Loopback (`lo`) and `tailscale0` remain open, while private LAN networks (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`, `fc00::/7`) reach only SSH (`22`), Rigmesh RM01 TCP (`45120`), any explicitly configured `RIGMESH_ALLOWED_TCP` ports, and `private_udp` (`5353` mDNS, `45120` RM01 UDP, `45121` LAN discovery/PIN pairing).
- **Unprivileged worker account & systemd service:** creates a locked system user (`RIGMESH_USER`, default `rigmesh`, no `sudo`) with `/var/lib/rigmesh` (`0750`), `/var/lib/rigmesh/workspaces` (`0750`), `/var/lib/rigmesh/cache` (`0750`), `/var/lib/rigmesh/identity` (`0700`), and `/var/lib/rigmesh/state` (`0700`). Installs [Rigmesh](https://github.com/Valgorithms/rigmesh) to `/opt/rigmesh`, configures default remote-control preferences in `/var/lib/rigmesh/state/desktop_prefs.json`, and enables `rigmesh-worker.service` with the `rigmesh-ctl` wrapper.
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

Run `agy` once over SSH (or on the agent screen) to complete Google sign-in, and verify MCP registration with `agy mcp list`. Then check the worker service and run `rigmesh-ctl` against `/var/lib/rigmesh/state`:

```sh
sudo systemctl status rigmesh-worker
rigmesh-ctl identity
rigmesh-ctl peers --show-endpoints
```

### Pairing another device for remote control

`rigmesh-worker.service` listens on `45120/tcp` (RM01), `45120/udp` (RM01 UDP), and `45121/udp` (LAN discovery/PIN pairing), with `ai_autonomy_tier` defaulting to `full` in `/var/lib/rigmesh/state/desktop_prefs.json` (set to `operator`, `observe`, or `off` to restrict access; paired peers can always trigger `agent_estop`).

On the VM, open a timed 6-digit PIN pairing window attached to the running service:

```sh
rigmesh-ctl pair-lan --ttl 300
```

From another device on the same LAN or Tailscale network (with [Rigmesh](https://github.com/Valgorithms/rigmesh) installed):

```sh
php bin/rigmesh discover --target <vm-ip-or-tailscale-ip>
php bin/rigmesh pair-lan --join --target <vm-ip-or-tailscale-ip> --pin <6-digit-pin> --label <device-name>
```

For cross-subnet or offline pairing, exchange JSON bundles with `rigmesh-ctl pair-offer --endpoint <vm-ip>:45120` and `pair-accept`. When running on Hyper-V `Default Switch`, the host reaches the VM directly over the virtual NAT network; join Tailscale (or switch to an External Hyper-V vSwitch) so other LAN/remote devices can reach it.

### Automatic Tailscale configuration

`RIGMESH_PROFILE=1` enables `tailscaled.service` and `rigmesh-tailscale.service` (ordered before `rigmesh-worker.service`), reading defaults from `/etc/t3os/tailscale.env`:

```sh
RIGMESH_TAILSCALE_ACCEPT_DNS=true
RIGMESH_TAILSCALE_ACCEPT_ROUTES=false
RIGMESH_TAILSCALE_SSH=0
RIGMESH_TAILSCALE_SERVE_VNC=1
```

On boot, `/usr/local/sbin/t3os-tailscale-apply` configures `--operator`, `--auto-update`, `--accept-dns`, `--accept-routes`, optional `--ssh`, and optional `tailscale serve` on TCP `5999`, automatically reconnecting if the node was stopped. For zero-touch enrollment on new ISO builds, save a reusable Tailscale auth key or OAuth secret via `stick/secret.sh tailscale` and set `TS_AUTHKEY_FILE`. On an already-installed VM, either authenticate once interactively (`sudo tailscale up --operator=$USER`) or place an auth key in `/etc/t3os/tailscale-authkey` (`0600`) and run `sudo systemctl start t3os-tailscale`.

## Security and provenance rules

- Keep the Ed25519 identity and persistent state (`0600`) under `/var/lib/rigmesh/state` (and legacy keys under `/var/lib/rigmesh/identity`) and `PathConfinement` jails under `/var/lib/rigmesh/workspaces`.
- Never store `.env`, production Discord tokens, SSIDs/BSSIDs, MAC/IP addresses, hostnames, or usernames in tracked files.
- Label benchmark outputs from this VM honestly as virtualized/VM Linux (and WSL2 runs as `wsl2`), never as bare-metal hardware.

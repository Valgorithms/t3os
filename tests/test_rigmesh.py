"""Tests for the opt-in Rigmesh profile and Hyper-V VM helper.
Run: python3 -m unittest discover tests -p test_rigmesh.py"""

from __future__ import annotations

import hashlib
import ipaddress
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
STICK = ROOT / "stick"
STOCK_FIREWALL = STICK / "root/etc/t3os/firewall.nft"
RIGMESH_FIREWALL = STICK / "root/etc/t3os/firewall.rigmesh.nft"
RIGMESH_AGENTS = STICK / "root/etc/t3os/AGENTS.rigmesh.md"
RIGMESH_SCRIPT = STICK / "root/usr/local/lib/t3os/rigmesh.sh"
HYPERV_SCRIPT = ROOT / "tools/new-hyperv-vm.ps1"

ISO, LAYER = b"ubuntu", b"packages"
SOURCES = """sources:
- id: ubuntu-server-minimal
  path: ubuntu-server-minimal.squashfs
- id: ubuntu-server
  path: ubuntu-server-minimal.ubuntu-server.squashfs
  type: fsimage-layered
"""
XORRISO = """#!/bin/sh
while [ $# -gt 1 ]; do
  case $1 in -extract) cp "$HOME/sources" "$3" ;; -outdev) echo iso >"$2" ;; esac
  shift
done
"""

ISOLATED = ["unshare", "-Urnpf", "--mount-proc"]
INTERNET = {"203.0.113.1/24": "203.0.113.2/24", "2001:db8::1/64": "2001:db8::2/64", "fe80::1/64": "fe80::2/64"}
CONTAINER = {"198.51.100.1/24": "198.51.100.2/24"}

NFT_SCRIPT = r"""
set -eu
nft -f "$1"
nft -f "$1"
sysctl -qw net.ipv4.ip_forward=1 net.ipv6.conf.default.accept_dad=0
ip link set lo up
declare -A pid
at() { local name=$1; shift; nsenter -t "${pid[$name]}" -n "$@"; }
link() {
  unshare -n sleep 60 & pid[$1]=$!
  until [[ $(readlink /proc/$!/ns/net) != "$(readlink /proc/$$/ns/net)" ]]; do sleep 0.02; done
  at "$1" sysctl -qw net.ipv6.conf.default.accept_dad=0
  ip link add "$1" type veth peer name eth0 netns "${pid[$1]}"
  ip link set "$1" up
  at "$1" ip link set eth0 up
  for pair in $2; do
    ip addr add "${pair%=*}" dev "$1"
    at "$1" ip addr add "${pair#*=}" dev eth0
  done
}
link internet "$2"
link home "$3"
link container "$4"
at container ip route add default via 198.51.100.1
nft 'table ip nat { chain in { type nat hook prerouting priority dstnat; tcp dport 8080 dnat to 198.51.100.2:80; }; }'
serve='import socket, sys, threading
def serve(port):
    server = socket.create_server(("", port), family=socket.AF_INET6, dualstack_ipv6=True)
    while True: server.accept()[0].close()
for port in sys.argv[1:]: threading.Thread(target=serve, args=[int(port)]).start()'
python3 -c "$serve" 22 3000 &
at container python3 -c "$serve" 80 &
until [[ $(ss -Hltn | wc -l; at container ss -Hltn | wc -l) == $'2\n1' ]]; do sleep 0.05; done
open='import socket, sys
for target in sys.argv[2].split():
    host, port = target.split("/")
    try:
        socket.create_connection((host, int(port)), 2).close()
        print(sys.argv[1], target)
    except OSError: pass'
at internet python3 -c "$open" internet "$5"
at home python3 -c "$open" home "$6"
"""


def can_isolate() -> bool:
    if os.name == "nt":
        return False
    return all(map(shutil.which, ("unshare", "nsenter", "ip", "nft"))) and \
        subprocess.run(ISOLATED + ["nft", "list", "tables"], capture_output=True).returncode == 0


def find_powershell() -> str | None:
    return shutil.which("pwsh") or shutil.which("powershell")


class RigmeshStaticTests(unittest.TestCase):
    def test_firewall_template_restricts_private_networks(self):
        stock = STOCK_FIREWALL.read_text()
        rigmesh = RIGMESH_FIREWALL.read_text()
        self.assertIn("ip saddr @private4 accept", stock)
        self.assertNotIn("ip saddr @private4 accept", rigmesh)
        self.assertNotIn("ip6 saddr @private6 accept", rigmesh)
        self.assertIn("set private_tcp { type inet_service; flags interval; elements = { 22, 45120 } }", rigmesh)
        self.assertIn("set private_udp { type inet_service; flags interval; elements = { 5353, 45120, 45121 } }", rigmesh)
        self.assertIn("ip saddr @private4 meta l4proto tcp ct original proto-dst @private_tcp accept", rigmesh)
        self.assertIn("ip6 saddr @private6 meta l4proto tcp ct original proto-dst @private_tcp accept", rigmesh)
        self.assertIn("ip saddr @private4 meta l4proto udp ct original proto-dst @private_udp accept", rigmesh)
        self.assertIn("ip6 saddr @private6 meta l4proto udp ct original proto-dst @private_udp accept", rigmesh)
        self.assertIn('iifname { "lo", "tailscale0" } accept', rigmesh)

    def test_build_allows_rigmesh_config_keys(self):
        text = (STICK / "build.sh").read_text()
        for key in ("RIGMESH_PROFILE", "RIGMESH_USER", "RIGMESH_ALLOWED_TCP"):
            self.assertIn(f'"{key}"', text)

    def test_agents_and_script_hygiene(self):
        agents = RIGMESH_AGENTS.read_text()
        for expected in ("PHP `^8.6`", "/var/lib/rigmesh", "SharePolicy::localOnly()", "RIGMESH_PROFILE=1"):
            self.assertIn(expected, agents)
        script = RIGMESH_SCRIPT.read_text()
        forbidden_home = "/" + "home/rigmesh"
        self.assertNotIn(forbidden_home, script)
        self.assertNotIn(forbidden_home, agents)
        self.assertIn("/var/lib/rigmesh", script)
        self.assertIn('version_compare(PHP_VERSION, "8.6.0", "<")', script)
        self.assertIn('hash_file("sha384"', script)
        self.assertIn("rigmesh_build_php_from_source", script)
        self.assertIn("sha256sum", script)
        self.assertIn("www.php.net/releases/index.php?json&version=8.6", script)
        self.assertIn("rigmesh_antigravity", script)
        self.assertIn("https://antigravity.google/cli/install.sh", script)
        self.assertIn(".gemini/config/AGENTS.md", script)
        self.assertIn("desktop_mcp.py", script)
        self.assertIn("rigmesh_install_repo", script)
        self.assertIn("rigmesh_configure_service", script)
        self.assertIn("/var/lib/rigmesh/state", script)
        self.assertIn("rigmesh-worker.service", script)
        for ext in ("curl", "mbstring", "openssl", "sockets", "sodium", "zip", "zlib"):
            self.assertIn(f'"{ext}"', script)

        worker_unit = (STICK / "root/etc/systemd/system/rigmesh-worker.service").read_text()
        self.assertIn("ExecStart=/usr/local/bin/rigmesh-worker", worker_unit)
        self.assertIn("tailscaled.service", worker_unit)
        self.assertIn("rigmesh-tailscale.service", worker_unit)
        self.assertNotIn("User=rigmesh", worker_unit)
        self.assertNotIn("PrivateTmp=yes", worker_unit)

        ts_unit = (STICK / "root/etc/systemd/system/rigmesh-tailscale.service").read_text()
        self.assertIn("ExecStart=/usr/local/sbin/t3os-tailscale-apply", ts_unit)
        self.assertIn("Before=rigmesh-worker.service", ts_unit)

        ts_apply = (STICK / "root/usr/local/sbin/t3os-tailscale-apply").read_text()
        self.assertIn("RIGMESH_TAILSCALE_ACCEPT_DNS", ts_apply)
        self.assertIn("RIGMESH_TAILSCALE_SERVE_VNC", ts_apply)
        self.assertIn("tailscale set --auto-update", ts_apply)
        self.assertIn("/etc/t3os/tailscale-authkey", ts_apply)
        self.assertIn("rigmesh-tailscale.service", script)
        self.assertIn("/etc/t3os/tailscale.env", script)

        worker_bin = (STICK / "root/usr/local/bin/rigmesh-worker").read_text()
        self.assertIn("--build-allow-remote", worker_bin)
        self.assertIn("--discovery-port", worker_bin)

        ctl_bin = (STICK / "root/usr/local/bin/rigmesh-ctl").read_text()
        self.assertIn("--state-dir", ctl_bin)
        self.assertIn("runuser -u", ctl_bin)

        updater = (STICK / "root/usr/local/bin/t3os-update-agents").read_text()
        self.assertIn("$HOME/.local/bin/agy", updater)
        self.assertIn("update", updater)

        space = (STICK / "root/usr/local/bin/t3os-space").read_text()
        self.assertRegex(space, r'AGENTS\s*=\s*\{[^}]*"agy"')

    def test_hyperv_script_safety_and_syntax(self):
        text = HYPERV_SCRIPT.read_text()
        self.assertIn("SupportsShouldProcess = $true", text)
        self.assertIn("Refusing to overwrite existing VHDX", text)
        self.assertIn("PhysicalDrive", text)
        shell = find_powershell()
        if not shell:
            self.skipTest("needs PowerShell")
        parse_cmd = (
            "$tokens = $null; $errors = $null; "
            f"[System.Management.Automation.Language.Parser]::ParseFile('{HYPERV_SCRIPT}', [ref]$tokens, [ref]$errors) | Out-Null; "
            "if ($errors.Count -gt 0) { $errors | ForEach-Object { Write-Error $_.Message }; exit 1 }"
        )
        res = subprocess.run([shell, "-NoProfile", "-Command", parse_cmd], capture_output=True, text=True)
        self.assertEqual(res.returncode, 0, res.stderr)
        with tempfile.TemporaryDirectory() as tmp:
            iso = Path(tmp, "dummy.iso")
            iso.write_bytes(b"iso")
            vhdx = Path(tmp, "vm.vhdx")
            dry = subprocess.run(
                [shell, "-NoProfile", "-File", str(HYPERV_SCRIPT), "-IsoPath", str(iso), "-VhdxPath", str(vhdx), "-WhatIf"],
                capture_output=True, text=True,
            )
            self.assertEqual(dry.returncode, 0, dry.stdout + dry.stderr)
            self.assertFalse(vhdx.exists())
            vhdx.write_bytes(b"existing")
            refuse = subprocess.run(
                [shell, "-NoProfile", "-File", str(HYPERV_SCRIPT), "-IsoPath", str(iso), "-VhdxPath", str(vhdx), "-WhatIf"],
                capture_output=True, text=True,
            )
            self.assertNotEqual(refuse.returncode, 0)
            self.assertIn("existing VHDX", refuse.stdout + refuse.stderr)


@unittest.skipIf(os.name == "nt", "needs POSIX sh/bash")
class RigmeshBuildAndLateTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name).resolve()
        self.stick, self.cache = self.tmp / "stick", self.tmp / "stick/.cache"
        shutil.copytree(STICK, self.stick, ignore=shutil.ignore_patterns(".cache"))
        for name in ("bin", "docs", "README.md", "UPDATING.md"):
            (self.tmp / name).symlink_to(ROOT / name)
        (self.tmp / "VERSION").write_text(f"version=1.2.3\nstage=alpha\ncommit={'a' * 40}\n")
        build = self.stick / "build.sh"
        build.write_text(re.sub("(?m)^iso_sha256=.*", f"iso_sha256={hashlib.sha256(ISO).hexdigest()}", build.read_text()))
        self.cache.mkdir()
        (self.cache / "ubuntu-26.04-live-server-amd64.iso").write_bytes(ISO)
        (self.tmp / "sources").write_text(SOURCES)
        (self.tmp / "id.pub").write_text("ssh-ed25519 AAAA test\n")
        (self.tmp / "layer.squashfs").write_bytes(LAYER)
        (self.tmp / "path").mkdir()
        (self.tmp / "path/xorriso").write_text(XORRISO)
        (self.tmp / "path/xorriso").chmod(0o755)

    def run_build(self, **env):
        return subprocess.run(
            [self.stick / "build.sh"],
            capture_output=True,
            text=True,
            env={
                "PATH": f"{self.tmp}/path:{os.environ['PATH']}",
                "HOME": str(self.tmp),
                "T3OS_USER": "tester",
                "T3OS_TIMEZONE": "UTC",
                "SSH_KEYS_FILE": str(self.tmp / "id.pub"),
                "T3OS_LAYER": str(self.tmp / "layer.squashfs"),
                **env,
            },
        )

    def test_build_rigmesh_profile_defaults_and_validation(self):
        stock = self.run_build()
        self.assertEqual(stock.returncode, 0, stock.stderr)
        stock_settings = (self.cache / "stage/t3os/settings").read_text()
        self.assertIn("T3OS_INSTALL_PING=1\n", stock_settings)
        self.assertIn("RIGMESH_PROFILE=0\n", stock_settings)

        enabled = self.run_build(RIGMESH_PROFILE="1", RIGMESH_ALLOWED_TCP="47820,3773")
        self.assertEqual(enabled.returncode, 0, enabled.stderr)
        settings = (self.cache / "stage/t3os/settings").read_text()
        self.assertIn("T3OS_INSTALL_PING=0\n", settings)
        self.assertIn("RIGMESH_PROFILE=1\n", settings)
        self.assertIn("RIGMESH_USER=rigmesh\n", settings)
        self.assertIn("RIGMESH_ALLOWED_TCP=47820,3773\n", settings)

        for bad_env, needle in (
            ({"RIGMESH_PROFILE": "2"}, "RIGMESH_PROFILE must be 0 or 1"),
            ({"RIGMESH_PROFILE": "1", "RIGMESH_USER": "tester"}, "different from T3OS_USER"),
            ({"RIGMESH_PROFILE": "1", "RIGMESH_USER": "root"}, "reserves the user name"),
            ({"RIGMESH_PROFILE": "1", "RIGMESH_ALLOWED_TCP": "abc"}, "TCP port from 1 to 65535"),
            ({"RIGMESH_PROFILE": "1", "RIGMESH_ALLOWED_TCP": "99999"}, "TCP port from 1 to 65535"),
            ({"RIGMESH_PROFILE": "1", "RIGMESH_ALLOWED_TCP": "0"}, "TCP port from 1 to 65535"),
        ):
            with self.subTest(env=bad_env):
                res = self.run_build(**bad_env)
                self.assertNotEqual(res.returncode, 0)
                self.assertIn(needle, res.stderr)

    def run_late(self, settings: str) -> Path:
        root_dir = self.tmp / f"late-{hashlib.sha256(settings.encode()).hexdigest()[:8]}"
        cdrom = root_dir / "cdrom/t3os"
        target = root_dir / "target"
        (cdrom / "root").mkdir(parents=True)
        shutil.copytree(STICK / "root", cdrom / "root", dirs_exist_ok=True)
        (cdrom / "settings").write_text(settings)
        (cdrom / "build-id").write_text("20261226-000000\n")
        (cdrom / "history.jsonl").write_text("{}\n")
        (cdrom / "authorized_keys").write_text("ssh-ed25519 AAAA test\n")
        (cdrom / "ssh_host_ed25519_key").write_text("priv\n")
        (cdrom / "ssh_host_ed25519_key.pub").write_text("pub\n")
        (cdrom / "screen.sh").write_text("#!/bin/sh\n")
        (target / "etc/ssh").mkdir(parents=True)
        (target / "etc/netplan").mkdir(parents=True)
        (target / "etc/default/grub.d").mkdir(parents=True)
        (target / "boot/grub").mkdir(parents=True)
        (target / "etc/default/grub").write_text("")
        (target / "boot/grub/grub.cfg").write_text("")
        (root_dir / "bin").mkdir()
        curtin = root_dir / "bin/curtin"
        curtin.write_text("#!/bin/sh\nexit 0\n")
        curtin.chmod(0o755)
        late = (STICK / "late.sh").read_text()
        late = late.replace("src=/cdrom/t3os", f"src={cdrom}").replace("t=/target", f"t={target}")
        late_script = root_dir / "late.sh"
        late_script.write_text(late)
        res = subprocess.run(
            ["sh", str(late_script)],
            capture_output=True,
            text=True,
            env={"PATH": f"{root_dir}/bin:{os.environ['PATH']}"},
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        return target

    @unittest.skipUnless(sys.platform.startswith("linux"), "late.sh uses GNU install -D on Linux")
    def test_late_applies_rigmesh_profile_only_when_enabled(self):
        stock_target = self.run_late("T3OS_USER=tester\nRIGMESH_PROFILE=0\n")
        self.assertEqual((stock_target / "etc/t3os/firewall.nft").read_text(), STOCK_FIREWALL.read_text())
        self.assertNotIn("RIGMESH_PROFILE=1", (stock_target / "etc/t3os/AGENTS.md").read_text())

        rm_target = self.run_late("T3OS_USER=tester\nRIGMESH_PROFILE=1\nRIGMESH_USER=rigmesh\nRIGMESH_ALLOWED_TCP=47820,22\n")
        fw = (rm_target / "etc/t3os/firewall.nft").read_text()
        self.assertIn("set private_tcp { type inet_service; flags interval; elements = { 22, 45120, 47820 } }", fw)
        self.assertNotIn("ip saddr @private4 accept", fw)
        self.assertIn("Rigmesh worker profile", (rm_target / "etc/t3os/AGENTS.md").read_text())


@unittest.skipUnless(can_isolate(), "needs Linux with nftables and user namespaces")
class RigmeshFirewallTests(unittest.TestCase):
    def probe(self, rules_path: Path):
        sets = re.findall(r"set private[46] \{.*?elements = \{(.*?)\}", rules_path.read_text())
        nets = [ipaddress.ip_network(net.strip()) for part in sets for net in part.split(",")]
        self.assertEqual(len(nets), 4)
        home = {f"{net[1]}/{net.max_prefixlen - 8}": f"{net[2]}/{net.max_prefixlen - 8}" for net in nets}

        def targets(addresses):
            hosts = [a.split("/")[0] + ("%eth0" if a.startswith("fe80") else "") for a in addresses]
            return [f"{host}/{port}" for host in hosts for port in (22, 3000, 45120, *([] if ":" in host else [8080]))]

        nft_script = NFT_SCRIPT.replace('python3 -c "$serve" 22 3000 &', 'python3 -c "$serve" 22 3000 45120 &').replace(
            "$'2\\n1'", "$'3\\n1'"
        )
        links = [" ".join(map("=".join, side.items())) for side in (INTERNET, home, CONTAINER)]
        run = subprocess.run(
            ISOLATED + ["bash", "-c", nft_script, "bash", str(rules_path), *links,
                        " ".join(targets(INTERNET)), " ".join(targets(home))],
            capture_output=True, text=True, timeout=60,
        )
        opened = [line.split(" ", 1) for line in run.stdout.splitlines()]
        return opened, targets(INTERNET), targets(home), run.stderr

    def probe_udp(self, rules_path: Path):
        sets = re.findall(r"set private[46] \{.*?elements = \{(.*?)\}", rules_path.read_text())
        nets = [ipaddress.ip_network(net.strip()) for part in sets for net in part.split(",")]
        home = {f"{net[1]}/{net.max_prefixlen - 8}": f"{net[2]}/{net.max_prefixlen - 8}" for net in nets}
        udp_script = r"""
set -eu
nft -f "$1"
sysctl -qw net.ipv6.conf.default.accept_dad=0
ip link set lo up
declare -A pid
at() { local name=$1; shift; nsenter -t "${pid[$name]}" -n "$@"; }
link() {
  unshare -n sleep 60 & pid[$1]=$!
  until [[ $(readlink /proc/$!/ns/net) != "$(readlink /proc/$$/ns/net)" ]]; do sleep 0.02; done
  at "$1" sysctl -qw net.ipv6.conf.default.accept_dad=0
  ip link add "$1" type veth peer name eth0 netns "${pid[$1]}"
  ip link set "$1" up
  at "$1" ip link set eth0 up
  for pair in $2; do
    ip addr add "${pair%=*}" dev "$1"
    at "$1" ip addr add "${pair#*=}" dev eth0
  done
}
link internet "$2"
link home "$3"
python3 -c '
import socket, sys, threading
def serve(port):
    s = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
    s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
    s.bind(("", port))
    while True:
        data, addr = s.recvfrom(64)
        s.sendto(data, addr)
for p in sys.argv[1:]: threading.Thread(target=serve, args=[int(p)], daemon=True).start()
import time; time.sleep(5)
' 5353 45120 45121 9999 &
sleep 0.2
probe='import socket, sys
for target in sys.argv[2].split():
    host, port = target.split("/")
    fam = socket.AF_INET6 if ":" in host else socket.AF_INET
    s = socket.socket(fam, socket.SOCK_DGRAM)
    s.settimeout(0.4)
    try:
        s.sendto(b"ok", (host, int(port)))
        if s.recvfrom(16)[0] == b"ok": print(sys.argv[1], target)
    except OSError: pass
    finally: s.close()'
at internet python3 -c "$probe" internet "$4"
at home python3 -c "$probe" home "$5"
"""
        def targets(addresses):
            hosts = [a.split("/")[0] for a in addresses if not a.startswith("fe80")]
            return [f"{host}/{port}" for host in hosts for port in (5353, 45120, 45121, 9999)]

        links = [" ".join(map("=".join, side.items())) for side in (INTERNET, home)]
        run = subprocess.run(
            ISOLATED + ["bash", "-c", udp_script, "bash", str(rules_path), *links,
                        " ".join(targets(INTERNET)), " ".join(targets(home))],
            capture_output=True, text=True, timeout=60,
        )
        opened = [line.split(" ", 1) for line in run.stdout.splitlines()]
        return opened, targets(INTERNET), targets(home), run.stderr

    def test_default_rigmesh_firewall_allows_ssh_and_rigmesh_ports(self):
        opened, inet_targets, home_targets, err = self.probe(RIGMESH_FIREWALL)
        self.assertEqual([t for who, t in opened if who == "home"],
                         [t for t in home_targets if t.endswith(("/22", "/45120"))], err)
        self.assertEqual([t for who, t in opened if who == "internet"],
                         [t for t in inet_targets if t.endswith("/22")], err)

        u_opened, u_inet, u_home, u_err = self.probe_udp(RIGMESH_FIREWALL)
        self.assertEqual([t for who, t in u_opened if who == "home"],
                         [t for t in u_home if t.endswith(("/5353", "/45120", "/45121"))], u_err)
        self.assertEqual([t for who, t in u_opened if who == "internet"], [], u_err)

    def test_rigmesh_firewall_allows_opted_in_private_tcp_port(self):
        with tempfile.TemporaryDirectory() as tmp:
            custom = Path(tmp, "firewall.nft")
            updated = RIGMESH_FIREWALL.read_text().replace(
                "set private_tcp { type inet_service; flags interval; elements = { 22, 45120 } }",
                "set private_tcp { type inet_service; flags interval; elements = { 22, 45120, 3000 } }",
            )
            self.assertIn("elements = { 22, 45120, 3000 }", updated)
            custom.write_text(updated)
            opened, inet_targets, home_targets, err = self.probe(custom)
            self.assertEqual([t for who, t in opened if who == "home"],
                             [t for t in home_targets if t.endswith(("/22", "/45120", "/3000"))], err)
            self.assertEqual([t for who, t in opened if who == "internet"],
                             [t for t in inet_targets if t.endswith("/22")], err)


if __name__ == "__main__":
    unittest.main()

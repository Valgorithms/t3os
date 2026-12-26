# shellcheck shell=bash disable=SC2154 # $apt is defined by t3os-firstboot
# Opt-in Rigmesh worker provisioning, sourced by t3os-firstboot when
# RIGMESH_PROFILE=1. Expects $apt (apt-get command array) from t3os-firstboot.

rigmesh_user() {
  local ruser=${RIGMESH_USER:-rigmesh}
  if ! id -u "$ruser" >/dev/null 2>&1; then
    useradd --system --create-home --home-dir /var/lib/rigmesh \
      --shell /usr/sbin/nologin --user-group "$ruser"
  fi
  passwd -l "$ruser" >/dev/null 2>&1 || true
  gpasswd -d "$ruser" sudo >/dev/null 2>&1 || true
  install -d -m 0750 -o "$ruser" -g "$ruser" /var/lib/rigmesh
  install -d -m 0750 -o "$ruser" -g "$ruser" /var/lib/rigmesh/workspaces
  install -d -m 0750 -o "$ruser" -g "$ruser" /var/lib/rigmesh/cache
  install -d -m 0700 -o "$ruser" -g "$ruser" /var/lib/rigmesh/identity
  install -d -m 0700 -o "$ruser" -g "$ruser" /var/lib/rigmesh/state
}

rigmesh_toolchains() {
  "${apt[@]}" install cmake ninja-build libsodium-dev libvulkan-dev
}

rigmesh_php_ready() {
  command -v php >/dev/null 2>&1 || return 1
  php -r '
    if (version_compare(PHP_VERSION, "8.6.0", "<")) { exit(1); }
    $required = ["curl", "mbstring", "openssl", "sockets", "sodium", "zip", "zlib"];
    foreach ($required as $ext) {
      if (!extension_loaded($ext)) { exit(1); }
    }
  '
}

rigmesh_add_php_source() {
  apt-cache show php8.6-cli >/dev/null 2>&1 && return 0
  local suite=${RIGMESH_PHP_APT_SUITE:-}
  if [[ -z $suite && -r /etc/os-release ]]; then
    suite=$(. /etc/os-release && printf '%s' "${VERSION_CODENAME:-}")
  fi
  if [[ -z $suite ]]; then
    echo "rigmesh: cannot determine Ubuntu codename for PHP 8.6 PPA" >&2
    return 1
  fi
  "${apt[@]}" install ca-certificates curl gnupg
  install -d -m 0755 /etc/apt/keyrings
  local keyring=/etc/apt/keyrings/ondrej-php.gpg
  local key_tmp
  key_tmp=$(mktemp)
  if ! curl -fsSL "https://keyserver.ubuntu.com/pks/lookup?op=get&search=0xB8DC7E53946656EFBCE4C1DD71DAEAAB4AD4CAB6" -o "$key_tmp"; then
    rm -f "$key_tmp"
    return 1
  fi
  gpg --batch --yes --dearmor -o "$keyring" "$key_tmp"
  rm -f "$key_tmp"
  chmod 0644 "$keyring"
  cat >/etc/apt/sources.list.d/ondrej-php.sources <<EOF
Types: deb
URIs: https://ppa.launchpadcontent.net/ondrej/php/ubuntu/
Suites: $suite
Components: main
Signed-By: $keyring
EOF
  "${apt[@]}" update
}

rigmesh_install_composer() {
  if command -v composer >/dev/null 2>&1; then
    return 0
  fi
  (
    local tmp expected actual
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    expected=$(curl -fsSL https://composer.github.io/installer.sig | tr -d '[:space:]')
    if [[ ! $expected =~ ^[0-9a-fA-F]{96}$ ]]; then
      echo "rigmesh: invalid Composer installer signature" >&2
      exit 1
    fi
    curl -fsSL https://getcomposer.org/installer -o "$tmp/composer-setup.php"
    actual=$(php -r 'echo hash_file("sha384", $argv[1]);' "$tmp/composer-setup.php")
    if [[ ${actual,,} != "${expected,,}" ]]; then
      echo "rigmesh: Composer installer SHA-384 mismatch" >&2
      exit 1
    fi
    HOME="$tmp" COMPOSER_HOME="$tmp/composer" \
      php "$tmp/composer-setup.php" --install-dir=/usr/local/bin --filename=composer --2 --quiet
    test -x /usr/local/bin/composer
  )
}

rigmesh_build_php_from_source() {
  "${apt[@]}" install --no-install-recommends \
    autoconf bison re2c pkg-config libxml2-dev libsqlite3-dev libssl-dev \
    libcurl4-openssl-dev libonig-dev libzip-dev libgmp-dev libffi-dev \
    libsodium-dev zlib1g-dev xz-utils
  (
    local tmp meta filename sha256 src_dir
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    meta=$(curl -fsSL 'https://www.php.net/releases/index.php?json&version=8.6' | python3 -c '
import json, re, sys
data = json.load(sys.stdin)
sources = data.get("source", [])
chosen = None
for ext in (".tar.xz", ".tar.gz"):
    for item in sources:
        fn = item.get("filename", "")
        if fn.endswith(ext):
            chosen = (fn, item.get("sha256", ""))
            break
    if chosen:
        break
if not chosen:
    sys.exit("rigmesh: no PHP 8.6 source archive found in php.net release metadata")
fn, digest = chosen
if not re.fullmatch(r"php-8\.6\.[0-9]+\.tar\.(xz|gz)", fn):
    sys.exit(f"rigmesh: unexpected PHP archive name: {fn}")
if not re.fullmatch(r"[0-9a-f]{64}", digest.lower()):
    sys.exit(f"rigmesh: invalid PHP archive sha256 for {fn}")
print(f"{fn} {digest.lower()}")
')
    read -r filename sha256 <<<"$meta"
    echo "rigmesh: downloading $filename from php.net"
    curl -fsSL "https://www.php.net/distributions/$filename" -o "$tmp/$filename"
    echo "$sha256  $tmp/$filename" | sha256sum -c --quiet
    tar -xf "$tmp/$filename" -C "$tmp"
    src_dir="$tmp/${filename%.tar.*}"
    cd "$src_dir" || exit 1
    ./configure --prefix=/usr/local/lib/php-8.6 \
      --disable-cgi --disable-phpdbg \
      --with-config-file-path=/etc/php/8.6/cli \
      --with-config-file-scan-dir=/etc/php/8.6/cli/conf.d \
      --with-openssl --with-curl --with-zlib --with-zip --with-sodium \
      --with-gmp --with-ffi --enable-mbstring --enable-sockets \
      --enable-opcache --enable-pcntl --with-pdo-sqlite --with-sqlite3
    make -j"$(nproc)"
    make install
    install -d -m 0755 /etc/php/8.6/cli /etc/php/8.6/cli/conf.d
    ln -sf /usr/local/lib/php-8.6/bin/php /usr/local/bin/php
    ln -sf /usr/local/lib/php-8.6/bin/phpize /usr/local/bin/phpize
    ln -sf /usr/local/lib/php-8.6/bin/php-config /usr/local/bin/php-config
  )
}

rigmesh_php() {
  if ! rigmesh_php_ready; then
    rigmesh_add_php_source || true
    if apt-cache show php8.6-cli >/dev/null 2>&1; then
      "${apt[@]}" install php8.6-cli php8.6-curl php8.6-mbstring php8.6-zip php8.6-sqlite3 php8.6-gmp php8.6-xml
      if [[ -x /usr/bin/php8.6 ]]; then
        update-alternatives --set php /usr/bin/php8.6 >/dev/null 2>&1 || true
      fi
    else
      echo "rigmesh: php8.6-cli unavailable via apt; building PHP 8.6 from php.net source"
      rigmesh_build_php_from_source
    fi
  fi
  if ! rigmesh_php_ready; then
    echo "rigmesh: PHP >= 8.6.0 with required extensions is not available" >&2
    return 1
  fi
  rigmesh_install_composer
}

rigmesh_antigravity() {
  local target_user=${T3OS_USER:-${user:-}}
  if [[ -z $target_user && -r /etc/t3os/settings ]]; then
    # shellcheck disable=SC1091
    target_user=$(. /etc/t3os/settings && printf '%s' "${T3OS_USER:-}")
  fi
  if [[ -z $target_user ]]; then
    return 0
  fi
  local target_home
  target_home=$(getent passwd "$target_user" | cut -d: -f6)
  if [[ -z $target_home || ! -d $target_home ]]; then
    echo "rigmesh: home directory missing for $target_user" >&2
    return 1
  fi
  runuser -u "$target_user" -- env HOME="$target_home" USER="$target_user" \
    PATH="$target_home/.local/bin:/usr/local/bin:/usr/bin:/bin" \
    bash -lc 'command -v agy >/dev/null 2>&1 || curl -fsSL https://antigravity.google/cli/install.sh | bash'
  install -d -m 0700 -o "$target_user" -g "$target_user" "$target_home/.gemini" "$target_home/.gemini/config"
  ln -sfn /etc/t3os/AGENTS.md "$target_home/.gemini/config/AGENTS.md"
  chown -h "$target_user:$target_user" "$target_home/.gemini/config/AGENTS.md"
  python3 - "$target_home/.gemini/config/mcp_config.json" <<'PY'
import json
import os
import sys
from pathlib import Path

cfg = Path(sys.argv[1])
data = {}
if cfg.exists():
    raw = cfg.read_text().strip()
    if raw:
        data = json.loads(raw)
servers = data.setdefault("mcpServers", {})
servers["desktop"] = {
    "command": "/usr/bin/python3",
    "args": ["/usr/local/lib/t3os/desktop_mcp.py"],
}
cfg.write_text(json.dumps(data, indent=2) + "\n")
os.chmod(cfg, 0o600)
PY
  chown "$target_user:$target_user" "$target_home/.gemini/config/mcp_config.json"
}

rigmesh_install_repo() {
  local repo_dir=${RIGMESH_DIR:-/opt/rigmesh}
  local repo_url=${RIGMESH_REPO_URL:-https://github.com/Valgorithms/rigmesh.git}
  if [[ ! -d $repo_dir/.git ]]; then
    install -d -m 0755 "$repo_dir"
    git clone --recursive "$repo_url" "$repo_dir"
  fi
  if [[ ! -f $repo_dir/vendor/autoload.php ]]; then
    local tmp
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' RETURN
    (
      cd "$repo_dir" || exit 1
      HOME="$tmp" COMPOSER_HOME="$tmp/composer" \
        composer install --no-interaction --prefer-dist
    )
  fi
  chmod -R a+rX "$repo_dir"
  chmod 0755 "$repo_dir/bin/rigmesh"
}

rigmesh_configure_service() {
  local ruser=${RIGMESH_USER:-rigmesh}
  local state_dir=${RIGMESH_STATE_DIR:-/var/lib/rigmesh/state}
  local workspaces=${RIGMESH_WORKSPACES:-/var/lib/rigmesh/workspaces}
  install -d -m 0700 -o "$ruser" -g "$ruser" "$state_dir"
  local prefs="$state_dir/desktop_prefs.json"
  if [[ ! -f $prefs ]]; then
    cat >"$prefs" <<EOF
{
  "schema": "rigmesh.desktop_prefs.v1",
  "live_hid": true,
  "unattended_control": true,
  "lan_discovery_mode": "all",
  "auto_refresh_lan_endpoints": true,
  "ai_autonomy_tier": "full",
  "agent_allow_clipboard": true,
  "agent_file_root": "$workspaces",
  "agent_exec_allowlist": [
    "git", "php", "composer", "node", "npm", "python", "python3",
    "rg", "ls", "whoami", "cmake", "ninja", "ffmpeg", "ffprobe",
    "uname", "uptime", "df", "free"
  ]
}
EOF
    chown "$ruser:$ruser" "$prefs"
    chmod 0600 "$prefs"
  fi
  install -d -m 0755 /etc/systemd/system/rigmesh-worker.service.d
  cat >/etc/systemd/system/rigmesh-worker.service.d/10-user.conf <<EOF
[Service]
User=$ruser
Group=$ruser
EOF
  local ts_env=/etc/t3os/tailscale.env
  if [[ ! -f $ts_env ]]; then
    cat >"$ts_env" <<EOF
# Runtime Tailscale configuration applied by rigmesh-tailscale.service on boot.
RIGMESH_TAILSCALE_ACCEPT_DNS=true
RIGMESH_TAILSCALE_ACCEPT_ROUTES=false
RIGMESH_TAILSCALE_SSH=0
RIGMESH_TAILSCALE_SERVE_VNC=1
EOF
    chmod 0644 "$ts_env"
  fi
  if [[ -d /run/systemd/system ]]; then
    systemctl daemon-reload
    systemctl enable --now tailscaled.service >/dev/null 2>&1 || true
    systemctl enable --now rigmesh-tailscale.service
    systemctl enable --now rigmesh-worker.service
  fi
}

rigmesh_setup() {
  rigmesh_user
  rigmesh_toolchains
  rigmesh_php
  rigmesh_antigravity
  rigmesh_install_repo
  rigmesh_configure_service
}

rigmesh_firstboot_step() {
  local stamp="$state/rigmesh_setup.done"
  local log="$state/rigmesh_setup.log"
  if [[ -e $stamp ]]; then
    finished+=("installing Rigmesh runtime")
    return 0
  fi
  status "installing Rigmesh runtime"
  if (set -o pipefail; rigmesh_setup 2>&1 | tee "$log"); then
    sync
    touch "$stamp"
    finished+=("installing Rigmesh runtime")
  else
    failed+=(rigmesh_setup)
  fi
}

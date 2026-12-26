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
    php "$tmp/composer-setup.php" --install-dir=/usr/local/bin --filename=composer --2 --quiet
  )
}

rigmesh_php() {
  if ! rigmesh_php_ready; then
    rigmesh_add_php_source
    "${apt[@]}" install php8.6-cli php8.6-curl php8.6-mbstring php8.6-zip php8.6-sqlite3 php8.6-gmp php8.6-xml
    if [[ -x /usr/bin/php8.6 ]]; then
      update-alternatives --set php /usr/bin/php8.6 >/dev/null 2>&1 || true
    fi
  fi
  if ! rigmesh_php_ready; then
    echo "rigmesh: PHP >= 8.6.0 with required extensions is not available" >&2
    return 1
  fi
  rigmesh_install_composer
}

rigmesh_setup() {
  rigmesh_user
  rigmesh_toolchains
  rigmesh_php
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

#!/usr/bin/env bash
# Turn a fresh Ubuntu 24.04 / Debian 12 machine into a Kempu dev server.
# Run ONCE, as root, by the one command the console shows; it is
# also what prepare-windows.ps1 (inside a WSL distro) and prepare-macos.sh
# (inside a Lima VM) run.
#
#   DEVSRV_ENROL=<base64url> prepare-linux.sh
#   printf '%s\n' "$DEVSRV_ENROL" | prepare-linux.sh --enrol-from-stdin
#
# DEVSRV_ENROL is base64url JSON from the console:
#   {"slug","tskey","code","peers":[{"slug","tailnet_ip"}],"release_repo"}
# tskey (a single-use Tailscale auth key) and code (the join code) are
# credentials that expire after 30 minutes. They never travel in argv, are read
# once, kept in shell variables (never exported), and are never printed.
#
# What it does, each step idempotent, in this order:
#   1. checks: root, Ubuntu 24.04 / Debian 12, amd64 / arm64, systemd, no pin
#      that is still a placeholder, the input parses
#   2. packages: git rsync jq curl cron unzip openssh-client python3, Docker CE
#      (Docker's apt repo, key fingerprint pinned), Tailscale (its stable apt
#      repo, key fingerprint pinned)
#   3. user `devsrv` (reused if present), group docker, crontab allowed, no sudo;
#      `devsrv-ddev` on every user's PATH (/usr/local/bin), where any login may
#      ask `--where` and only devsrv may run a project's commands
#   4. Terraform, pinned by version and SHA-256 per architecture, into S/bin
#   5. tailscale up (tag:devsrv-host, Tailscale SSH, hostname = slug)
#   6. join: POST /api/peer/join on a peer's gate; the bundle goes to S/secrets
#      and S/server.json
#   7. S/release/allowed_signers and known_hosts (pinned here, not fetched)
#   8. clone of the release repo with the deploy key; the updater from the
#      highest server-<n> tag, signature verified, into S/bin with its crontab
#      entry (so a first release that fails is retried); the updater's first run.
#      Exit 75 when the server joined but that first release did not apply.
#
# What it never does: print or log a credential, put one in argv or in a file
# outside S/secrets (the auth key lives 0600 in a tmpfs directory until
# `tailscale up` returns), open a port (no firewall change; nothing listens
# publicly that Docker and the later releases do not publish themselves), or
# grant devsrv sudo. The one sudoers rule it writes lets other logins run
# `devsrv-ddev --where` AS devsrv, never anything as root.
#
# Its tests source this file and run main
# against a fake root with every external command stubbed. DEVSRV_TEST=1 plus
# DEVSRV_TEST_ROOT=<dir> redirect filesystem writes and skip the root check; the
# script says so loudly on stderr when they are set. Never set them on a server.
set -euo pipefail
umask 022

# ---------------------------------------------------------------------------
# Pins. A value containing PLACEHOLDER makes the script refuse to run.
# ---------------------------------------------------------------------------
DOCKER_SIGNER_FPR=9DC858229FC7DD38854AE2D88D81803C0EBFCD88 # Docker Release (CE deb)
TAILSCALE_SIGNER_FPR=2596A99EAAB33821893C0A79458CA832957F5868 # Tailscale Inc. (Package repository signing key)

# Terraform 1.17.2, released 2026-11-11 (28 days old on 2026-12-09). SHA-256s are
# the ones in https://releases.hashicorp.com/terraform/1.17.2/terraform_1.17.2_SHA256SUMS.
TERRAFORM_VERSION=1.17.2
# shellcheck disable=SC2034 # read as ${!name}
TERRAFORM_SHA256_amd64=e6f16b2f0b137ee5729caa8c4e79a3bae4ee261acd198a1fcfa8584a6296605b
# shellcheck disable=SC2034 # read as ${!name}
TERRAFORM_SHA256_arm64=858e08c181a76b6b223e8c767a8e983922eebe2d062db949a2de66ce040c368c

# The public half of the key the DEVSRV pipeline "Server release" signs tags
# with. Written to S/release/allowed_signers by this script and never by a
# release. REPLACE the placeholder with the real line (`ssh-keygen -y` of the
# signing key, prefixed with the principal and namespaces="git") and commit it
# before the console's command points at this file.
ALLOWED_SIGNERS_LINE='devsrv-release namespaces="git" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINPk6/du7Eysf0rCoQm0RxUNgFV3Tf5PUjRUUXyrybJg'

# GitHub's published SSH host keys (https://api.github.com/meta, ssh_keys).
# Fingerprints for a human to compare: SHA256:+DiY3wvvV6TuJJhbpZisF/zLDA0zPMSvHdkr4UvCOqU
# (ed25519), SHA256:p2QAMXNIC1TJYWeIOttrVc98/R1BUFWu3/LiyKgUfQM (ecdsa),
# SHA256:uNiVztksCsDhcc0u9e8BujQXVUpKZIDTMczCvj3tD2s (rsa).
GITHUB_KNOWN_HOSTS='github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl
github.com ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBEmKSENjQEezOmxkZMy7opKgwFB9nkt5YRrYMjNuG5N87uRgg6CLrbo5wAdT/y6v0mKV0U2w0WZ2YB/++Tpockg=
github.com ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQCj7ndNxQowgcQnjshcLrqPEiiphnt+VTTvDP6mHBL9j1aNUkY4Ue1gvwnGLVlOhGeYrnZaMgRK6+PKCUXaDbC7qtbW8gIkhL7aGCsOr/C56SJMy/BCZfxd1nWzAOxSDPgVsmerOBYfNqltV9/hWCqBywINIR+5dIg6JTJ72pcEpEjcYgXkE2YEFXV1JHnsKgbLWNlhScqb2UmyRkQyytRLtL+38TGxkxCflmO+5Z8CSSNY7GidjMIZ7Q4zMjA2n1nGrlTDkzwDCsw+wqFPGQA179cnfGWOWRVruj16z6XyvxvjJwbz0wQZ75XK5tKSb7FNyeIEs4TT4jk+S4dhPeAUC5y+bDYirYgM4GC7uEnztnZyaVWQ7B381AK4Qdrwt51ZqExKbQpTUNn+EjqoTwvqNj4kqx5QUCI0ThS/YkOxJCXmPUWZbhjpCg56i+2aB6CmK2JGhn57K5mj0MNdBXA4/WnwH6XoPWJzK5Nyu2zB3nAZp+S5hpQs+p1vN1/wsjk='

SERVER_USER=devsrv
PEER_GATE_PORT=18445
CONSOLE_PROJECT=devsrv-admin

say() { printf '%s\n' "$*"; }
note() { printf 'prepare: %s\n' "$*"; }
die() { printf 'prepare: FAIL %s\n' "$1" >&2; exit "${2:-1}"; }

# Credentials from DEVSRV_ENROL; set by parse_enrol, used by redact.
ENROL_TSKEY=
ENROL_CODE=
ENROL_SLUG=
ENROL_REPO=
PEERS=()

# redact TEXT: TEXT with the auth key and join code blanked, for any message
# that quotes another program's output.
redact() {
  local s=$1
  [ -z "$ENROL_TSKEY" ] || s=${s//"$ENROL_TSKEY"/[redacted]}
  [ -z "$ENROL_CODE" ] || s=${s//"$ENROL_CODE"/[redacted]}
  printf '%s' "$s"
}

# mode_of PATH: octal permission bits (GNU, then BSD stat).
mode_of() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }

# ---------------------------------------------------------------------------
# Paths. R is empty on a real run.
# ---------------------------------------------------------------------------
R=
TEST=0
init_paths() {
  if [ -n "${DEVSRV_TEST:-}" ] || [ -n "${DEVSRV_TEST_ROOT:-}" ]; then
    if [ "${DEVSRV_TEST:-}" != 1 ] || [ -z "${DEVSRV_TEST_ROOT:-}" ]; then
      die "DEVSRV_TEST=1 and DEVSRV_TEST_ROOT must be set together, or neither (they are for the tests only)"
    fi
    R=${DEVSRV_TEST_ROOT%/}
    TEST=1
    printf 'prepare: TEST MODE, writing under %s. Never set DEVSRV_TEST on a server.\n' "$R" >&2
  fi
  OS_RELEASE=$R/etc/os-release
  DOCKER_KEYRING=$R/etc/apt/keyrings/docker.gpg
  DOCKER_LIST=$R/etc/apt/sources.list.d/docker.list
  TAILSCALE_KEYRING=$R/usr/share/keyrings/tailscale-archive-keyring.gpg
  TAILSCALE_LIST=$R/etc/apt/sources.list.d/tailscale.list
  CRON_ALLOW=$R/etc/cron.allow
  CRON_DENY=$R/etc/cron.deny
  RUN_DIR=$R/run
  PATH_CMD=$R/usr/local/bin/devsrv-ddev
  SUDOERS_FILE=$R/etc/sudoers.d/kempu-devsrv-ddev
}

# ---------------------------------------------------------------------------
# 1. Checks
# ---------------------------------------------------------------------------
check_root() {
  [ "$TEST" = 1 ] && return 0
  [ "$(id -u)" -eq 0 ] || die "run as root (sudo --preserve-env=DEVSRV_ENROL bash prepare-linux.sh)"
}

# Sets OS_ID, OS_CODENAME, ARCH. Refuses everything else by name.
check_platform() {
  [ -r "$OS_RELEASE" ] || die "cannot read /etc/os-release, so cannot tell which system this is"
  local ID='' VERSION_ID='' VERSION_CODENAME='' PRETTY_NAME=''
  # shellcheck disable=SC1090
  . "$OS_RELEASE"
  case "$ID:$VERSION_ID" in
    ubuntu:24.04) OS_CODENAME=noble ;;
    debian:12) OS_CODENAME=bookworm ;;
    *) die "this system is ${PRETTY_NAME:-unknown}; only Ubuntu 24.04 and Debian 12 are supported" ;;
  esac
  [ "${VERSION_CODENAME:-}" = "$OS_CODENAME" ] || die "this system reports codename '${VERSION_CODENAME:-}', expected $OS_CODENAME"
  OS_ID=$ID
  OS_VERSION=$VERSION_ID
  ARCH=$(dpkg --print-architecture)
  case "$ARCH" in
    amd64 | arm64) ;;
    *) die "architecture $ARCH is not supported; only amd64 and arm64 are" ;;
  esac
  if [ "$TEST" != 1 ] && [ ! -d /run/systemd/system ]; then
    die "systemd is not running. On WSL enable it in /etc/wsl.conf ([boot] systemd=true) and restart the distro"
  fi
}

# Every pin this run depends on must be real.
check_pins() {
  local bad=() v
  local tf_sha_var="TERRAFORM_SHA256_$ARCH"
  for v in DOCKER_SIGNER_FPR TAILSCALE_SIGNER_FPR TERRAFORM_VERSION "$tf_sha_var" ALLOWED_SIGNERS_LINE GITHUB_KNOWN_HOSTS; do
    case "${!v}" in
      *PLACEHOLDER* | '') bad+=("$v") ;;
    esac
  done
  [ ${#bad[@]} -eq 0 ] || die "refusing to run: still a placeholder or empty: ${bad[*]}. A pin must hold its real value first (see the top of this script)"
}

# base64url -> text on stdout; nothing is echoed on error.
b64url_decode() {
  local s=${1//[$'\n\r ']/}
  s=${s//-/+}
  s=${s//_//}
  case $(( ${#s} % 4 )) in
    2) s+='==' ;;
    3) s+='=' ;;
    1) return 1 ;;
  esac
  printf '%s' "$s" | base64 -d 2>/dev/null
}

# parse_enrol RAW: fills ENROL_* and PEERS. Validates every value that later
# becomes part of a path, a URL, a hostname or a command.
parse_enrol() {
  local raw=$1 json line
  [ -n "$raw" ] || die "DEVSRV_ENROL is empty. Use the command the console shows for this server"
  json=$(b64url_decode "$raw") || die "DEVSRV_ENROL is not base64url"
  printf '%s' "$json" | jq -e 'type == "object"' >/dev/null 2>&1 || die "DEVSRV_ENROL is not a JSON object"
  ENROL_SLUG=$(printf '%s' "$json" | jq -r '.slug // empty')
  ENROL_TSKEY=$(printf '%s' "$json" | jq -r '.tskey // empty')
  ENROL_CODE=$(printf '%s' "$json" | jq -r '.code // empty')
  ENROL_REPO=$(printf '%s' "$json" | jq -r '.release_repo // empty')
  PEERS=()
  while IFS= read -r line; do
    [ -z "$line" ] || PEERS+=("$line")
  done < <(printf '%s' "$json" | jq -r '(.peers // [])[] | "\(.slug) \(.tailnet_ip)"' 2>/dev/null || true)
  json=

  [[ $ENROL_SLUG =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || die "DEVSRV_ENROL: slug is missing or not a DNS label"
  [ -n "$ENROL_TSKEY" ] || die "DEVSRV_ENROL: tskey is missing"
  [ -n "$ENROL_CODE" ] || die "DEVSRV_ENROL: code is missing"
  [[ $ENROL_REPO =~ ^git@github\.com:[A-Za-z0-9._-]+/[A-Za-z0-9._-]+\.git$ ]] \
    || die "DEVSRV_ENROL: release_repo must be a git@github.com:<owner>/<repo>.git address"
  [ ${#PEERS[@]} -gt 0 ] || die "DEVSRV_ENROL: peers is empty, so there is no console to join"
  local p
  for p in "${PEERS[@]}"; do
    [[ $p =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\ ([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "DEVSRV_ENROL: a peer entry is not a slug and an IPv4 address"
    # The join code travels in plain HTTP, so only inside the tailnet's WireGuard
    # tunnel: a peer must be a Tailscale address (100.64.0.0/10).
    [[ ${p#* } =~ ^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.[0-9]{1,3}\.[0-9]{1,3}$ ]] \
      || die "DEVSRV_ENROL: peer address ${p#* } is not a tailnet address (100.64.0.0/10); the join code is not sent anywhere else"
  done
}

# ---------------------------------------------------------------------------
# 2. Packages
# ---------------------------------------------------------------------------
APT_ENV=(DEBIAN_FRONTEND=noninteractive)
apt_install() { env "${APT_ENV[@]}" apt-get install -y -q -o DPkg::Lock::Timeout=300 "$@"; }
apt_update() { env "${APT_ENV[@]}" apt-get update -q -o DPkg::Lock::Timeout=300; }

# key_fprs FILE: V4 fingerprint of every primary key in a binary keyring, one
# per line, or MALFORMED. Same parser as tailscale-apt.sh (no gpg needed).
key_fprs() {
  [ -f "$1" ] || return 0
  python3 -I - "$1" <<'PY' 2>/dev/null || true
import hashlib, sys
d = open(sys.argv[1], "rb").read(); i = 0
bad = False
while i < len(d):
    b = d[i]
    if not b & 0x80: bad = True; break
    if b & 0x40:
        tag = b & 0x3f; l = d[i+1]
        if l < 192: hl = 2
        elif l < 224: l = ((l - 192) << 8) + d[i+2] + 192; hl = 3
        else: l = int.from_bytes(d[i+2:i+6], "big"); hl = 6
    else:
        tag = (b >> 2) & 0xf; lt = b & 3
        hl = {0: 2, 1: 3, 2: 5}[lt]; l = int.from_bytes(d[i+1:i+hl], "big")
    body = d[i+hl:i+hl+l]
    if tag == 6 and body[:1] == b"\x04":
        print(hashlib.sha1(b"\x99" + len(body).to_bytes(2, "big") + body).hexdigest().upper())
    i += hl + l
if bad or i != len(d) or not d: print("MALFORMED")
PY
}

# dearmor IN OUT: ASCII-armoured OpenPGP key to binary (no gpg on a fresh box).
dearmor() { awk '/^$/ { b = 1; next } /^=/ { b = 0 } /^-----/ { next } b' "$1" | base64 -d > "$2"; }

# install_repo KEYURL ARMORED(1|0) KEYRING FPR LIST LINE: download the key, require
# EXACTLY the pinned fingerprint, install keyring and source line when they differ.
install_repo() {
  local url=$1 armored=$2 keyring=$3 fpr=$4 list=$5 line=$6 tmp
  tmp=$(mktemp -d "$TMP/repo.XXXXXX")
  curl -fsSL --proto '=https' --tlsv1.2 -m 60 -o "$tmp/key" "$url" || die "downloading $url failed"
  if [ "$armored" = 1 ]; then dearmor "$tmp/key" "$tmp/key.gpg" || die "$url is not an armored key"; else mv "$tmp/key" "$tmp/key.gpg"; fi
  [ "$(key_fprs "$tmp/key.gpg")" = "$fpr" ] || die "the key at $url is not exactly $fpr: $(key_fprs "$tmp/key.gpg" | tr '\n' ' ')"
  mkdir -p "$(dirname "$keyring")" "$(dirname "$list")"
  if ! cmp -s "$tmp/key.gpg" "$keyring"; then install -m 0644 "$tmp/key.gpg" "$keyring"; note "keyring installed ($fpr)"; fi
  if [ "$(cat "$list" 2>/dev/null || true)" != "$line" ]; then printf '%s\n' "$line" > "$list"; chmod 0644 "$list"; note "source written: $line"; fi
}

install_packages() {
  note "installing base packages"
  apt_update
  apt_install ca-certificates curl git rsync jq cron unzip openssh-client python3 util-linux sudo

  install_repo "https://download.docker.com/linux/$OS_ID/gpg" 1 "$DOCKER_KEYRING" "$DOCKER_SIGNER_FPR" "$DOCKER_LIST" \
    "deb [arch=$ARCH signed-by=${DOCKER_KEYRING#"$R"}] https://download.docker.com/linux/$OS_ID $OS_CODENAME stable"
  install_repo "https://pkgs.tailscale.com/stable/$OS_ID/$OS_CODENAME.noarmor.gpg" 0 "$TAILSCALE_KEYRING" "$TAILSCALE_SIGNER_FPR" "$TAILSCALE_LIST" \
    "deb [signed-by=${TAILSCALE_KEYRING#"$R"}] https://pkgs.tailscale.com/stable/$OS_ID $OS_CODENAME main"
  apt_update
  apt_install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin tailscale
  systemctl enable --now docker
  systemctl enable --now tailscaled
  systemctl enable --now cron
}

# ---------------------------------------------------------------------------
# 3. The server user
# ---------------------------------------------------------------------------
H=
S=
setup_user() {
  if id -u "$SERVER_USER" >/dev/null 2>&1; then
    note "user $SERVER_USER exists; reusing it"
  else
    useradd --create-home --shell /bin/bash --user-group "$SERVER_USER"
    note "user $SERVER_USER created"
  fi
  if id -nG "$SERVER_USER" | tr ' ' '\n' | grep -qxE 'sudo|admin|wheel'; then
    die "user $SERVER_USER is in a sudo group; a server user has no sudo after prepare (gpasswd -d $SERVER_USER sudo)"
  fi
  id -nG "$SERVER_USER" | tr ' ' '\n' | grep -qx docker || usermod -aG docker "$SERVER_USER"

  if [ "$TEST" = 1 ]; then H=$R/home/$SERVER_USER; mkdir -p "$H"; else H=$(getent passwd "$SERVER_USER" | cut -d: -f6); fi
  if [ -z "$H" ] || [ ! -d "$H" ]; then die "cannot find the home directory of $SERVER_USER"; fi
  S=$H/.local/share/kempu-devsrv

  # A crontab must be allowed: the host ticks and the updater run from it.
  if [ -f "$CRON_ALLOW" ] && ! grep -qxF "$SERVER_USER" "$CRON_ALLOW"; then
    printf '%s\n' "$SERVER_USER" >> "$CRON_ALLOW"
    note "added $SERVER_USER to cron.allow"
  fi
  if [ -f "$CRON_DENY" ] && grep -qxF "$SERVER_USER" "$CRON_DENY"; then
    local t; t=$(mktemp "$TMP/crondeny.XXXXXX")
    grep -vxF "$SERVER_USER" "$CRON_DENY" > "$t" || true
    cat "$t" > "$CRON_DENY"
    note "removed $SERVER_USER from cron.deny"
  fi

  mkdir -p "$S/bin" "$S/secrets" "$S/release"
  chmod 0700 "$S/secrets"
  fix_owner "$H/.local"
}

# install_path_cmd: /usr/local/bin/devsrv-ddev, so a project lookup works for
# whoever SSHes in (a Lima guest login, a WSL distro's own user), not only for
# the server user, whose copy is S/bin/devsrv-ddev (written by every release).
# The server user gets that script itself. Any other login may ask only
# `--where <name>`, which runs AS the server user through one sudoers rule:
# that answer names the server user (the console's record of this server), so
# a client follows a project to the account that owns it, never to the login
# that asked. A project's own commands stay with the server user — running
# them as it would make every login on the machine docker-equivalent.
install_path_cmd() {
  local target=$H/.local/share/kempu-devsrv/bin/devsrv-ddev t
  # Both go into sudoers, where , : = \ and spaces are syntax.
  [[ ${target#"$R"} =~ ^/[A-Za-z0-9._/-]+$ ]] || die "the home directory of $SERVER_USER ('${H#"$R"}') has characters a sudoers rule cannot hold"
  [[ $SERVER_USER =~ ^[a-z_][a-z0-9_-]*$ ]] || die "server user '$SERVER_USER' cannot be named in a sudoers rule"
  target=${target#"$R"}
  mkdir -p "${PATH_CMD%/*}" "${SUDOERS_FILE%/*}"

  t=$(mktemp "$TMP/path-cmd.XXXXXX")
  cat > "$t" <<EOF
#!/bin/sh
# devsrv-ddev for every login on this server. Written by prepare-linux.sh; a
# new run of the server's setup command rewrites it.
# $SERVER_USER runs the script itself; any other login may only ask where a
# project runs (--where <name>), answered as $SERVER_USER.
owner=$SERVER_USER
cmd=$target
if [ "\$(id -un)" = "\$owner" ]; then exec "\$cmd" "\$@"; fi
if [ "\${1:-}" = --where ] && [ \$# -eq 2 ]; then exec sudo -n -u "\$owner" "\$cmd" --where "\$2"; fi
echo "devsrv-ddev: as \$(id -un) only 'devsrv-ddev --where <name>' answers here; a project's commands run as \$owner (ssh \$owner@<this server>)" >&2
exit 2
EOF
  install -m 0755 "$t" "$PATH_CMD"

  t=$(mktemp "$TMP/sudoers.XXXXXX")
  cat > "$t" <<EOF
# Written by prepare-linux.sh: any login may ask $SERVER_USER's devsrv-ddev
# where a project runs (/usr/local/bin/devsrv-ddev --where <name>). Nothing else.
ALL ALL=($SERVER_USER) NOPASSWD: $target --where *
EOF
  chmod 0440 "$t"
  visudo -cqf "$t" >/dev/null || die "visudo refused the sudoers rule for devsrv-ddev; nothing was installed"
  install -m 0440 "$t" "$SUDOERS_FILE"
  note "devsrv-ddev is on every user's PATH (--where for any login)"
}

# fix_owner DIR: devsrv owns everything under DIR except the two pinned files
# (root-owned, and immutable once written). Skipped in the tests.
fix_owner() {
  [ "$TEST" = 1 ] && return 0
  find "$1" \( -path "$S/release/allowed_signers" -o -path "$S/release/known_hosts" \) -prune \
    -o -exec chown -h "$SERVER_USER:$SERVER_USER" {} +
}

# as_devsrv CMD...: run as the server user with its own HOME.
as_devsrv() {
  if [ "$TEST" = 1 ]; then
    HOME=$H "$@"
  else
    runuser -u "$SERVER_USER" -- env HOME="$H" USER="$SERVER_USER" LOGNAME="$SERVER_USER" PATH="$S/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" "$@"
  fi
}

# ---------------------------------------------------------------------------
# 4. Terraform
# ---------------------------------------------------------------------------
install_terraform() {
  local want="Terraform v$TERRAFORM_VERSION" sha_var="TERRAFORM_SHA256_$ARCH" have=
  local sha=${!sha_var}
  if [ -x "$S/bin/terraform" ]; then have=$("$S/bin/terraform" version 2>/dev/null | head -1 || true); fi
  if [ "$have" = "$want" ]; then note "terraform $TERRAFORM_VERSION already installed"; return 0; fi
  local zip="$TMP/terraform.zip"
  curl -fsSL --proto '=https' --tlsv1.2 -m 300 -o "$zip" \
    "https://releases.hashicorp.com/terraform/$TERRAFORM_VERSION/terraform_${TERRAFORM_VERSION}_linux_${ARCH}.zip" \
    || die "downloading terraform $TERRAFORM_VERSION failed"
  [ "$(sha256sum "$zip" | cut -d' ' -f1)" = "$sha" ] || die "terraform $TERRAFORM_VERSION ($ARCH) does not match the pinned SHA-256; not installing it"
  unzip -p "$zip" terraform > "$TMP/terraform"
  install -m 0755 "$TMP/terraform" "$S/bin/terraform"
  note "terraform $TERRAFORM_VERSION installed (SHA-256 verified)"
}

# ---------------------------------------------------------------------------
# 5. Tailscale
# ---------------------------------------------------------------------------
ts_json() { tailscale status --json --peers=false 2>/dev/null || true; }

tailscale_join() {
  local st name tags
  st=$(ts_json)
  if [ "$(printf '%s' "$st" | jq -r '.BackendState // empty' 2>/dev/null)" = Running ]; then
    name=$(printf '%s' "$st" | jq -r '(.Self.DNSName // "") | split(".")[0]')
    tags=$(printf '%s' "$st" | jq -r '(.Self.Tags // []) | join(" ")')
    [ "$name" = "$ENROL_SLUG" ] || die "this machine is already on a tailnet as '$name', not '$ENROL_SLUG'; remove it there and run again"
    case " $tags " in *" tag:devsrv-host "*) ;; *) die "this machine is on a tailnet without tag:devsrv-host; remove it there and run again" ;; esac
    note "tailscale already up as $name"
  else
    local keyfile=$TMP/tskey out rc=0
    (umask 077; printf '%s' "$ENROL_TSKEY" > "$keyfile")
    out=$(tailscale up --auth-key="file:$keyfile" --advertise-tags=tag:devsrv-host --ssh --hostname="$ENROL_SLUG" --timeout=120s 2>&1) || rc=$?
    rm -f "$keyfile"
    [ "$rc" -eq 0 ] || die "tailscale up failed (exit $rc): $(redact "$out")"
  fi

  local ip4=
  for _ in $(seq 1 60); do
    ip4=$(tailscale ip -4 2>/dev/null | head -1 || true)
    [ -z "$ip4" ] || break
    sleep 1
  done
  [ -n "$ip4" ] || die "tailscale is up but has no IPv4 address after 60 s"
  st=$(ts_json)
  name=$(printf '%s' "$st" | jq -r '(.Self.DNSName // "") | split(".")[0]')
  [ "$name" = "$ENROL_SLUG" ] || die "the tailnet named this machine '$name', not '$ENROL_SLUG' (a node with that name already exists; delete it in the tailnet and run again)"
  note "on the tailnet as $name ($ip4)"
}

# ---------------------------------------------------------------------------
# 6. Join
# ---------------------------------------------------------------------------
build_facts() {
  local st; st=$(ts_json)
  jq -n --arg arch "$ARCH" --arg home "$H" --arg user "$SERVER_USER" \
    --argjson st "${st:-null}" '
    ($st.Self // {}) as $me
    | { arch: $arch, home: $home, ssh_user: $user,
        tailnet_name: (($me.DNSName // "") | rtrimstr(".")),
        tailnet_ipv4: (($me.TailscaleIPs // []) | map(select(test("^[0-9.]+$"))) | .[0]),
        tailnet_ipv6: (($me.TailscaleIPs // []) | map(select(test(":"))) | .[0]) }'
}

already_joined() {
  [ -f "$S/server.json" ] || return 1
  local f
  for f in peer-token agent-token app-key deploy-key; do [ -s "$S/secrets/$f" ] || return 1; done
}

# Asks each peer's gate in turn. A peer that cannot be reached, or answers 5xx,
# is skipped; a 4xx is the console's answer and stops here with its message.
join_console() {
  local bundle=$TMP/bundle.json entry slug ip http rc msg facts
  facts=$(build_facts)
  for entry in "${PEERS[@]}"; do
    slug=${entry% *}; ip=${entry#* }
    rc=0
    http=$(DEVSRV_JOIN_CODE=$ENROL_CODE jq -n --argjson facts "$facts" '{code: env.DEVSRV_JOIN_CODE, facts: $facts}' \
      | curl -sS --connect-timeout 5 -m 30 -X POST -H 'Content-Type: application/json' -H 'Accept: application/json' \
          --data-binary @- -o "$bundle" -w '%{http_code}' "http://$ip:$PEER_GATE_PORT/api/peer/join") || rc=$?
    if [ "$rc" -ne 0 ] || [ "$http" = 000 ]; then
      note "peer $slug ($ip) did not answer (curl exit $rc); trying the next"
      continue
    fi
    case "$http" in
      200) note "joined through peer $slug"; return 0 ;;
      5??) note "peer $slug answered HTTP $http; trying the next"; continue ;;
      4??)
        msg=$(jq -r '.message // .error // empty' "$bundle" 2>/dev/null | tr -cd '[:print:]' | cut -c1-300 || true)
        die "the console refused the join (HTTP $http${msg:+: $(redact "$msg")}). Ask the console for a new command"
        ;;
      *) die "peer $slug answered an unexpected HTTP $http" ;;
    esac
  done
  die "no peer answered the join (tried ${#PEERS[@]}). Nothing was spent unless one of them saw the request: check the tailnet, then run again or ask for a new command"
}

# write_secret FILE: stdin to FILE, 0600, never echoed.
write_secret() { (umask 077; cat > "$1"); chmod 0600 "$1"; }

write_bundle() {
  local bundle=$TMP/bundle.json pair key file
  jq -e --arg slug "$ENROL_SLUG" '
      .slug == $slug
      and (.os | IN("linux", "windows-wsl", "macos-vm"))
      and (.serves_laptop_projects | type == "boolean")
      and (.app_key | type == "string" and length > 0)
      and (.peer_token | type == "string" and length > 0)
      and (.agent_token | type == "string" and length > 0)
      and (.deploy_key | type == "string" and startswith("-----BEGIN OPENSSH " + "PRIVATE KEY-----"))
      and (.tunnel_slot | type == "number")
      and (.estate | type == "object")
      and (.peers | type == "array")' "$bundle" >/dev/null 2>&1 \
    || die "the console's join answer is incomplete or for another server. The code is spent: ask for a new command"

  for pair in peer_token:peer-token agent_token:agent-token app_key:app-key; do
    key=${pair%%:*}; file=${pair#*:}
    jq -j ".$key" "$bundle" | write_secret "$S/secrets/$file"
  done
  jq -r '.deploy_key' "$bundle" | write_secret "$S/secrets/deploy-key"
  ssh-keygen -y -f "$S/secrets/deploy-key" | write_secret "$S/secrets/deploy-key.pub"
  # The tunnel key is made here and never leaves: the console certifies its public half.
  if [ ! -s "$S/secrets/tunnel-key" ]; then
    ssh-keygen -q -t ed25519 -N '' -C "tunnel-$ENROL_SLUG" -f "$S/secrets/tunnel-key"
  fi
  chmod 0600 "$S/secrets/tunnel-key" "$S/secrets/tunnel-key.pub"

  jq --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg console "$CONSOLE_PROJECT" \
    '{slug, console_project: $console, os, serves_laptop_projects, enrolled_at: (.enrolled_at // $now), tunnel_slot, estate, peers}' "$bundle" > "$S/server.json"
  chmod 0644 "$S/server.json"
  rm -f "$bundle"
  note "join bundle written to $S/secrets and $S/server.json"
}

# ---------------------------------------------------------------------------
# 7. Pinned signers and host keys
# ---------------------------------------------------------------------------
# pin_file FILE CONTENT: root-owned, read-only, and immutable where the file
# system allows (a release runs as devsrv and must not be able to swap them).
pin_file() {
  local file=$1 content=$2
  if [ "$(cat "$file" 2>/dev/null || true)" = "$content" ]; then return 0; fi
  [ ! -e "$file" ] || chattr -i "$file" 2>/dev/null || true
  rm -f "$file"
  printf '%s\n' "$content" > "$file"
  chmod 0444 "$file"
  if ! chattr +i "$file" 2>/dev/null; then
    note "NOTE: $file could not be made immutable on this file system; it is read-only and owned by root"
  fi
}

write_pins() {
  mkdir -p "$S/release"
  pin_file "$S/release/allowed_signers" "$ALLOWED_SIGNERS_LINE"
  pin_file "$S/release/known_hosts" "$GITHUB_KNOWN_HOSTS"
}

# ---------------------------------------------------------------------------
# 8. The release checkout, the updater from a verified release, its first run
# ---------------------------------------------------------------------------
clone_release() {
  local repo=$S/release/repo ssh
  ssh="ssh -i $S/secrets/deploy-key -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=$S/release/known_hosts"
  if [ -d "$repo/.git" ]; then
    as_devsrv git -C "$repo" remote set-url origin "$ENROL_REPO"
  else
    as_devsrv git -c "core.sshCommand=$ssh" clone --quiet "$ENROL_REPO" "$repo" || die "cloning $ENROL_REPO with the deploy key failed"
  fi
  as_devsrv git -C "$repo" config core.sshCommand "$ssh"
  as_devsrv git -C "$repo" fetch --quiet --tags --prune || die "fetching the release repo failed"
  note "release repo at $repo"
}

# select_release: RELEASE_TAG = the highest server-<n> tag, refused unless it
# is an annotated tag signed by the pinned release key whose signed object names
# itself. The same checks as devsrv-update.sh's verify(): the updater installed
# here is the code that verifies every later release, so it comes from a
# verified one too, never from the default branch's unsigned working tree.
RELEASE_TAG=
select_release() {
  local repo=$S/release/repo t latest='' out named
  while IFS= read -r t; do
    [[ $t =~ ^server-[1-9][0-9]{0,8}$ ]] || continue
    if [ -z "$latest" ] || [ "${t#server-}" -gt "${latest#server-}" ]; then latest=$t; fi
  done < <(as_devsrv git -C "$repo" tag -l 'server-*')
  [ -n "$latest" ] || die "the release repo has no release tag (server-<n>) yet, so there is nothing to install"
  [ "$(as_devsrv git -C "$repo" cat-file -t "refs/tags/$latest" 2>/dev/null)" = tag ] \
    || die "$latest is a lightweight tag and carries no signature; refusing it"
  out=$(as_devsrv git -C "$repo" -c gpg.format=ssh -c gpg.ssh.allowedSignersFile="$S/release/allowed_signers" verify-tag "$latest" 2>&1) \
    || die "$latest is not signed by the pinned release key; refusing it: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-300)"
  named=$(as_devsrv git -C "$repo" cat-file tag "refs/tags/$latest" | sed -n 's/^tag //p' | head -n 1)
  [ "$named" = "$latest" ] || die "the signed tag object behind $latest is '$named'; refusing it"
  RELEASE_TAG=$latest
  note "release $RELEASE_TAG: signature verified"
}

# install_updater: S/bin/devsrv-update.sh from the verified release, the file
# that release's own apply writes there too (terraform/server/main.tf).
install_updater() {
  local tmp
  tmp=$(mktemp "$TMP/updater.XXXXXX")
  as_devsrv git -C "$S/release/repo" show "refs/tags/$RELEASE_TAG^{commit}:terraform/server/scripts/devsrv-update.sh" > "$tmp" \
    || die "$RELEASE_TAG has no terraform/server/scripts/devsrv-update.sh, so nothing can take a release here"
  install -m 0755 "$tmp" "$S/bin/devsrv-update.sh"
  fix_owner "$S/bin"
  note "updater installed from $RELEASE_TAG"
}

# install_update_cron: the updater's crontab block, exactly as the release
# writes it (terraform/server/update.tf: same marker, same entry), so a first
# release that fails is retried every 15 minutes rather than never: the
# release's own block only exists once an apply got that far. A block already
# there is the release's and is left alone.
UPDATE_CRON_MARKER=kempu-devsrv-update
install_update_cron() {
  local rc=0
  # shellcheck disable=SC2016 # the inner bash expands them, from its environment
  as_devsrv env BEGIN="# >>> $UPDATE_CRON_MARKER (managed by terraform — do not edit) >>>" \
    END="# <<< $UPDATE_CRON_MARKER <<<" \
    ENTRY="*/15 * * * * $S/bin/devsrv-update.sh >/dev/null 2>&1" \
    LOCK="$S/crontab.lock" bash -c '
      set -eu
      exec 8>"$LOCK"
      flock 8
      current=$(crontab -l 2>/dev/null || true)
      if printf "%s\n" "$current" | grep -qxF "$BEGIN"; then exit 3; fi
      {
        [ -z "$current" ] || printf "%s\n" "$current"
        printf "%s\n" "$BEGIN" \
          "# Takes a new signed release of the dev server stack: verify, gate, apply," \
          "# post-check, report. Installed by prepare; every release rewrites this block." \
          "$ENTRY" "$END"
      } | crontab -
    ' || rc=$?
  case $rc in
    0) note "updater scheduled every 15 minutes" ;;
    3) note "the updater's crontab entry is already installed" ;;
    *) die "could not install the updater's crontab entry (exit $rc)" ;;
  esac
}

# Exit status when the server joined but its first release did not apply: the
# cron entry above retries it, so the wrappers finish their own setup and do not
# ask for a new run. 75 is sysexits' EX_TEMPFAIL.
EXIT_UPDATE_PENDING=75
UPDATER_RC=0
run_updater() {
  note "running the updater for the first time"
  # DEVSRV_UPDATE_TEE: the updater writes to its log only, unless it runs on a
  # terminal; this run's output is what the person running prepare reads.
  as_devsrv env DEVSRV_UPDATE_TEE=1 bash "$S/bin/devsrv-update.sh" || UPDATER_RC=$?
}

# ---------------------------------------------------------------------------
main() {
  local raw=
  case "${1:-}" in
    --enrol-from-stdin) IFS= read -r raw || true ;;
    '') raw=${DEVSRV_ENROL:-} ;;
    *) die "usage: prepare-linux.sh [--enrol-from-stdin]  (the enrolment is DEVSRV_ENROL, never an argument)" 2 ;;
  esac
  unset DEVSRV_ENROL

  init_paths
  check_root
  cd /
  check_platform
  check_pins
  parse_enrol "$raw"
  raw=

  TMP=$(mktemp -d "$RUN_DIR/devsrv-prepare.XXXXXX")
  chmod 0700 "$TMP"
  trap 'rm -rf "$TMP"' EXIT

  note "preparing $ENROL_SLUG on $OS_ID $OS_VERSION ($ARCH)"
  install_packages
  setup_user
  install_path_cmd
  install_terraform
  if already_joined; then
    note "already joined (secrets and server.json exist); not using the join code again"
    tailscale_join
  else
    tailscale_join
    join_console
    write_bundle
  fi
  fix_owner "$H/.local"
  write_pins
  clone_release
  select_release
  install_updater
  install_update_cron
  run_updater

  if [ "$UPDATER_RC" -eq 0 ]; then
    say "prepare: done. $ENROL_SLUG joined the estate and the first release was applied; it appears in the console when it first reports."
  else
    say "prepare: $ENROL_SLUG joined the estate, but its first release did not apply (updater exit $UPDATER_RC); the updater's output above says why. It tries again every 15 minutes by itself and reports to the console once a release has applied; nothing needs running again."
    exit "$EXIT_UPDATE_PENDING"
  fi
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then main "$@"; fi

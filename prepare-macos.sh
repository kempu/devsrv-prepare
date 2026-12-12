#!/usr/bin/env bash
# Turn a Mac (macOS 14+, Apple Silicon or Intel) into a Kempu dev server:
# a Lima Linux VM that runs the same stack as every other server.
# Run it with sudo by the one command the console shows; prepare-linux.sh must
# sit next to it.
#
#   export DEVSRV_ENROL='<value from the console>'
#   sudo --preserve-env=DEVSRV_ENROL bash prepare-macos.sh [--memory GiB] [--disk GiB] [--cpus N]
#
# DEVSRV_ENROL holds a single-use Tailscale auth key and a single-use join code,
# both valid for 30 minutes. It is read once, unset, and travels to the VM on
# stdin of one `limactl shell`; it is never in an argument list, a file or the
# output. (`sudo DEVSRV_ENROL=... bash` would show it in the process list: use
# the form above.)
#
# What it does, each step safe to run again:
#   1. checks: root via sudo, macOS 14+, memory and disk, pins not placeholders
#   2. Lima 2.3.0 from its release tarball, pinned by SHA-256 per architecture,
#      into /opt/devsrv/lima (root-owned)
#   3. the instance `devsrv`, owned by the user who ran sudo: vz, Ubuntu 24.04
#      cloud image pinned by URL and SHA-256 in the template, NO host mounts (a
#      server, not a dev shell: the VM cannot read the user's files), no
#      automatic port forwarding to the Mac, an 8 GiB swap file. An existing
#      instance with other settings is updated to these (its disk size aside)
#   4. /Library/LaunchDaemons/com.kempu.devsrv-lima.plist: starts the VM when
#      the Mac boots, as that user, restarted if it stops. A daemon, so it needs
#      no login. A Mac with FileVault still waits at the disk unlock screen
#      after a power cut: nothing starts before it
#   5. prepare-linux.sh inside the VM as root
#
# VM memory defaults to half of the Mac's, at most 8 GiB, because a guest the
# host cannot back is worse than a small one. The disk is sparse and only grows.
#
# Its tests source this file against a fake
# root with every command stubbed. DEVSRV_TEST=1 and DEVSRV_TEST_ROOT=<dir>
# redirect /opt and /Library and skip the root check; never set them on a Mac
# that is meant to be a server.
set -euo pipefail
umask 022

# ---------------------------------------------------------------------------
# Pins. A value containing PLACEHOLDER makes the script refuse to run.
# ---------------------------------------------------------------------------
# Lima 2.3.0, released 2026-11-06. SHA-256s are from
# https://github.com/lima-vm/lima/releases/download/v2.3.0/SHA256SUMS
LIMA_VERSION=2.3.0
# shellcheck disable=SC2034 # read as ${!name}
LIMA_SHA256_arm64=b7af444bd8f91d3c307477e562f2cf3bd7595d62b9429185e4fa841563578cfc
# shellcheck disable=SC2034 # read as ${!name}
LIMA_SHA256_x86_64=d58bc7d6b8158d638720d8c8fdb17eb58527dfead6a29a5b60f48a35ee4a65a6
# Ubuntu 24.04 cloud image, release 20261017; SHA-256s from
# https://cloud-images.ubuntu.com/releases/noble/release-20261017/SHA256SUMS
UBUNTU_IMAGE_BASE=https://cloud-images.ubuntu.com/releases/noble/release-20261017
UBUNTU_IMAGE_SHA256_amd64=04e8f2461a16a44e78a370284471f29616cdd9baf1893df25807b71f985b6c94
UBUNTU_IMAGE_SHA256_arm64=50e24e1fb79e89116e939d90aa7738f7af48c442fa1bc2510131e0b39c50348e

INSTANCE=devsrv
LABEL=com.kempu.devsrv-lima
SWAP_GIB=8
MIN_HOST_GIB=12
MIN_FREE_GIB=30

say() { printf '%s\n' "$*"; }
note() { printf 'prepare: %s\n' "$*"; }
die() { printf 'prepare: FAIL %s\n' "$1" >&2; exit "${2:-1}"; }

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
  OPT_DIR=$R/opt/devsrv
  LIMA_DIR=$OPT_DIR/lima
  LIMA=$LIMA_DIR/bin/limactl
  PLIST=$R/Library/LaunchDaemons/$LABEL.plist
}

usage() { say "usage: sudo --preserve-env=DEVSRV_ENROL bash prepare-macos.sh [--memory GiB] [--disk GiB] [--cpus N]"; }

# ---------------------------------------------------------------------------
# Checks
# ---------------------------------------------------------------------------
OPT_MEMORY=
OPT_DISK=100
OPT_CPUS=
parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --memory) OPT_MEMORY=${2:-}; shift 2 || die "--memory needs a value" 2 ;;
      --disk) OPT_DISK=${2:-}; shift 2 || die "--disk needs a value" 2 ;;
      --cpus) OPT_CPUS=${2:-}; shift 2 || die "--cpus needs a value" 2 ;;
      -h | --help) usage; exit 0 ;;
      *) usage >&2; die "unknown argument '$1' (the enrolment is DEVSRV_ENROL, never an argument)" 2 ;;
    esac
  done
  local v
  for v in "$OPT_MEMORY" "$OPT_DISK" "$OPT_CPUS"; do
    [ -z "$v" ] || [[ $v =~ ^[1-9][0-9]*$ ]] || die "memory, disk and cpus are whole numbers (GiB, GiB, count); got '$v'" 2
  done
}

check_pins() {
  local bad=() v
  for v in LIMA_VERSION "LIMA_SHA256_$HOST_ARCH" UBUNTU_IMAGE_BASE "UBUNTU_IMAGE_SHA256_$IMAGE_ARCH"; do
    case "${!v}" in *PLACEHOLDER* | '') bad+=("$v") ;; esac
  done
  [ ${#bad[@]} -eq 0 ] || die "refusing to run: still a placeholder or empty: ${bad[*]}"
}

# Sets HOST_ARCH (arm64|x86_64), IMAGE_ARCH (arm64|amd64),
# HOST_GIB, NCPU, RUN_USER, RUN_HOME.
check_host() {
  if [ "$TEST" != 1 ]; then
    [ "$(uname -s)" = Darwin ] || die "this is for macOS; use prepare-linux.sh on Linux and prepare-windows.ps1 on Windows"
    [ "$(id -u)" -eq 0 ] || die "run with sudo: sudo --preserve-env=DEVSRV_ENROL bash prepare-macos.sh"
  fi
  RUN_USER=${SUDO_USER:-}
  if [ -z "$RUN_USER" ] || [ "$RUN_USER" = root ]; then die "run it with sudo from your own account (the VM belongs to that user, not to root)"; fi
  [[ $RUN_USER =~ ^[A-Za-z0-9._-]+$ ]] || die "user name '$RUN_USER' has characters this script will not put in a LaunchDaemon"
  if [ "$TEST" = 1 ]; then RUN_HOME=${TEST_HOME:-$R/Users/$RUN_USER}; else RUN_HOME=$(dscl . -read "/Users/$RUN_USER" NFSHomeDirectory | awk '{print $2}'); fi
  [[ $RUN_HOME =~ ^/[A-Za-z0-9._/-]+$ ]] || die "home directory '$RUN_HOME' has characters this script will not put in a LaunchDaemon"

  local ver major
  ver=$(sw_vers -productVersion)
  major=${ver%%.*}
  if ! [[ $major =~ ^[0-9]+$ ]] || [ "$major" -lt 14 ]; then die "macOS $ver is too old; macOS 14 or newer is required"; fi

  case "$(uname -m)" in
    arm64) HOST_ARCH=arm64; IMAGE_ARCH=arm64 ;;
    x86_64) HOST_ARCH=x86_64; IMAGE_ARCH=amd64 ;;
    *) die "architecture $(uname -m) is not supported" ;;
  esac
  HOST_GIB=$(( $(sysctl -n hw.memsize) / 1073741824 ))
  NCPU=$(sysctl -n hw.ncpu)
  [ "$HOST_GIB" -ge "$MIN_HOST_GIB" ] || die "this Mac has $HOST_GIB GiB of memory; at least $MIN_HOST_GIB GiB are needed for a dev server"

  local half=$(( HOST_GIB / 2 ))
  if [ -z "$OPT_MEMORY" ]; then OPT_MEMORY=$half; [ "$OPT_MEMORY" -le 8 ] || OPT_MEMORY=8; fi
  [ "$OPT_MEMORY" -le "$half" ] || die "--memory $OPT_MEMORY is more than half of this Mac's $HOST_GIB GiB; the host has to be able to back the guest"
  [ "$OPT_MEMORY" -ge 4 ] || die "--memory $OPT_MEMORY is too little; a dev server needs at least 4 GiB"
  if [ -z "$OPT_CPUS" ]; then OPT_CPUS=$NCPU; [ "$OPT_CPUS" -le 4 ] || OPT_CPUS=4; fi
  [ "$OPT_CPUS" -le "$NCPU" ] || die "--cpus $OPT_CPUS is more than this Mac's $NCPU"

  local free_gib
  free_gib=$(df -kP "$RUN_HOME" | awk 'NR==2 {print int($4 / 1048576)}')
  [ "$free_gib" -ge "$MIN_FREE_GIB" ] || die "only $free_gib GiB free where the VM disk lives; at least $MIN_FREE_GIB GiB are needed (the VM's disk only grows)"
}

# ---------------------------------------------------------------------------
# Lima
# ---------------------------------------------------------------------------
install_lima() {
  # As the user: limactl exits 1 for root, even for --version, and a version
  # that reads as missing reinstalls Lima, which boots out the running VM.
  if [ -x "$LIMA" ] && [ "$(as_user "$LIMA" --version 2>/dev/null | awk '{print $NF}')" = "$LIMA_VERSION" ]; then
    note "Lima $LIMA_VERSION already installed"
    return 0
  fi
  local sha_var=LIMA_SHA256_$HOST_ARCH tgz="$TMP/lima.tar.gz"
  local name="lima-$LIMA_VERSION-Darwin-$HOST_ARCH.tar.gz"
  curl -fsSL --proto '=https' --tlsv1.2 -m 600 -o "$tgz" "https://github.com/lima-vm/lima/releases/download/v$LIMA_VERSION/$name" \
    || die "downloading Lima $LIMA_VERSION failed"
  [ "$(shasum -a 256 "$tgz" | awk '{print $1}')" = "${!sha_var}" ] || die "Lima $LIMA_VERSION ($HOST_ARCH) does not match the pinned SHA-256; not installing it"
  if launchctl print "system/$LABEL" >/dev/null 2>&1; then launchctl bootout "system/$LABEL"; fi
  mkdir -p "$TMP/lima"
  tar -xzf "$tgz" -C "$TMP/lima" --no-same-owner
  [ -x "$TMP/lima/bin/limactl" ] || die "the Lima archive has no bin/limactl"
  mkdir -p "$OPT_DIR"
  rm -rf "$LIMA_DIR"
  mv "$TMP/lima" "$LIMA_DIR"
  [ "$TEST" = 1 ] || chown -R root:wheel "$OPT_DIR"
  chmod 0755 "$OPT_DIR"
  note "Lima $LIMA_VERSION installed in $LIMA_DIR (SHA-256 verified)"
}

# The instance template. mounts: [] on purpose; no port is forwarded to the Mac.
render_template() {
  cat <<EOF
# Managed by the Kempu dev server setup. The VM is a server:
# it mounts nothing from this Mac and forwards no port to it.
minimumLimaVersion: "$LIMA_VERSION"
vmType: vz
cpus: $OPT_CPUS
memory: "${OPT_MEMORY}GiB"
disk: "${OPT_DISK}GiB"
images:
  - location: "$UBUNTU_IMAGE_BASE/ubuntu-24.04-server-cloudimg-amd64.img"
    arch: "x86_64"
    digest: "sha256:$UBUNTU_IMAGE_SHA256_amd64"
  - location: "$UBUNTU_IMAGE_BASE/ubuntu-24.04-server-cloudimg-arm64.img"
    arch: "aarch64"
    digest: "sha256:$UBUNTU_IMAGE_SHA256_arm64"
mounts: []
containerd:
  system: false
  user: false
ssh:
  loadDotSSHPubKeys: false
  forwardAgent: false
# Lima skips an ignore rule naming 127.0.0.1 for a port bound on 0.0.0.0, and
# a rule is TCP-only unless it says otherwise: 0.0.0.0 and any cover both.
portForwards:
  - guestIP: 0.0.0.0
    proto: any
    guestPortRange: [1, 65535]
    ignore: true
# Swap: with none, a full guest livelocks instead of killing the process that grew.
provision:
  - mode: system
    script: |
      #!/bin/bash
      set -eu
      if [ -z "\$(swapon --show=NAME --noheadings)" ]; then
        [ -f /swapfile ] || { fallocate -l ${SWAP_GIB}G /swapfile; chmod 600 /swapfile; mkswap /swapfile; }
        grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
        swapon /swapfile
      fi
EOF
}

# as_user CMD...: as the user who ran sudo, with the Lima home that user owns.
as_user() {
  if [ "$TEST" = 1 ]; then
    env HOME="$RUN_HOME" LIMA_HOME="$RUN_HOME/.lima" "$@"
  else
    sudo -u "$RUN_USER" env HOME="$RUN_HOME" LIMA_HOME="$RUN_HOME/.lima" PATH="$LIMA_DIR/bin:/usr/bin:/bin:/usr/sbin:/sbin" "$@"
  fi
}

instance_status() {
  as_user "$LIMA" list --format '{{.Name}} {{.Status}}' 2>/dev/null | awk -v n="$INSTANCE" '$1 == n {print $2}'
}

create_instance() {
  if [ -z "$(instance_status)" ]; then
    note "creating the instance $INSTANCE (${OPT_CPUS} cpus, ${OPT_MEMORY} GiB memory, ${OPT_DISK} GiB disk)"
    # On stdin: limactl runs as the user, who cannot enter root's 0700 $TMP.
    render_template | as_user "$LIMA" create --tty=false --name="$INSTANCE" - || die "limactl create failed"
    return 0
  fi
  update_instance
}

# Lima keeps the template it was given as the instance's lima.yaml, and reads it
# at every start, so a VM from an earlier release takes this one's settings by
# a rewrite while it is stopped. The disk is sized when the VM is created.
update_instance() {
  local cfg="$RUN_HOME/.lima/$INSTANCE/lima.yaml" next="$RUN_HOME/.lima/$INSTANCE/lima.next.yaml" disk
  [ -f "$cfg" ] || die "the instance $INSTANCE exists but has no $cfg; see limactl list"
  if render_template | cmp -s - "$cfg"; then note "instance $INSTANCE exists"; return 0; fi
  disk=$(sed -n 's/^disk: "\([0-9]*\)GiB"$/\1/p' "$cfg")
  [ "$disk" = "$OPT_DISK" ] || die "the VM's disk is ${disk:-of unknown size} GiB and is set when the VM is created; run again with --disk ${disk:-<its size>}"
  render_template | as_user tee "$next" >/dev/null
  as_user "$LIMA" validate "$next" >/dev/null || { rm -f "$next"; die "Lima refused the new settings for the instance $INSTANCE"; }
  note "updating the instance $INSTANCE to this release's settings; the VM restarts"
  if launchctl print "system/$LABEL" >/dev/null 2>&1; then launchctl bootout "system/$LABEL"; fi
  if [ "$(instance_status)" = Running ]; then as_user "$LIMA" stop "$INSTANCE"; fi
  as_user mv "$next" "$cfg"
}

# ---------------------------------------------------------------------------
# The LaunchDaemon
# ---------------------------------------------------------------------------
render_plist() {
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>UserName</key><string>$RUN_USER</string>
  <key>ProgramArguments</key>
  <array>
    <string>$LIMA</string>
    <string>start</string>
    <string>--foreground</string>
    <string>$INSTANCE</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>HOME</key><string>$RUN_HOME</string>
    <key>LIMA_HOME</key><string>$RUN_HOME/.lima</string>
    <key>PATH</key><string>$LIMA_DIR/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>30</integer>
  <key>StandardOutPath</key><string>$RUN_HOME/.lima/$INSTANCE-launchd.log</string>
  <key>StandardErrorPath</key><string>$RUN_HOME/.lima/$INSTANCE-launchd.log</string>
</dict>
</plist>
EOF
}

install_daemon() {
  mkdir -p "$(dirname "$PLIST")"
  local new="$TMP/$LABEL.plist" changed=0
  render_plist > "$new"
  [ "$TEST" = 1 ] || plutil -lint "$new" >/dev/null || die "the rendered LaunchDaemon is not a valid property list"
  if ! cmp -s "$new" "$PLIST"; then
    install -m 0644 "$new" "$PLIST"
    [ "$TEST" = 1 ] || chown root:wheel "$PLIST"
    changed=1
    note "wrote $PLIST"
  fi
  local loaded=0
  launchctl print "system/$LABEL" >/dev/null 2>&1 && loaded=1
  if [ "$loaded" = 1 ] && [ "$changed" = 0 ]; then note "LaunchDaemon already loaded"; return 0; fi
  [ "$loaded" = 0 ] || launchctl bootout "system/$LABEL"
  # A VM someone started by hand would make the daemon's foreground start fail forever.
  if [ "$(instance_status)" = Running ]; then as_user "$LIMA" stop "$INSTANCE"; fi
  launchctl bootstrap system "$PLIST"
  note "LaunchDaemon $LABEL loaded; the VM starts with the Mac"
}

# `limactl list` says Running as soon as Lima's host agent and VM processes are
# up, while the guest is still booting and SSH refuses connections. Ready is the
# host agent's own `running` event (newline-delimited JSON in ha.stdout.log,
# recreated at every start), sent once SSH and the boot scripts are done: what
# `limactl start` waits for. A start recreates the log before its host agent
# runs, and Running needs a live host agent, so the pair cannot come from the
# log of a VM this run stopped.
wait_ready() {
  local i s="" last="" log="$RUN_HOME/.lima/$INSTANCE/ha.stdout.log"
  local logs="$RUN_HOME/.lima/$INSTANCE-launchd.log and $RUN_HOME/.lima/$INSTANCE/ha.stderr.log"
  for i in $(seq 1 240); do
    s=$(instance_status)
    last=$(grep -E '"(running|exiting)":true' "$log" 2>/dev/null | tail -n 1) || true
    if [ "$s" = Running ]; then
      case "$last" in
        *'"degraded":true'*) die "the VM started degraded (Lima could not finish one of its start checks); see $logs" ;;
        *'"running":true'*) return 0 ;;
      esac
    fi
    [ "$i" -ne 1 ] || note "waiting for the VM to boot"
    sleep 5
  done
  die "the VM is '${s:-missing}' and not ready after 20 minutes; see $logs"
}

# ---------------------------------------------------------------------------
# prepare-linux.sh inside the VM
# ---------------------------------------------------------------------------
run_linux_prepare() {
  local enrol=$1 src
  src=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/prepare-linux.sh
  [ -f "$src" ] || die "prepare-linux.sh is not next to this script ($src). Download both files, check both hashes, then run again"
  note "copying prepare-linux.sh into the VM"
  as_user "$LIMA" shell --workdir / "$INSTANCE" -- sudo sh -c 'mkdir -p /root/devsrv-prepare && chmod 0700 /root/devsrv-prepare && cat > /root/devsrv-prepare/prepare-linux.sh && chmod 0700 /root/devsrv-prepare/prepare-linux.sh' < "$src" \
    || die "could not copy prepare-linux.sh into the VM"
  note "running prepare-linux.sh in the VM"
  local rc=0
  printf '%s\n' "$enrol" | as_user "$LIMA" shell --workdir / "$INSTANCE" -- sudo bash /root/devsrv-prepare/prepare-linux.sh --enrol-from-stdin || rc=$?
  return "$rc"
}

main() {
  parse_args "$@"
  local enrol=${DEVSRV_ENROL:-}
  unset DEVSRV_ENROL
  init_paths
  check_host
  check_pins
  [ -n "$enrol" ] || die "DEVSRV_ENROL is not set. Use the command the console shows for this server"

  TMP=$(mktemp -d "${TMPDIR:-/tmp}/devsrv-prepare.XXXXXX")
  chmod 0700 "$TMP"
  trap 'rm -rf "$TMP"' EXIT

  note "preparing this Mac ($HOST_ARCH, $HOST_GIB GiB, macOS $(sw_vers -productVersion))"
  install_lima
  as_user mkdir -p "$RUN_HOME/.lima"
  create_instance
  install_daemon
  wait_ready
  local rc=0
  run_linux_prepare "$enrol" || rc=$?
  enrol=
  # 75: the server joined and its updater retries the first release by itself.
  if [ "$rc" -eq 75 ]; then
    say "prepare: the Lima VM '$INSTANCE' is set up ($LABEL starts it at boot) and the server has joined, but its first release did not apply yet; see above. It retries by itself every 15 minutes; nothing needs running again."
    exit "$rc"
  fi
  if [ "$rc" -ne 0 ]; then
    die "prepare-linux.sh in the VM ended with exit $rc; read its output above. Run the console's command again after fixing it (or ask for a new one if the credentials expired)" "$rc"
  fi
  say "prepare: done. This Mac runs the dev server in the Lima VM '$INSTANCE' ($LABEL starts it at boot); it appears in the console when it first reports."
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then main "$@"; fi

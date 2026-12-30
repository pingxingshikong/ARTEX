#!/usr/bin/env bash
# One-time SSH + toolchain setup so scripts/build-remote.sh can build ARTEX on
# a remote Mac.
#
#   scripts/setup-remote.sh --host sumedeMac-mini.local --user <remote-user>
#   scripts/setup-remote.sh --host sumedeMac-mini.local --user <remote-user> --install --power
#
# Steps:
#   1. Creates ~/.ssh/id_ed25519 if missing and installs the public key on the
#      host with ssh-copy-id (asks for the remote account password once).
#   2. Adds a `Host buildmac` block to ~/.ssh/config (existing file is backed up).
#   3. Checks key-only login through the alias.
#   4. Runs scripts/remote-bootstrap.sh on the host: checks Go >= 1.26.12,
#      Node >= 20.9, npm, rsync, zip; with --install it installs missing
#      toolchains with Homebrew.
#   5. With --power, disables sleep and enables wake-on-LAN + restart after
#      power loss on the host (asks for the host's sudo password).
#
# Options:
#   --host <name>    Build host name or IP (default: sumedeMac-mini.local)
#   --user <user>    Account on the build host (default: current user)
#   --alias <name>   ssh config alias to create (default: buildmac)
#   --install        Install missing Go / Node.js on the host with Homebrew
#   --power          Apply the macOS power settings on the host (sudo)
#   --skip-key       Do not touch keys; only write the ssh alias and run checks
set -euo pipefail

info() { printf '\033[36m[*]\033[0m %s\n' "$*"; }
ok() { printf '\033[32m[+]\033[0m %s\n' "$*"; }
die() { printf '\033[31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

root="$(cd "$(dirname "$0")/.." && pwd)"
host="sumedeMac-mini.local"
user="$(id -un)"
alias_name="buildmac"
install=0
power=0
skip_key=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --host) [ "$#" -ge 2 ] || die "--host requires a value"; host="$2"; shift 2 ;;
    --user) [ "$#" -ge 2 ] || die "--user requires a value"; user="$2"; shift 2 ;;
    --alias) [ "$#" -ge 2 ] || die "--alias requires a value"; alias_name="$2"; shift 2 ;;
    --install) install=1; shift ;;
    --power) power=1; shift ;;
    --skip-key) skip_key=1; shift ;;
    -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
    *) die "unknown argument: $1 (use --help)" ;;
  esac
done

command -v ssh >/dev/null 2>&1 || die "ssh not found"
command -v ssh-copy-id >/dev/null 2>&1 || die "ssh-copy-id not found"

key="$HOME/.ssh/id_ed25519"
if [ "$skip_key" = 0 ]; then
  mkdir -p "$HOME/.ssh"
  chmod 700 "$HOME/.ssh"
  if [ ! -f "$key" ]; then
    info "generating $key"
    ssh-keygen -q -t ed25519 -N "" -C "$(id -un)@$(hostname)" -f "$key"
  fi
  if ssh -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new \
       "$user@$host" true 2>/dev/null; then
    ok "key login already works for $user@$host"
  else
    info "installing ${key}.pub on $user@$host (enter the remote account password once)"
    ssh-copy-id -i "$key.pub" -o StrictHostKeyChecking=accept-new "$user@$host"
  fi
fi

cfg="$HOME/.ssh/config"
mkdir -p "$HOME/.ssh"
if grep -Eq "^[[:space:]]*Host[[:space:]]+$alias_name([[:space:]]|\$)" "$cfg" 2>/dev/null; then
  ok "~/.ssh/config already defines Host $alias_name"
else
  if [ -f "$cfg" ]; then
    cp -p "$cfg" "$cfg.bak-$(date +%Y%m%d%H%M%S)"
  fi
  {
    printf '\nHost %s\n' "$alias_name"
    printf '  HostName %s\n' "$host"
    printf '  User %s\n' "$user"
    printf '  IdentityFile %s\n' "$key"
    printf '  IdentitiesOnly yes\n'
    printf '  ServerAliveInterval 30\n'
    printf '  ControlMaster auto\n'
    printf '  ControlPath ~/.ssh/cm-%%C\n'
    printf '  ControlPersist 10m\n'
  } >> "$cfg"
  chmod 600 "$cfg"
  ok "added Host $alias_name to ~/.ssh/config"
fi

ssh -o BatchMode=yes -o ConnectTimeout=8 "$alias_name" true 2>/dev/null \
  || die "key login through alias '$alias_name' failed; check: ssh -v $alias_name"
ok "key login through alias '$alias_name' works"

bs_args="--min-go 1.26.12"
[ "$install" = 1 ] && bs_args="$bs_args --install"
info "checking toolchain on $alias_name"
set +e
ssh "$alias_name" "bash -s -- $bs_args" < "$root/scripts/remote-bootstrap.sh"
rc=$?
set -e

if [ "$power" = 1 ]; then
  info "applying power settings on $alias_name (sudo password may be prompted)"
  ssh -t "$alias_name" 'sudo pmset -a sleep 0 disksleep 0 womp 1 autorestart 1'
fi

if [ "$rc" -ne 0 ]; then
  die "build host is missing required tools; re-run with --install (macOS + Homebrew) or install them manually"
fi
ok "setup complete; build with: scripts/build-remote.sh --release"

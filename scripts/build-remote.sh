#!/usr/bin/env bash
# Build ARTEX on a remote build machine over SSH.
#
# Syncs this checkout to ARTEX_BUILD_REMOTE_DIR on ARTEX_BUILD_HOST, runs
# ./build.sh there with the given arguments, then pulls dist/ (and the
# generated server/webui/dist when the frontend was built) back into the local
# checkout. The remote checkout is kept between runs, so web/node_modules,
# web/.next and the Go build cache on that machine stay warm.
#
# Usage:
#   scripts/build-remote.sh                     # target = build host's own OS/arch
#   scripts/build-remote.sh --release           # all release targets + zip packages
#   scripts/build-remote.sh --target linux/amd64
#
# Environment:
#   ARTEX_BUILD_HOST         SSH host or ~/.ssh/config alias (default: buildmac)
#   ARTEX_BUILD_USER         SSH user (default: the ssh config / current user)
#   ARTEX_BUILD_PORT         SSH port (default: 22)
#   ARTEX_BUILD_REMOTE_DIR   Remote checkout directory (default: ~/artex-build)
#   ARTEX_BUILD_SKIP_SYNC=1  Build the remote checkout as it is, without syncing
#   ARTEX_BUILD_FORCE_NPM=1  Make the remote run npm ci even if package-lock.json is unchanged
#
# Every other ARTEX_* variable understood by build.sh (ARTEX_TARGETS,
# ARTEX_BUILD_VERSION, ARTEX_COMPRESS, ARTEX_SKIP_FRONTEND, ARTEX_OUTPUT_DIR,
# ...) is forwarded to the remote build. Keep ARTEX_OUTPUT / ARTEX_OUTPUT_DIR
# relative: the file lands on the build host and only ARTEX_OUTPUT_DIR
# (default dist) is copied back.
set -euo pipefail

info() { printf '\033[36m[*]\033[0m %s\n' "$*"; }
ok() { printf '\033[32m[+]\033[0m %s\n' "$*"; }
die() { printf '\033[31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

root="$(cd "$(dirname "$0")/.." && pwd)"
host="${ARTEX_BUILD_HOST:-buildmac}"

# Stamp the version and revision from the local checkout so the build host does
# not need a working git (a build host without Xcode command line tools only
# has the /usr/bin/git stub).
if [ -z "${ARTEX_BUILD_VERSION:-}" ] || [ -z "${ARTEX_REVISION:-}" ]; then
  if git -C "$root" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    [ -n "${ARTEX_BUILD_VERSION:-}" ] || ARTEX_BUILD_VERSION="$(git -C "$root" describe --tags --always --dirty 2>/dev/null || true)"
    [ -n "${ARTEX_REVISION:-}" ] || ARTEX_REVISION="$(git -C "$root" rev-parse HEAD 2>/dev/null || true)"
  fi
fi
[ -n "${ARTEX_BUILD_VERSION:-}" ] && export ARTEX_BUILD_VERSION
[ -n "${ARTEX_REVISION:-}" ] && export ARTEX_REVISION
user="${ARTEX_BUILD_USER:-}"
port="${ARTEX_BUILD_PORT:-}"
remote_dir="${ARTEX_BUILD_REMOTE_DIR:-~/artex-build}"
dest="$host"
[ -n "$user" ] && dest="$user@$host"

ssh_opts=(-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=30
          -o ControlMaster=auto -o ControlPath=/tmp/artex-remote-ssh-%C -o ControlPersist=10m)
[ -n "$port" ] && ssh_opts+=(-p "$port")
rsh="ssh"
for o in "${ssh_opts[@]}"; do rsh="$rsh $o"; done

if ! ssh "${ssh_opts[@]}" "$dest" true 2>/dev/null; then
  printf '\033[31m[x]\033[0m cannot SSH to %s with key auth.\n' "$dest" >&2
  printf '    One-time setup (installs your key, writes the ssh alias, checks the host):\n' >&2
  printf '      scripts/setup-remote.sh --host %s%s\n' "$host" "${user:+ --user $user}" >&2
  printf '    or manually: ssh-copy-id -i ~/.ssh/id_ed25519.pub %s\n' "$dest" >&2
  exit 1
fi

# Resolve the remote directory to an absolute path so rsync/ssh never depend on
# the remote shell expanding "~".
case "$remote_dir" in
  "~") remote_word='"$HOME"' ;;
  "~/"*) remote_word="\"\$HOME\"/$(printf '%q' "${remote_dir#\~/}")" ;;
  *) remote_word="$(printf '%q' "$remote_dir")" ;;
esac
remote_dir_abs="$(ssh "${ssh_opts[@]}" "$dest" "mkdir -p $remote_word && cd $remote_word && pwd")" \
  || die "cannot create $remote_dir on $dest"
[ -n "$remote_dir_abs" ] || die "cannot resolve $remote_dir on $dest"

if [ "${ARTEX_BUILD_SKIP_SYNC:-0}" != "1" ]; then
  info "Syncing $root -> $dest:$remote_dir_abs"
  excludes=(
    --exclude .DS_Store
    --exclude /.git/*.lock
    --exclude /dist/
    --exclude /web/node_modules/
    --exclude /web/.next/
    --exclude /web/out/
    --exclude /.artex-remote-build.lock/
    --exclude /.artex-npm-ci.sha256
  )
  if [ "${ARTEX_SKIP_FRONTEND:-0}" != "1" ]; then
    # The build host rebuilds its own UI bundle; keep the last good copy so a
    # failed frontend build does not leave the host without one. With
    # ARTEX_SKIP_FRONTEND=1 the local copy is what gets built into the binary.
    excludes+=(--exclude /server/webui/dist/)
  fi
  rsync -az --delete "${excludes[@]}" -e "$rsh" "$root/" "$dest:$remote_dir_abs/"
fi

# Forward ARTEX_* build settings; only the options handled on this side stay
# local (ARTEX_BUILD_VERSION and ARTEX_BUILD_FORCE_NPM go to the build host).
quote() { printf '%q' "$1"; }
cmd="cd $(quote "$remote_dir_abs") && env"
while IFS= read -r name; do
  case "$name" in
    ARTEX_BUILD_HOST|ARTEX_BUILD_USER|ARTEX_BUILD_PORT|ARTEX_BUILD_REMOTE_DIR|ARTEX_BUILD_SKIP_SYNC) continue ;;
    ARTEX_*) cmd="$cmd $(quote "$name=${!name}")" ;;
  esac
done < <(compgen -e | sort)
cmd="$cmd bash scripts/build-remote-run.sh"
for a in "$@"; do cmd="$cmd $(quote "$a")"; done

info "Building on $dest"
set +e
ssh "${ssh_opts[@]}" "$dest" "$cmd"
rc=$?
set -e
[ "$rc" -eq 0 ] || die "remote build failed (exit $rc)"

out_dir="${ARTEX_OUTPUT_DIR:-dist}"
case "$out_dir" in
  /*) die "ARTEX_OUTPUT_DIR must be a relative path, got: $out_dir" ;;
esac
info "Fetching $dest:$remote_dir_abs/$out_dir/ -> $root/$out_dir/"
mkdir -p "$root/$out_dir"
rsync -az -e "$rsh" "$dest:$remote_dir_abs/$out_dir/" "$root/$out_dir/"
if [ "${ARTEX_SKIP_FRONTEND:-0}" != "1" ]; then
  # Keep the local UI bundle current for later ARTEX_SKIP_FRONTEND=1 builds.
  mkdir -p "$root/server/webui/dist"
  rsync -az --delete -e "$rsh" "$dest:$remote_dir_abs/server/webui/dist/" "$root/server/webui/dist/"
fi

ok "Remote build finished; artifacts are in $root/$out_dir"
find "$root/$out_dir" -maxdepth 2 -type f \( -name artex -o -name artex.exe -o -name '*.zip' \) -exec ls -lh {} + 2>/dev/null || true

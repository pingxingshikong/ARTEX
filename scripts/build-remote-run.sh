#!/usr/bin/env bash
# Runs on the remote build machine; invoked by scripts/build-remote.sh.
#
# Prepares a usable PATH for non-interactive SSH sessions, takes a build lock
# in the checkout, skips `npm ci` (ARTEX_SKIP_NPM_CI=1) when
# web/package-lock.json is unchanged since the last successful install on this
# host, then runs ./build.sh with the given arguments. ARTEX_* variables
# forwarded by build-remote.sh are already in the environment.
#
# Environment:
#   ARTEX_BUILD_FORCE_NPM=1  Run npm ci even if package-lock.json is unchanged.
set -euo pipefail

# Non-interactive SSH sessions on macOS start with a minimal PATH.
export PATH="/opt/homebrew/opt/node@22/bin:/opt/homebrew/opt/go@1.26/bin:/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$PATH"
if [ -s "$HOME/.nvm/nvm.sh" ]; then
  # shellcheck disable=SC1091
  . "$HOME/.nvm/nvm.sh" >/dev/null 2>&1 || true
fi

# Without the Xcode command line tools, git on macOS is only a stub, and
# `go build` fails while stamping VCS info; turn that off in that case.
if [ "$(uname -s)" = "Darwin" ] && ! xcode-select -p >/dev/null 2>&1; then
  export GOFLAGS="${GOFLAGS:+$GOFLAGS }-buildvcs=false"
fi

cd "$(cd "$(dirname "$0")/.." && pwd)"

lock="$PWD/.artex-remote-build.lock"
if ! mkdir "$lock" 2>/dev/null; then
  echo "[x] another remote build is already running here; if none is, remove $lock" >&2
  exit 1
fi
trap 'rmdir "$lock" 2>/dev/null || true' EXIT

stamp="$PWD/.artex-npm-ci.sha256"
lock_hash=""
if [ -f web/package-lock.json ]; then
  if command -v shasum >/dev/null 2>&1; then
    lock_hash="$(shasum -a 256 web/package-lock.json | awk '{print $1}')"
  else
    lock_hash="$(sha256sum web/package-lock.json | awk '{print $1}')"
  fi
fi

# Reuse web/node_modules only when the lockfile still matches the one npm ci
# last installed on this host; a changed lockfile (or a forced run) does a full
# npm ci. An explicit ARTEX_SKIP_NPM_CI=1 from the caller always wins.
npm_ci_planned=0
if [ "${ARTEX_SKIP_NPM_CI:-0}" = "1" ]; then
  npm_ci_planned=0
elif [ "${ARTEX_BUILD_FORCE_NPM:-0}" != "1" ] && [ -d web/node_modules ] && [ -n "$lock_hash" ] \
     && [ -f "$stamp" ] && [ "$(cat "$stamp" 2>/dev/null || true)" = "$lock_hash" ]; then
  export ARTEX_SKIP_NPM_CI=1
else
  npm_ci_planned=1
fi

./build.sh "$@"

# Record the lockfile hash only after a build that actually ran npm ci.
if [ "$npm_ci_planned" = "1" ] && [ "${ARTEX_SKIP_FRONTEND:-0}" != "1" ] && [ -n "$lock_hash" ]; then
  printf '%s\n' "$lock_hash" > "$stamp"
fi

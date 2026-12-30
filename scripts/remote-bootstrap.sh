#!/usr/bin/env bash
# Checks (and with --install, installs) what a build host needs to run
# ./build.sh for ARTEX. Run on the build host; scripts/setup-remote.sh does it
# over SSH:
#
#   ssh buildmac 'bash -s -- --min-go 1.26.12' < scripts/remote-bootstrap.sh
#   ssh buildmac 'bash -s -- --min-go 1.26.12 --install' < scripts/remote-bootstrap.sh
#
# Options:
#   --min-go X.Y.Z    Minimum Go version (default: 1.26.12)
#   --min-node X.Y    Minimum Node.js version (default: 20.9)
#   --install         Install missing/outdated Go and Node.js with Homebrew (macOS)
#
# Power settings are not changed here; apply them with:
#   sudo pmset -a sleep 0 disksleep 0 womp 1 autorestart 1
set -u

usage() {
  cat <<'EOF'
Usage: remote-bootstrap.sh [--min-go X.Y.Z] [--min-node X.Y] [--install]
EOF
}

min_go="1.26.12"
min_node="20.9"
install=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --min-go) [ "$#" -ge 2 ] || { echo "--min-go requires a value" >&2; exit 2; }; min_go="$2"; shift 2 ;;
    --min-node) [ "$#" -ge 2 ] || { echo "--min-node requires a value" >&2; exit 2; }; min_node="$2"; shift 2 ;;
    --install) install=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

# Same PATH the remote build uses (Homebrew, keg-only node@22, nvm).
export PATH="/opt/homebrew/opt/node@22/bin:/opt/homebrew/opt/go@1.26/bin:/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$PATH"
if [ -s "$HOME/.nvm/nvm.sh" ]; then
  # shellcheck disable=SC1091
  . "$HOME/.nvm/nvm.sh" >/dev/null 2>&1 || true
fi

os="$(uname -s)"
arch="$(uname -m)"

# ver_ge A B: true (exit 0) when version A >= version B.
ver_ge() {
  awk -v a="$1" -v b="$2" 'BEGIN {
    na = split(a, x, "."); nb = split(b, y, ".")
    n = (na > nb) ? na : nb
    for (i = 1; i <= n; i++) {
      xi = (i <= na ? x[i] : 0) + 0; yi = (i <= nb ? y[i] : 0) + 0
      if (xi > yi) exit 0
      if (xi < yi) exit 1
    }
    exit 0
  }'
}

go_ok=0
node_ok=0
check_versions() {
  go_ver=""
  if command -v go >/dev/null 2>&1; then
    go_ver="$(go version 2>/dev/null | awk '{print $3}' | sed 's/^go//')"
    if [ -n "$go_ver" ] && ver_ge "$go_ver" "$min_go"; then go_ok=1; else go_ok=0; fi
  fi
  node_ver=""
  if command -v node >/dev/null 2>&1; then
    node_ver="$(node -v 2>/dev/null | sed 's/^v//')"
    if [ -n "$node_ver" ] && ver_ge "$node_ver" "$min_node"; then node_ok=1; else node_ok=0; fi
  fi
}
check_versions

brew_bin=""
for candidate in /opt/homebrew/bin/brew /usr/local/bin/brew; do
  [ -x "$candidate" ] && brew_bin="$candidate" && break
done

if [ "$install" = 1 ]; then
  if [ "$os" != "Darwin" ]; then
    echo "[!] --install only supports macOS with Homebrew; install Go >= $min_go and Node.js >= $min_node manually"
  elif [ -z "$brew_bin" ]; then
    echo "[!] Homebrew not found; install it first:"
    echo '    /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"'
  else
    if [ "$go_ok" != 1 ]; then
      echo "[*] brew install go (need >= $min_go)"
      "$brew_bin" install go || echo "[!] brew install go failed"
    fi
    if [ "$node_ok" != 1 ]; then
      echo "[*] brew install node@22 (need >= $min_node)"
      "$brew_bin" install node@22 || echo "[!] brew install node@22 failed"
    fi
    hash -r 2>/dev/null || true
    check_versions
  fi
fi

pass() { printf '  [ok]   %s\n' "$*"; }
miss() { printf '  [miss] %s\n' "$*"; problems=$((problems + 1)); }
warn() { printf '  [warn] %s\n' "$*"; warns=$((warns + 1)); }
note() { printf '  [info] %s\n' "$*"; }
problems=0
warns=0

printf 'Build host %s (%s), %s\n' "$(hostname -s 2>/dev/null || hostname)" "$os/$arch" "$(id -un)"
if command -v sysctl >/dev/null 2>&1; then
  if [ "$os" = "Darwin" ]; then
    note "cpu cores: $(sysctl -n hw.ncpu 2>/dev/null), memory: $(( $(sysctl -n hw.memsize 2>/dev/null || echo 0) / 1073741824 )) GiB"
  fi
fi

if [ "$go_ok" = 1 ]; then
  pass "go $go_ver ($(command -v go))"
else
  miss "Go >= $min_go (found: ${go_ver:-none}); install Go 1.26.12 from https://go.dev/dl/ or: brew install go"
fi

if [ "$node_ok" = 1 ]; then
  pass "node $node_ver ($(command -v node))"
else
  miss "Node.js >= $min_node (found: ${node_ver:-none}); install Node 22 (brew install node@22 or nvm install 22)"
fi

if command -v npm >/dev/null 2>&1; then
  pass "npm $(npm --version 2>/dev/null)"
else
  miss "npm not found (ships with Node.js)"
fi

if command -v rsync >/dev/null 2>&1; then
  rsync_line="$(rsync --version 2>/dev/null | head -1 || true)"
  pass "rsync ($rsync_line)"
else
  miss "rsync not found (build.sh uses it to copy web/out into server/webui/dist)"
fi

if command -v zip >/dev/null 2>&1; then
  pass "zip"
else
  miss "zip not found (needed for --release packaging)"
fi

if command -v git >/dev/null 2>&1; then
  pass "git $(git --version 2>/dev/null | awk '{print $3}')"
else
  warn "git not found: build.sh falls back to version 'dev' instead of git describe"
fi

if command -v upx >/dev/null 2>&1; then
  pass "upx $(upx --version 2>/dev/null | head -1 | awk '{print $2}')"
else
  note "upx not installed (optional; only needed for --upx)"
fi

if [ "$os" = "Darwin" ]; then
  if xcode-select -p >/dev/null 2>&1; then
    pass "Xcode command line tools"
  else
    note "Xcode command line tools not installed (optional for npm ci --ignore-scripts; xcode-select --install)"
  fi
  if command -v pmset >/dev/null 2>&1; then
    ac_sleep="$(pmset -g custom 2>/dev/null | awk '/^AC Power:/{a=1;next} /^Battery Power:/{a=0} a && $1=="sleep"{print $2}')"
    ac_disk="$(pmset -g custom 2>/dev/null | awk '/^AC Power:/{a=1;next} /^Battery Power:/{a=0} a && $1=="disksleep"{print $2}')"
    if [ -z "$ac_sleep" ]; then
      note "could not read pmset settings"
    elif [ "$ac_sleep" = "0" ] && [ "${ac_disk:-0}" = "0" ]; then
      pass "power: AC sleep disabled"
    else
      warn "AC sleep is on (sleep=${ac_sleep} disksleep=${ac_disk:-?}); a build can be interrupted when the Mac idles: sudo pmset -a sleep 0 disksleep 0 womp 1 autorestart 1"
    fi
  fi
fi

free_gb="$(df -Pk "$HOME" 2>/dev/null | awk 'NR==2 {print int($4 / 1048576)}')"
if [ -n "$free_gb" ]; then
  if [ "$free_gb" -ge 15 ]; then
    pass "free disk space in home: ${free_gb} GiB"
  else
    warn "free disk space in home: ${free_gb} GiB (Go cache, npm and dist need ~15 GiB)"
  fi
fi

if [ "$problems" -eq 0 ]; then
  printf '[+] build host ready (%d warnings)\n' "$warns"
  exit 0
fi
printf '[x] %d required tool(s) missing (%d warnings)\n' "$problems" "$warns"
exit 1

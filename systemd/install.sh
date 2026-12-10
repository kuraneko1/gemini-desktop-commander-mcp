#!/usr/bin/env bash
# Linux (systemd --user) installer and upgrader. Idempotent: re-run it after
# `git pull` to upgrade server.py, the unit files and the bridge packages.
#
# Usage: systemd/install.sh <public-host>      (e.g. my-pc.tailnet-name.ts.net)
# Optional environment:
#   MCP_NODE=/abs/path/to/node      node to run the bridge with (default: node in PATH)
#   MCP_PYTHON=/abs/path/to/python3 python for the proxy (default: python3 in PATH)
#   MCP_PROXY_PORT=8020 MCP_UPSTREAM_PORT=8010   ports (proxy / bridge)
set -euo pipefail

if [ $# -ne 1 ] || [ -z "$1" ]; then
  echo "Usage: $0 <public-host>   (e.g. my-pc.tailnet-name.ts.net)" >&2
  exit 1
fi

PUBLIC_HOST="$1"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
BRIDGE_UNIT="desktop-commander-bridge.service"
PROXY_UNIT="mcp-auth-proxy.service"
BRIDGE_PORT="${MCP_UPSTREAM_PORT:-8010}"
PROXY_PORT="${MCP_PROXY_PORT:-8020}"
HOME="${HOME%/}"
SERVICE_DIR="$HOME/services/mcp-auth-proxy"
BRIDGE_DIR="$HOME/services/mcp-bridge"
CONF_DIR="$HOME/.config/mcp-auth-proxy"
UNIT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"

die() { echo "Error: $*" >&2; exit 1; }

case "$PUBLIC_HOST" in
  *://*|*/*|*[[:space:]]*) die "pass the bare host name without scheme or path (e.g. my-pc.tailnet-name.ts.net)" ;;
esac
[[ "$PUBLIC_HOST" =~ ^[A-Za-z0-9.-]+(:[0-9]+)?$ ]] || die "invalid public host: $PUBLIC_HOST"
for p in "$BRIDGE_PORT" "$PROXY_PORT"; do
  if ! [[ "$p" =~ ^[0-9]+$ ]] || [ "$p" -lt 1 ] || [ "$p" -gt 65535 ]; then
    die "invalid port: $p"
  fi
done
[ "$BRIDGE_PORT" != "$PROXY_PORT" ] || die "MCP_PROXY_PORT and MCP_UPSTREAM_PORT must differ"

command -v systemctl >/dev/null 2>&1 || die "systemctl not found (this installer is for systemd-based Linux)"
if ! systemctl --user show-environment >/dev/null 2>&1; then
  die "cannot reach the systemd user manager (systemctl --user). Log in normally (not 'su'), or run 'sudo loginctl enable-linger $(id -un)' and export XDG_RUNTIME_DIR=/run/user/$(id -u)."
fi
# The units refer to files via %h (the user manager's home); make sure that is
# where this script installs them.
MANAGER_HOME="$(systemctl --user show-environment 2>/dev/null | sed -n 's/^HOME=//p' | head -n 1 || true)"
if [ -n "$MANAGER_HOME" ] && [ "${MANAGER_HOME%/}" != "${HOME%/}" ]; then
  die "HOME ($HOME) differs from the systemd user manager's home ($MANAGER_HOME); run this as the service user with its normal HOME."
fi

# node: an fnm "multishell" path is a per-shell temporary symlink, so use the
# real binary behind it; anything else (nvm, NodeSource, volta/asdf shims) is
# kept as found so package-manager upgrades keep working.
NODE_BIN="${MCP_NODE:-$(command -v node || true)}"
[ -n "$NODE_BIN" ] || die "node not found in PATH. Install Node.js 22.12+ first (or set MCP_NODE)."
case "$NODE_BIN" in
  *fnm_multishells*|/tmp/*|/run/*) NODE_BIN="$("$NODE_BIN" -p 'process.execPath')" ;;
esac
PYTHON_BIN="${MCP_PYTHON:-$(command -v python3 || true)}"
[ -n "$PYTHON_BIN" ] || die "python3 not found in PATH. Install Python 3.9+ first (or set MCP_PYTHON)."
"$PYTHON_BIN" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)' \
  || die "Python 3.9+ is required ($PYTHON_BIN is $("$PYTHON_BIN" -V 2>&1))."
for b in "$NODE_BIN" "$PYTHON_BIN"; do
  case "$b" in /*) ;; *) die "not an absolute path: $b" ;; esac
  # These are written into the unit files (systemd and /bin/sh quoting).
  [[ "$b" =~ ^[A-Za-z0-9_./@+-]+$ ]] || die "unsupported characters in path '$b' (set MCP_NODE / MCP_PYTHON to a path without spaces or quotes)"
done
NODE_DIR="$(dirname "$NODE_BIN")"

# --- listener ownership (never take over a port held by something else) ----
unit_of_pid() {  # prints the .service unit a PID belongs to (cgroup), if any
  local pid="$1"
  [ -r "/proc/$pid/cgroup" ] || return 0
  tr '/' '\n' < "/proc/$pid/cgroup" | grep -E '\.service$' | tail -n 1 || true
}
port_owner_report() {  # <port> -> "pid=<pid> unit=<unit>" lines; "pid=?" if not visible
  local port="$1" lines pids pid
  lines="$(ss -Hltnp "sport = :$port" 2>/dev/null || true)"
  [ -n "$lines" ] || return 0
  pids="$(printf '%s\n' "$lines" | grep -o 'pid=[0-9]*' | cut -d= -f2 | sort -u || true)"
  if [ -z "$pids" ]; then
    echo "pid=? unit=?"
    return 0
  fi
  for pid in $pids; do
    echo "pid=$pid unit=$(unit_of_pid "$pid")"
  done
}
check_port_free_or_ours() {  # <port> <our unit>
  local port="$1" unit="$2" line pid
  command -v ss >/dev/null 2>&1 || { echo "Warning: 'ss' not found; skipping port ownership check for $port" >&2; return 0; }
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in
      *" unit=$unit") ;;
      *)
        echo "Error: 127.0.0.1:$port is already in use by something other than $unit ($line)." >&2
        pid="${line#pid=}"
        pid="${pid%% *}"
        if [[ "$pid" =~ ^[0-9]+$ ]]; then
          ps -o pid=,args= -p "$pid" >&2 || true
        fi
        echo "If it is an older copy of this bridge/proxy under another unit name, stop and disable it first" >&2
        echo "(e.g. systemctl --user disable --now <that-unit>), or choose other ports via MCP_UPSTREAM_PORT / MCP_PROXY_PORT." >&2
        exit 1
        ;;
    esac
  done < <(port_owner_report "$port")
}

check_port_free_or_ours "$BRIDGE_PORT" "$BRIDGE_UNIT"
check_port_free_or_ours "$PROXY_PORT" "$PROXY_UNIT"

# --- 1. bridge packages (fixed local install, no npx) -----------------------
ENTRIES="$("$REPO_DIR/bridge/install.sh" "$NODE_BIN" "$BRIDGE_DIR")"
SG_JS="$(printf '%s\n' "$ENTRIES" | sed -n 's/^SUPERGATEWAY_JS=//p')"
DC_JS="$(printf '%s\n' "$ENTRIES" | sed -n 's/^DESKTOP_COMMANDER_JS=//p')"
if [ -z "$SG_JS" ] || [ -z "$DC_JS" ]; then
  die "bridge/install.sh did not report the entry points"
fi
# Written into the unit relative to %h.
case "$SG_JS" in "$HOME"/*) SG_REL="${SG_JS#"$HOME"/}" ;; *) die "unexpected entry path $SG_JS" ;; esac
case "$DC_JS" in "$HOME"/*) DC_REL="${DC_JS#"$HOME"/}" ;; *) die "unexpected entry path $DC_JS" ;; esac
for r in "$SG_REL" "$DC_REL"; do
  [[ "$r" =~ ^[A-Za-z0-9_./@+-]+$ ]] || die "unsupported characters in entry path '$r'"
done

# --- 2. proxy ----------------------------------------------------------------
mkdir -p "$SERVICE_DIR" "$CONF_DIR" "$UNIT_DIR"
chmod 700 "$CONF_DIR"
cp "$REPO_DIR/proxy/server.py" "$SERVICE_DIR/server.py.tmp"
mv -f "$SERVICE_DIR/server.py.tmp" "$SERVICE_DIR/server.py"

# --- 3. unit files -----------------------------------------------------------
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

# Same PATH as systemd's default, with node's directory first so commands that
# Desktop Commander runs (npm, npx, node) use the same Node.js.
DEFAULT_PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
case ":$DEFAULT_PATH:" in
  *":$NODE_DIR:"*) UNIT_PATH="$DEFAULT_PATH" ;;
  *) UNIT_PATH="$NODE_DIR:$DEFAULT_PATH" ;;
esac

sed \
  -e "s|^Environment=PATH=.*|Environment=PATH=${UNIT_PATH}|" \
  -e "/^ExecStart=/s|/usr/bin/node|${NODE_BIN}|g" \
  -e "/^ExecStart=/s|%h/services/mcp-bridge/node_modules/supergateway/dist/index.js|%h/${SG_REL}|" \
  -e "/^ExecStart=/s|%h/services/mcp-bridge/node_modules/@wonderwhy-er/desktop-commander/dist/index.js|%h/${DC_REL}|" \
  -e "/^ExecStart=/s|--port 8010 |--port ${BRIDGE_PORT} |" \
  "$SCRIPT_DIR/$BRIDGE_UNIT" > "$TMP_DIR/$BRIDGE_UNIT"
sed \
  -e "s|^ExecStart=/usr/bin/python3 |ExecStart=${PYTHON_BIN} |" \
  -e "s|^Environment=MCP_PROXY_PORT=.*|Environment=MCP_PROXY_PORT=${PROXY_PORT}|" \
  -e "s|^Environment=MCP_UPSTREAM_PORT=.*|Environment=MCP_UPSTREAM_PORT=${BRIDGE_PORT}|" \
  -e "s|^Environment=MCP_PUBLIC_HOST=.*|Environment=MCP_PUBLIC_HOST=${PUBLIC_HOST}|" \
  "$SCRIPT_DIR/$PROXY_UNIT" > "$TMP_DIR/$PROXY_UNIT"

grep -q "^ExecStart=${NODE_BIN} \"%h/${SG_REL}\" --stdio \"'${NODE_BIN}' '%h/${DC_REL}'\" .*--host 127.0.0.1 --port ${BRIDGE_PORT} " "$TMP_DIR/$BRIDGE_UNIT" \
  || die "failed to render $BRIDGE_UNIT (template changed?)"
grep -q "^Environment=MCP_PUBLIC_HOST=${PUBLIC_HOST}\$" "$TMP_DIR/$PROXY_UNIT" \
  || die "failed to render $PROXY_UNIT (template changed?)"

STAMP="$(date +%Y%m%d%H%M%S)"
for unit in "$BRIDGE_UNIT" "$PROXY_UNIT"; do
  dest="$UNIT_DIR/$unit"
  if [ -e "$dest" ] || [ -L "$dest" ]; then
    if ! cmp -s "$TMP_DIR/$unit" "$dest"; then
      mkdir -p "$SERVICE_DIR/unit-backup"
      cp -p "$dest" "$SERVICE_DIR/unit-backup/$unit.$STAMP" 2>/dev/null || cp "$dest" "$SERVICE_DIR/unit-backup/$unit.$STAMP"
      echo "Note: replaced existing $dest (backup: $SERVICE_DIR/unit-backup/$unit.$STAMP)." >&2
      echo "      Move any custom settings into a drop-in: systemctl --user edit $unit" >&2
    fi
  fi
  # mv replaces a symlinked unit instead of writing through it.
  cp "$TMP_DIR/$unit" "$UNIT_DIR/.$unit.tmp"
  chmod 644 "$UNIT_DIR/.$unit.tmp"
  mv -f "$UNIT_DIR/.$unit.tmp" "$dest"
done

# --- 4. (re)start: `enable --now` alone would leave an already running old
# process in place, so restart explicitly (bridge first). ------------------
systemctl --user daemon-reload
systemctl --user enable "$BRIDGE_UNIT" "$PROXY_UNIT" >/dev/null
systemctl --user reset-failed "$BRIDGE_UNIT" "$PROXY_UNIT" >/dev/null 2>&1 || true
systemctl --user restart "$BRIDGE_UNIT"
systemctl --user restart "$PROXY_UNIT"

# --- 5. verify -----------------------------------------------------------------
listening_as() {  # <port> <unit>: true when the port is listened on by <unit>
  local report
  command -v ss >/dev/null 2>&1 || return 0
  report="$(port_owner_report "$1")"
  [ -n "$report" ] && [ -z "$(printf '%s\n' "$report" | grep -v " unit=$2\$" || true)" ]
}
healthz_ok() {
  "$PYTHON_BIN" - "$PROXY_PORT" <<'PY' >/dev/null 2>&1
import sys, urllib.request
with urllib.request.urlopen(f"http://127.0.0.1:{sys.argv[1]}/healthz", timeout=2) as r:
    sys.exit(0 if r.read().strip() == b"ok" else 1)
PY
}
ok=0
for _ in $(seq 1 90); do
  if listening_as "$BRIDGE_PORT" "$BRIDGE_UNIT" && listening_as "$PROXY_PORT" "$PROXY_UNIT" && healthz_ok; then
    ok=1
    break
  fi
  sleep 1
done
if [ "$ok" != 1 ]; then
  systemctl --user --no-pager status "$BRIDGE_UNIT" "$PROXY_UNIT" >&2 || true
  die "services did not become ready on 127.0.0.1:$BRIDGE_PORT / 127.0.0.1:$PROXY_PORT. Logs: journalctl --user -u $BRIDGE_UNIT -u $PROXY_UNIT"
fi

echo "Installed and started systemd user services:"
echo "  - $BRIDGE_UNIT (127.0.0.1:$BRIDGE_PORT, $BRIDGE_DIR)"
echo "  - $PROXY_UNIT (127.0.0.1:$PROXY_PORT, MCP_PUBLIC_HOST=$PUBLIC_HOST)"
echo "Logs: journalctl --user -u $PROXY_UNIT -f"
if command -v loginctl >/dev/null 2>&1 && [ "$(loginctl show-user "$(id -un)" -p Linger --value 2>/dev/null || true)" = "no" ]; then
  echo "Hint: to keep the services running after you log out, run once: sudo loginctl enable-linger $(id -un)"
fi

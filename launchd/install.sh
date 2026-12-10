#!/usr/bin/env bash
# macOS (launchd) installer and upgrader. Idempotent: re-run it after
# `git pull` to upgrade server.py, the LaunchAgents and the bridge packages.
#
# Usage: launchd/install.sh <public-host>      (e.g. my-mac.tailnet-name.ts.net)
# Optional environment:
#   MCP_NODE=/abs/path/to/node      node to run the bridge with (default: node in PATH)
#   MCP_PYTHON=/abs/path/to/python3 python for the proxy (default: python3 in PATH)
#   MCP_PROXY_PORT=8020 MCP_UPSTREAM_PORT=8010   ports (proxy / bridge)
set -euo pipefail

if [ $# -ne 1 ] || [ -z "$1" ]; then
  echo "Usage: $0 <public-host>   (e.g. my-mac.tailnet-name.ts.net)" >&2
  exit 1
fi

PUBLIC_HOST="$1"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
HOME="${HOME%/}"
BRIDGE_PORT="${MCP_UPSTREAM_PORT:-8010}"
PROXY_PORT="${MCP_PROXY_PORT:-8020}"
SERVICE_DIR="$HOME/services/mcp-auth-proxy"
BRIDGE_DIR="$HOME/services/mcp-bridge"
CONF_DIR="$HOME/.config/mcp-auth-proxy"
LOG_DIR="$HOME/Library/Logs"
AGENT_DIR="$HOME/Library/LaunchAgents"
BRIDGE_LABEL="com.mcp.desktop-commander-bridge"
PROXY_LABEL="com.mcp.auth-proxy"
BRIDGE_PLIST="$AGENT_DIR/$BRIDGE_LABEL.plist"
PROXY_PLIST="$AGENT_DIR/$PROXY_LABEL.plist"
BRIDGE_LOG="$LOG_DIR/desktop-commander-bridge.log"
PROXY_LOG="$LOG_DIR/mcp-auth-proxy.log"
UID_NUM="$(id -u)"

die() { echo "Error: $*" >&2; exit 1; }

case "$PUBLIC_HOST" in
  *://*|*/*|*[[:space:]]*) die "pass the bare host name without scheme or path (e.g. my-mac.tailnet-name.ts.net)" ;;
esac
[[ "$PUBLIC_HOST" =~ ^[A-Za-z0-9.-]+(:[0-9]+)?$ ]] || die "invalid public host: $PUBLIC_HOST"
for p in "$BRIDGE_PORT" "$PROXY_PORT"; do
  if ! [[ "$p" =~ ^[0-9]+$ ]] || [ "$p" -lt 1 ] || [ "$p" -gt 65535 ]; then
    die "invalid port: $p"
  fi
done
[ "$BRIDGE_PORT" != "$PROXY_PORT" ] || die "MCP_PROXY_PORT and MCP_UPSTREAM_PORT must differ"
command -v launchctl >/dev/null 2>&1 || die "launchctl not found (this installer is for macOS)"

# launchd starts agents with a minimal PATH, so absolute paths are baked in.
# An fnm "multishell" path is a per-shell temporary symlink: use the real
# binary behind it. Anything else (Homebrew's /opt/homebrew/bin/node, nvm,
# volta/asdf shims) is kept as found so package-manager upgrades keep working.
NODE_BIN="${MCP_NODE:-$(command -v node || true)}"
[ -n "$NODE_BIN" ] || die "node not found in PATH. Install Node.js 22.12+ first (or set MCP_NODE)."
case "$NODE_BIN" in
  *fnm_multishells*|/tmp/*|/private/tmp/*|/private/var/folders/*|/var/folders/*) NODE_BIN="$("$NODE_BIN" -p 'process.execPath')" ;;
esac
PYTHON_BIN="${MCP_PYTHON:-$(command -v python3 || true)}"
[ -n "$PYTHON_BIN" ] || die "python3 not found in PATH. Install Python 3.9+ first (or set MCP_PYTHON)."
"$PYTHON_BIN" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)' \
  || die "Python 3.9+ is required ($PYTHON_BIN is $("$PYTHON_BIN" -V 2>&1))."
for b in "$NODE_BIN" "$PYTHON_BIN"; do
  case "$b" in /*) ;; *) die "not an absolute path: $b" ;; esac
done
NODE_DIR="$(dirname "$NODE_BIN")"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

# --- launchd / process helpers ---------------------------------------------
job_pid() {  # <label> -> PID of the running job (empty if none)
  local out
  out="$(launchctl print "gui/$UID_NUM/$1" 2>/dev/null)" || return 0
  printf '%s\n' "$out" | awk '$1 == "pid" && $2 == "=" { print $3; exit }' || true
}
listener_pids() {  # <port> -> PIDs listening on TCP <port> (own processes only)
  lsof -nP -iTCP:"$1" -sTCP:LISTEN -t 2>/dev/null | sort -u || true
}
in_tree() {  # <pid> <root-pid>: true if pid is root or one of its descendants
  local pid="$1" root="$2" i=0
  [ -n "$root" ] || return 1
  while [ -n "$pid" ] && [ "$pid" -gt 1 ] && [ "$i" -lt 64 ]; do
    [ "$pid" = "$root" ] && return 0
    pid="$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ' || true)"
    i=$((i + 1))
  done
  return 1
}
port_held_by_other() {  # <port> <label>: prints the first foreign listener PID
  local port="$1" label="$2" root pid
  root="$(job_pid "$label")"
  for pid in $(listener_pids "$port"); do
    if ! in_tree "$pid" "$root"; then
      echo "$pid"
      return 0
    fi
  done
}
check_port_free_or_ours() {  # <port> <label>
  local pid
  pid="$(port_held_by_other "$1" "$2")"
  if [ -n "$pid" ]; then
    echo "Error: 127.0.0.1:$1 is already in use by a process that is not $2:" >&2
    ps -o pid=,args= -p "$pid" >&2 || true
    die "stop it first, or choose other ports via MCP_UPSTREAM_PORT / MCP_PROXY_PORT."
  fi
}
bootout_wait() {  # <label>
  local i
  launchctl bootout "gui/$UID_NUM/$1" >/dev/null 2>&1 || true
  for i in $(seq 1 100); do
    launchctl print "gui/$UID_NUM/$1" >/dev/null 2>&1 || return 0
    sleep 0.1
  done
  die "launchd did not unload $1 (try: launchctl bootout gui/$UID_NUM/$1)"
}
wait_port_released() {  # <port>
  local i
  for i in $(seq 1 60); do
    [ -z "$(listener_pids "$1")" ] && return 0
    sleep 0.5
  done
  echo "Error: 127.0.0.1:$1 is still in use after stopping the old service:" >&2
  ps -o pid=,args= -p "$(listener_pids "$1" | head -n 1)" >&2 || true
  exit 1
}
bootstrap_retry() {  # <label> <plist>
  local i
  # A previous `launchctl disable` would make bootstrap fail.
  launchctl enable "gui/$UID_NUM/$1" >/dev/null 2>&1 || true
  for i in 1 2 3 4 5; do
    # bootstrap right after bootout can transiently fail with "5: Input/output error".
    if launchctl bootstrap "gui/$UID_NUM" "$2" 2>"$TMP_DIR/bootstrap.err"; then
      return 0
    fi
    sleep 1
  done
  cat "$TMP_DIR/bootstrap.err" >&2
  die "launchctl bootstrap failed for $2"
}
listening_as() {  # <port> <label>: true when <label>'s process tree listens on <port>
  local pids root pid
  pids="$(listener_pids "$1")"
  [ -n "$pids" ] || return 1
  root="$(job_pid "$2")"
  for pid in $pids; do
    in_tree "$pid" "$root" || return 1
  done
}
healthz_ok() {
  "$PYTHON_BIN" - "$PROXY_PORT" <<'PY' >/dev/null 2>&1
import sys, urllib.request
with urllib.request.urlopen(f"http://127.0.0.1:{sys.argv[1]}/healthz", timeout=2) as r:
    sys.exit(0 if r.read().strip() == b"ok" else 1)
PY
}
sh_quote() {  # quote one word for /bin/sh (supergateway runs --stdio through it)
  printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

check_port_free_or_ours "$BRIDGE_PORT" "$BRIDGE_LABEL"
check_port_free_or_ours "$PROXY_PORT" "$PROXY_LABEL"

# --- 1. bridge packages (fixed local install, no npx) -----------------------
ENTRIES="$("$REPO_DIR/bridge/install.sh" "$NODE_BIN" "$BRIDGE_DIR")"
SG_JS="$(printf '%s\n' "$ENTRIES" | sed -n 's/^SUPERGATEWAY_JS=//p')"
DC_JS="$(printf '%s\n' "$ENTRIES" | sed -n 's/^DESKTOP_COMMANDER_JS=//p')"
if [ -z "$SG_JS" ] || [ -z "$DC_JS" ]; then
  die "bridge/install.sh did not report the entry points"
fi

# --- 2. proxy + wrapper --------------------------------------------------------
mkdir -p "$SERVICE_DIR" "$CONF_DIR" "$LOG_DIR" "$AGENT_DIR"
chmod 700 "$CONF_DIR"
cp "$REPO_DIR/proxy/server.py" "$SERVICE_DIR/server.py.tmp"
mv -f "$SERVICE_DIR/server.py.tmp" "$SERVICE_DIR/server.py"
cp "$SCRIPT_DIR/run-with-log.sh" "$SERVICE_DIR/run-with-log.sh.tmp"
chmod 755 "$SERVICE_DIR/run-with-log.sh.tmp"
mv -f "$SERVICE_DIR/run-with-log.sh.tmp" "$SERVICE_DIR/run-with-log.sh"

# --- 3. LaunchAgent plists (plistlib does all XML escaping) ------------------
# Environment keys that are not managed here (e.g. MCP_TRUSTED_REDIRECT_HOSTS
# added by hand) are carried over from an existing plist.
write_plist() {  # <out> <existing> <label> <log> <workdir> <nargs> <args...> <KEY=VALUE...>
  "$PYTHON_BIN" - "$@" <<'PY'
import os, plistlib, sys
out, existing, label, log, workdir, nargs = sys.argv[1:7]
rest = sys.argv[7:]
args, env_pairs = rest[:int(nargs)], rest[int(nargs):]
env = dict(p.split("=", 1) for p in env_pairs)
kept = []
try:
    with open(existing, "rb") as f:
        old_env = plistlib.load(f).get("EnvironmentVariables") or {}
    for k, v in old_env.items():
        if k not in env and isinstance(v, str):
            env[k] = v
            kept.append(k)
except (OSError, plistlib.InvalidFileException, AttributeError, ValueError):
    pass
plist = {
    "Label": label,
    "ProgramArguments": args,
    "EnvironmentVariables": env,
    "WorkingDirectory": workdir,
    "RunAtLoad": True,
    "KeepAlive": True,
    "StandardOutPath": log,
    "StandardErrorPath": log,
}
with open(out, "wb") as f:
    plistlib.dump(plist, f)
if kept:
    print(f"Note: kept custom environment from the existing {label} plist: {', '.join(sorted(kept))}", file=sys.stderr)
PY
}

LAUNCH_PATH="${NODE_DIR}:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
BRIDGE_ARGS=(
  /bin/sh "$SERVICE_DIR/run-with-log.sh" "$BRIDGE_LOG"
  "$NODE_BIN" "$SG_JS"
  --stdio "$(sh_quote "$NODE_BIN") $(sh_quote "$DC_JS")"
  --outputTransport streamableHttp --stateful
  --host 127.0.0.1 --port "$BRIDGE_PORT" --streamableHttpPath /mcp
)
PROXY_ARGS=(
  /bin/sh "$SERVICE_DIR/run-with-log.sh" "$PROXY_LOG"
  "$PYTHON_BIN" "$SERVICE_DIR/server.py"
)
write_plist "$TMP_DIR/bridge.plist" "$BRIDGE_PLIST" "$BRIDGE_LABEL" "$BRIDGE_LOG" "$HOME" \
  "${#BRIDGE_ARGS[@]}" "${BRIDGE_ARGS[@]}" \
  "PATH=$LAUNCH_PATH"
write_plist "$TMP_DIR/proxy.plist" "$PROXY_PLIST" "$PROXY_LABEL" "$PROXY_LOG" "$HOME" \
  "${#PROXY_ARGS[@]}" "${PROXY_ARGS[@]}" \
  "PYTHONUNBUFFERED=1" "MCP_PROXY_PORT=$PROXY_PORT" "MCP_UPSTREAM_PORT=$BRIDGE_PORT" \
  "MCP_PROXY_CONF=$CONF_DIR" "MCP_PUBLIC_HOST=$PUBLIC_HOST"
if command -v plutil >/dev/null 2>&1; then
  plutil -lint "$TMP_DIR/bridge.plist" "$TMP_DIR/proxy.plist" >/dev/null
fi

# --- 4. (re)load: proxy down, bridge down, bridge up, proxy up --------------
bootout_wait "$PROXY_LABEL"
bootout_wait "$BRIDGE_LABEL"
wait_port_released "$PROXY_PORT"
wait_port_released "$BRIDGE_PORT"

# launchd refuses group/world-writable plists, so do not depend on umask.
install -m 644 "$TMP_DIR/bridge.plist" "$BRIDGE_PLIST"
install -m 644 "$TMP_DIR/proxy.plist" "$PROXY_PLIST"

bootstrap_retry "$BRIDGE_LABEL" "$BRIDGE_PLIST"
bootstrap_retry "$PROXY_LABEL" "$PROXY_PLIST"

# --- 5. verify -----------------------------------------------------------------
ok=0
for _ in $(seq 1 90); do
  if listening_as "$BRIDGE_PORT" "$BRIDGE_LABEL" && listening_as "$PROXY_PORT" "$PROXY_LABEL" && healthz_ok; then
    ok=1
    break
  fi
  sleep 1
done
if [ "$ok" != 1 ]; then
  echo "--- tail $BRIDGE_LOG" >&2; tail -n 30 "$BRIDGE_LOG" >&2 2>/dev/null || true
  echo "--- tail $PROXY_LOG" >&2; tail -n 30 "$PROXY_LOG" >&2 2>/dev/null || true
  die "services did not become ready on 127.0.0.1:$BRIDGE_PORT / 127.0.0.1:$PROXY_PORT"
fi

echo "Installed and started LaunchAgents:"
echo "  - $BRIDGE_LABEL (127.0.0.1:$BRIDGE_PORT, $BRIDGE_DIR)"
echo "  - $PROXY_LABEL (127.0.0.1:$PROXY_PORT, MCP_PUBLIC_HOST=$PUBLIC_HOST)"
echo "Logs: $PROXY_LOG (rotated to .old above 10 MiB at each start)"

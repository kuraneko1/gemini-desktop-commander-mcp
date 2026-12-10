#!/usr/bin/env bash
# Install or upgrade supergateway + Desktop Commander into a fixed local
# directory (default layout: ~/services/mcp-bridge) and print the absolute
# paths of their JS entry points.
#
# Used by systemd/install.sh, launchd/install.sh and CI. Running from a fixed
# directory (instead of `npx -y ...`) means nothing lives in ~/.npm/_npx, so an
# npx cache purge can no longer pull files out from under a running bridge
# (issue #8: endless ENOENT stack traces).
#
# Usage: bridge/install.sh <absolute-node-binary> <bridge-dir>
# stdout: exactly two lines, SUPERGATEWAY_JS=<path> and DESKTOP_COMMANDER_JS=<path>
#         (all npm output goes to stderr).
# Re-running it is the upgrade path: `npm update` moves both packages (and their
# dependencies) to the newest versions allowed by bridge/package.json.
set -euo pipefail

if [ $# -ne 2 ]; then
  echo "Usage: $0 <absolute-node-binary> <bridge-dir>" >&2
  exit 2
fi

NODE_BIN="$1"
BRIDGE_DIR="$2"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
MIN_NODE="22.12.0"   # @wonderwhy-er/desktop-commander engines.node

case "$NODE_BIN" in
  /*) ;;
  *) echo "Error: node path must be absolute: $NODE_BIN" >&2; exit 1 ;;
esac
if [ ! -x "$NODE_BIN" ]; then
  echo "Error: node binary not executable: $NODE_BIN" >&2
  exit 1
fi

# shellcheck disable=SC2016  # JavaScript, not shell
if ! "$NODE_BIN" -e '
const want = process.argv[1].split(".").map(Number);
const have = process.versions.node.split(".").map(Number);
for (let i = 0; i < 3; i++) {
  if (have[i] > want[i]) process.exit(0);
  if (have[i] < want[i]) process.exit(1);
}' "$MIN_NODE"; then
  echo "Error: Node.js >= ${MIN_NODE} is required (found $("$NODE_BIN" --version) at ${NODE_BIN})." >&2
  exit 1
fi

NODE_DIR="$(dirname "$NODE_BIN")"
NPM_BIN="${NODE_DIR}/npm"
if [ ! -x "$NPM_BIN" ]; then
  NPM_BIN="$(command -v npm || true)"
fi
if [ -z "$NPM_BIN" ]; then
  echo "Error: npm not found (looked next to ${NODE_BIN} and in PATH)." >&2
  exit 1
fi

mkdir -p "$BRIDGE_DIR"
cp "$SCRIPT_DIR/package.json" "$BRIDGE_DIR/package.json"

# npm and the packages' install scripts (ripgrep / puppeteer downloads) must
# run on the same node that will run the bridge.
echo "Installing/updating supergateway + Desktop Commander in ${BRIDGE_DIR} ..." >&2
(
  cd "$BRIDGE_DIR"
  PATH="${NODE_DIR}:${PATH}" "$NPM_BIN" update --no-audit --no-fund --no-update-notifier
) 1>&2

# Resolve each package's CLI entry from its package.json "bin" so a moved
# entry file is caught here instead of at service start.
resolve_bin() {
  # shellcheck disable=SC2016  # JavaScript, not shell
  "$NODE_BIN" -e '
const fs = require("fs");
const path = require("path");
const [dir, pkg, name] = process.argv.slice(1);
const root = path.join(dir, "node_modules", pkg);
const meta = JSON.parse(fs.readFileSync(path.join(root, "package.json"), "utf8"));
const rel = typeof meta.bin === "string" ? meta.bin : (meta.bin || {})[name];
if (!rel) { console.error(`${pkg}: no "${name}" bin entry`); process.exit(1); }
const abs = path.resolve(root, rel);
fs.accessSync(abs, fs.constants.R_OK);
process.stdout.write(abs);
' "$BRIDGE_DIR" "$1" "$2"
}

SG_JS="$(resolve_bin supergateway supergateway)"
DC_JS="$(resolve_bin @wonderwhy-er/desktop-commander desktop-commander)"

# Cheap smoke test: the gateway module loads with this node.
"$NODE_BIN" "$SG_JS" --version >/dev/null

echo "SUPERGATEWAY_JS=${SG_JS}"
echo "DESKTOP_COMMANDER_JS=${DC_JS}"

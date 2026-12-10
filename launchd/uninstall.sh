#!/usr/bin/env bash
# Unload and remove the LaunchAgents installed by launchd/install.sh.
# Data is kept: ~/services/mcp-bridge, ~/services/mcp-auth-proxy,
# ~/.config/mcp-auth-proxy (secrets) and ~/Library/Logs/*.log stay.
set -euo pipefail

UID_NUM="$(id -u)"
AGENT_DIR="$HOME/Library/LaunchAgents"

for label in com.mcp.auth-proxy com.mcp.desktop-commander-bridge; do
  plist="${AGENT_DIR}/${label}.plist"
  if [ -f "$plist" ] || launchctl print "gui/${UID_NUM}/${label}" >/dev/null 2>&1; then
    # Boot out by label: works even if the plist was edited or already deleted.
    launchctl bootout "gui/${UID_NUM}/${label}" >/dev/null 2>&1 || true
    for _ in $(seq 1 100); do
      launchctl print "gui/${UID_NUM}/${label}" >/dev/null 2>&1 || break
      sleep 0.1
    done
    rm -f "$plist"
    echo "Removed $label"
  fi
done

echo "Kept: $HOME/services/mcp-bridge, $HOME/services/mcp-auth-proxy, $HOME/.config/mcp-auth-proxy (delete them manually if no longer needed)."

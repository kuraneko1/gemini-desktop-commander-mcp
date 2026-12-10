#!/usr/bin/env bash
# Stop, disable and remove the systemd user services installed by
# systemd/install.sh. Data is kept: ~/services/mcp-bridge,
# ~/services/mcp-auth-proxy and ~/.config/mcp-auth-proxy (secrets) stay.
set -euo pipefail

UNIT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"

for unit in mcp-auth-proxy.service desktop-commander-bridge.service; do
  if systemctl --user cat "$unit" >/dev/null 2>&1 || [ -e "$UNIT_DIR/$unit" ]; then
    systemctl --user disable --now "$unit" >/dev/null 2>&1 || true
    rm -f "$UNIT_DIR/$unit"
    echo "Removed $unit"
  fi
done
systemctl --user daemon-reload
systemctl --user reset-failed mcp-auth-proxy.service desktop-commander-bridge.service >/dev/null 2>&1 || true

echo "Kept: $HOME/services/mcp-bridge, $HOME/services/mcp-auth-proxy, $HOME/.config/mcp-auth-proxy (delete them manually if no longer needed)."

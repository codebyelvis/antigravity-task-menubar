#!/usr/bin/env bash
set -euo pipefail

PLUGIN_DIR="$HOME/.gemini/config/plugins/agy-task-menubar"
PLIST_PATH="$HOME/Library/LaunchAgents/com.elvis.agy-task-menubar.plist"
UID_NUM="$(id -u)"

launchctl bootout "gui/$UID_NUM" "$PLIST_PATH" 2>/dev/null || true
rm -f "$PLIST_PATH"
rm -rf "$PLUGIN_DIR"

echo "[uninstall] Removed LaunchAgent and plugin directory ($PLUGIN_DIR)."
echo "[uninstall] State directory ~/.gemini/antigravity/task-monitor was left intact (remove manually if desired)."

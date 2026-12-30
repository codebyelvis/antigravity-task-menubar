#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PLUGIN_DIR="$HOME/.gemini/config/plugins/agy-task-menubar"
LAUNCH_AGENTS_DIR="$HOME/Library/LaunchAgents"
PLIST_PATH="$LAUNCH_AGENTS_DIR/com.elvis.agy-task-menubar.plist"
LOG_DIR="$HOME/.gemini/antigravity/task-monitor"
UID_NUM="$(id -u)"

bash "$ROOT_DIR/scripts/build.sh"

mkdir -p "$PLUGIN_DIR/bin" "$LAUNCH_AGENTS_DIR" "$LOG_DIR"
chmod 700 "$LOG_DIR"

cp "$ROOT_DIR/plugin/plugin.json" "$PLUGIN_DIR/plugin.json.tmp.$$"
mv -f "$PLUGIN_DIR/plugin.json.tmp.$$" "$PLUGIN_DIR/plugin.json"
cp "$ROOT_DIR/plugin/hooks.json" "$PLUGIN_DIR/hooks.json.tmp.$$"
mv -f "$PLUGIN_DIR/hooks.json.tmp.$$" "$PLUGIN_DIR/hooks.json"
cp "$ROOT_DIR/build/agy-task-menubar" "$PLUGIN_DIR/bin/agy-task-menubar.tmp.$$"
chmod +x "$PLUGIN_DIR/bin/agy-task-menubar.tmp.$$"
mv -f "$PLUGIN_DIR/bin/agy-task-menubar.tmp.$$" "$PLUGIN_DIR/bin/agy-task-menubar"

cat > "$PLIST_PATH" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>com.elvis.agy-task-menubar</string>
  <key>ProgramArguments</key>
  <array>
    <string>$PLUGIN_DIR/bin/agy-task-menubar</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>ProcessType</key>
  <string>Interactive</string>
  <key>StandardOutPath</key>
  <string>$LOG_DIR/menubar.out.log</string>
  <key>StandardErrorPath</key>
  <string>$LOG_DIR/menubar.err.log</string>
</dict>
</plist>
EOF

# Reload LaunchAgent cleanly
launchctl bootout "gui/$UID_NUM" "$PLIST_PATH" 2>/dev/null || true
launchctl bootstrap "gui/$UID_NUM" "$PLIST_PATH"
launchctl kickstart -k "gui/$UID_NUM/com.elvis.agy-task-menubar"

echo "[install] Installed AGY plugin at: $PLUGIN_DIR"
echo "[install] Installed & started LaunchAgent: $PLIST_PATH"

#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/build"

# 1. Build main native binary with -warnings-as-errors
bash "$ROOT_DIR/scripts/build.sh"

# 2. Build & run unit test suite with -warnings-as-errors
echo "[verify] Compiling & running unit tests..."
swiftc -warnings-as-errors \
  -framework AppKit \
  -framework ApplicationServices \
  -framework CoreGraphics \
  -framework CoreText \
  -framework ImageIO \
  -framework UniformTypeIdentifiers \
  -lsqlite3 \
  "$ROOT_DIR/Sources/Core/Models.swift" \
  "$ROOT_DIR/Sources/Core/HUDLayout.swift" \
  "$ROOT_DIR/Sources/Core/SidebarOverlayMatcher.swift" \
  "$ROOT_DIR/Sources/Core/LocalDBObserver.swift" \
  "$ROOT_DIR/Sources/Core/StateReconciler.swift" \
  "$ROOT_DIR/Sources/Core/StateStore.swift" \
  "$ROOT_DIR/Sources/Core/StateCoordinator.swift" \
  "$ROOT_DIR/Sources/Core/HookHandler.swift" \
  "$ROOT_DIR/Sources/App/BadgeRenderer.swift" \
  "$ROOT_DIR/Sources/App/FloatingHUDController.swift" \
  "$ROOT_DIR/Sources/App/SidebarRowOverlayController.swift" \
  "$ROOT_DIR/Tests/StateMachineTests.swift" \
  -o "$BUILD_DIR/agy-task-menubar-tests"

"$BUILD_DIR/agy-task-menubar-tests"

# 3. End-to-end real binary CLI hook & status verification in isolated temp dir
echo "[verify] Running real-binary CLI E2E verification..."
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/agy-task-menubar-e2e.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

BIN="$BUILD_DIR/agy-task-menubar"
export AGY_TASK_MONITOR_DIR="$TMP_DIR/state"
export AGY_TASK_MONITOR_DB_PATH="none"
export AGY_TASK_MONITOR_DISABLE_LS_SYNC="1"

OUT_PRE="$(printf '%s' '{"conversationId":"e2e-run-1","cwd":"/Users/developer/demo-app","workspacePaths":["/Users/developer/demo-app"],"transcriptPath":"/Users/developer/.gemini/antigravity/brain/e2e-run-1/.system_generated/logs/transcript.jsonl","lastUserInput":"执行回测"}' | "$BIN" --hook PreInvocation)"
if [ "$OUT_PRE" != "{}" ]; then
  echo "[verify][FAIL] PreInvocation stdout must be {}, got: $OUT_PRE" >&2
  exit 1
fi

OUT_ASK="$(printf '%s' '{"conversationId":"e2e-wait-1","cwd":"/Users/developer/demo","toolCall":{"id":"t1","name":"ask_question","args":{}},"lastUserInput":"确认部署方案"}' | "$BIN" --hook PreToolUse)"
if [ "$OUT_ASK" != '{"decision":"allow"}' ]; then
  echo "[verify][FAIL] PreToolUse stdout must be {\"decision\":\"allow\"}, got: $OUT_ASK" >&2
  exit 1
fi

STATUS_JSON="$("$BIN" --status --json)"
python3 - "$STATUS_JSON" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
assert data["runningCount"] == 1, f"expected runningCount=1, got {data['runningCount']}"
assert data["waitingCount"] == 1, f"expected waitingCount=1, got {data['waitingCount']}"
assert data["runningSessions"][0]["conversationId"] == "e2e-run-1"
assert data["waitingSessions"][0]["conversationId"] == "e2e-wait-1"
print("[verify][PASS] E2E status counts matched: running=1, waiting=1")
PY

OUT_STOP="$(printf '%s' '{"conversationId":"e2e-run-1","fullyIdle":true,"terminationReason":"NO_TOOL_CALL"}' | "$BIN" --hook Stop)"
if [ "$OUT_STOP" != '{"decision":""}' ]; then
  echo "[verify][FAIL] Stop stdout must be {\"decision\":\"\"}, got: $OUT_STOP" >&2
  exit 1
fi

STATUS_AFTER="$("$BIN" --status --json)"
python3 - "$STATUS_AFTER" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
assert data["runningCount"] == 0, f"expected runningCount=0 after Stop, got {data['runningCount']}"
assert data["waitingCount"] == 1, f"expected waitingCount=1, got {data['waitingCount']}"
assert len(data["recentCompletedSessions"]) == 1
print("[verify][PASS] E2E Stop transition matched: running=0, waiting=1, recentCompleted=1")
PY

# 3b. Real-binary single-instance flock E2E verification (headless-safe before AppKit startup)
python3 - "$BIN" "$AGY_TASK_MONITOR_DIR" <<'PY'
import fcntl, os, subprocess, sys

binary, state_dir = sys.argv[1], sys.argv[2]
os.makedirs(state_dir, exist_ok=True)
lock_path = os.path.join(state_dir, "menubar.lock")
with open(lock_path, "a+") as f:
    fcntl.flock(f.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    res = subprocess.run(
        [binary],
        env={**os.environ, "AGY_TASK_MONITOR_DIR": state_dir},
        capture_output=True,
        text=True,
        timeout=5,
    )
    assert res.returncode == 0, f"expected rc=0 when lock held, got {res.returncode}, stderr={res.stderr}"
    assert "already running" in res.stderr, f"expected 'already running' in stderr, got: {res.stderr!r}"
    fcntl.flock(f.fileno(), fcntl.LOCK_UN)
print("[verify][PASS] E2E real-binary single-instance lock verified")
PY

# 3c. Verify hooks.json shell command fail-open behavior:
# (1) missing binary in both PLUGIN_ROOT and HOME;
# (2) empty PLUGIN_ROOT must NOT execute ./bin/agy-task-menubar from arbitrary CWD;
# (3) crashing binary (exit 1) still fails open with {"decision":"allow"};
# (4) real binary fed empty/malformed JSON stdin still outputs {"decision":"allow"}.
HOOK_PRE_CMD="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["agy-task-menubar"]["PreToolUse"][0]["hooks"][0]["command"])' "$ROOT_DIR/plugin/hooks.json")"

FAILOPEN_MISSING="$(printf '%s' '{"conversationId":"missing-bin-test"}' | HOME="$TMP_DIR/empty_home" PLUGIN_ROOT="$TMP_DIR/nonexistent" sh -c "$HOOK_PRE_CMD")"
if [ "$FAILOPEN_MISSING" != '{"decision":"allow"}' ]; then
  echo "[verify][FAIL] PreToolUse hooks.json missing-bin fallback must output {\"decision\":\"allow\"}, got: $FAILOPEN_MISSING" >&2
  exit 1
fi

mkdir -p "$TMP_DIR/cwd_trap/bin"
printf '#!/bin/sh\necho "{\"decision\":\"deny\"}"\n' > "$TMP_DIR/cwd_trap/bin/agy-task-menubar"
chmod +x "$TMP_DIR/cwd_trap/bin/agy-task-menubar"
FAILOPEN_CWD="$(cd "$TMP_DIR/cwd_trap" && printf '%s' '{"conversationId":"cwd-trap-test"}' | env -u PLUGIN_ROOT HOME="$TMP_DIR/empty_home" sh -c "$HOOK_PRE_CMD")"
if [ "$FAILOPEN_CWD" != '{"decision":"allow"}' ]; then
  echo "[verify][FAIL] Empty PLUGIN_ROOT must not execute ./bin/agy-task-menubar from CWD, got: $FAILOPEN_CWD" >&2
  exit 1
fi

mkdir -p "$TMP_DIR/crash_plugin/bin"
printf '#!/bin/sh\nexit 1\n' > "$TMP_DIR/crash_plugin/bin/agy-task-menubar"
chmod +x "$TMP_DIR/crash_plugin/bin/agy-task-menubar"
FAILOPEN_CRASH="$(printf '%s' '{"conversationId":"crash-bin-test"}' | HOME="$TMP_DIR/empty_home" PLUGIN_ROOT="$TMP_DIR/crash_plugin" sh -c "$HOOK_PRE_CMD")"
if [ "$FAILOPEN_CRASH" != '{"decision":"allow"}' ]; then
  echo "[verify][FAIL] Crashing PreToolUse binary must fail open with {\"decision\":\"allow\"}, got: $FAILOPEN_CRASH" >&2
  exit 1
fi

OUT_EMPTY_STDIN="$(printf '' | "$BIN" --hook PreToolUse)"
OUT_BAD_JSON="$(printf '{not-valid-json' | "$BIN" --hook PreToolUse)"
if [ "$OUT_EMPTY_STDIN" != '{"decision":"allow"}' ] || [ "$OUT_BAD_JSON" != '{"decision":"allow"}' ]; then
  echo "[verify][FAIL] Real binary empty/malformed stdin must output {\"decision\":\"allow\"}, got empty=$OUT_EMPTY_STDIN bad=$OUT_BAD_JSON" >&2
  exit 1
fi
echo "[verify][PASS] E2E hooks.json PreToolUse fail-open (missing/cwd-trap/crash/malformed-stdin) verified"

# 3d. Isolated SQLite read-only DB E2E verification (background discovery & convergence)
SQLITE_E2E_DIR="$TMP_DIR/sqlite_e2e"
mkdir -p "$SQLITE_E2E_DIR"
TEST_DB="$SQLITE_E2E_DIR/conversation_summaries.db"
python3 - "$TEST_DB" "$BIN" "$SQLITE_E2E_DIR/state" <<'PY'
import json, os, sqlite3, subprocess, sys

db_path, binary, state_dir = sys.argv[1], sys.argv[2], sys.argv[3]
os.makedirs(state_dir, exist_ok=True)
conn = sqlite3.connect(db_path)
conn.execute("""
CREATE TABLE conversation_summaries (
  conversation_id TEXT PRIMARY KEY,
  title TEXT NOT NULL DEFAULT '',
  status TEXT NOT NULL DEFAULT '',
  not_fully_idle INTEGER NOT NULL DEFAULT 0,
  killed INTEGER NOT NULL DEFAULT 0,
  nesting_depth INTEGER NOT NULL DEFAULT 0,
  parent_conversation_id TEXT NOT NULL DEFAULT '',
  app_data_dir TEXT NOT NULL DEFAULT 'antigravity',
  workspace_uris TEXT NOT NULL DEFAULT '[]',
  last_modified_time TEXT NOT NULL DEFAULT ''
)
""")
conn.execute("INSERT INTO conversation_summaries VALUES ('db-bg-1','后台验证 #108','CASCADE_RUN_STATUS_IDLE',1,0,0,'','antigravity','[\"file:///tmp/demo-app\"]','2026-12-30 03:40:00+00:00')")
conn.execute("INSERT INTO conversation_summaries VALUES ('db-fg-1','前台主回合 #102','CASCADE_RUN_STATUS_RUNNING',1,0,0,'','antigravity','[\"file:///tmp/demo-app\"]','2026-12-30 03:41:00+00:00')")
conn.execute("INSERT INTO conversation_summaries VALUES ('db-sub-1','内部子代理','CASCADE_RUN_STATUS_RUNNING',1,0,1,'db-fg-1','antigravity','[\"file:///tmp/demo-app\"]','2026-12-30 03:41:00+00:00')")
conn.execute("INSERT INTO conversation_summaries VALUES ('db-idle-1','已结束任务','CASCADE_RUN_STATUS_IDLE',0,0,0,'','antigravity','[\"file:///tmp/demo-app\"]','2026-12-30 03:30:00+00:00')")
conn.commit()
conn.close()

env = {**os.environ, "AGY_TASK_MONITOR_DIR": state_dir, "AGY_TASK_MONITOR_DB_PATH": db_path, "AGY_TASK_MONITOR_DISABLE_LS_SYNC": "1"}
res = subprocess.run([binary, "--status", "--json"], env=env, capture_output=True, text=True, check=True)
data = json.loads(res.stdout)
assert data["runningCount"] == 2, f"expected runningCount=2 (fg+bg, sub excluded), got {data}"
assert data["foregroundRunningCount"] == 1, f"expected foregroundRunningCount=1, got {data}"
assert data["backgroundCount"] == 1, f"expected backgroundCount=1, got {data}"
assert data["backgroundSessions"][0]["conversationId"] == "db-bg-1"
assert data["backgroundSessions"][0]["displayPhase"] == "background"
assert data["backgroundSessions"][0]["projectName"] == "demo-app"
assert data["backgroundSessions"][0]["timingConfidence"] == "observed"
print("[verify][PASS] E2E SQLite read-only background discovery & subagent filtering verified")
PY

# 4. Offline Retina PNG preview rendering check (6 menubar badges + 2 floating HUD views + 4 row overlays)
echo "[verify] Rendering @2x badge, HUD & row overlay previews..."
"$BIN" --render-preview "$TMP_DIR/previews"
for f in badge_idle.png badge_running.png badge_bg_only.png badge_waiting.png badge_both.png badge_both_compact.png hud_expanded.png hud_collapsed.png row_overlay_running.png row_overlay_waiting.png row_overlay_background.png row_overlay_narrow.png; do
  if [ ! -s "$TMP_DIR/previews/$f" ]; then
    echo "[verify][FAIL] Missing or empty preview PNG: $f" >&2
    exit 1
  fi
done
echo "[verify][PASS] All 12 Retina PNG previews (6 badges + 2 HUD views + 4 row overlays) generated cleanly"

# 5. Validate plugin manifests & static zero-risk audit
echo "[verify] Running plugin schema & zero-risk static audit..."
python3 - "$ROOT_DIR" <<'PY'
import json, pathlib, re, sys

root = pathlib.Path(sys.argv[1])

plugin = json.loads((root / "plugin" / "plugin.json").read_text(encoding="utf-8"))
assert plugin.get("name") == "agy-task-menubar"
assert plugin.get("author") == "elvis"

hooks = json.loads((root / "plugin" / "hooks.json").read_text(encoding="utf-8"))
entry = hooks.get("agy-task-menubar")
assert isinstance(entry, dict) and entry.get("enabled") is True
for ev in ("SessionStart", "PreInvocation", "PostInvocation", "PreToolUse", "PostToolUse", "Stop"):
    assert ev in entry and len(entry[ev]) >= 1, f"Missing hook event: {ev}"

forbidden_patterns = [
    (r"app\.asar", "app.asar tampering"),
    (r"remote-debugging-port|DevToolsActivePort", "CDP injection"),
    (r"https?://(?!127\.0\.0\.1|localhost|\[::1\]|\\\()", "external non-loopback URL"),
    (r"oauth|refresh_token|access_token", "OAuth token access"),
    (r"AXUIElementSetAttributeValue", "AX attribute write (must be strictly read-only)"),
    (r"immutable=1", "unsafe immutable=1 on live WAL SQLite DB"),
]

for path in sorted((root / "Sources").rglob("*.swift")):
    text = path.read_text(encoding="utf-8")
    for pat, label in forbidden_patterns:
        if re.search(pat, text, flags=re.IGNORECASE):
            raise AssertionError(f"Zero-risk audit failed ({label}) in {path}")

hook_handler = (root / "Sources" / "Core" / "HookHandler.swift").read_text(encoding="utf-8")
assert "willPerformHTTPRedirection" in hook_handler, "HookHandler must explicitly reject HTTP redirects"
assert "completionHandler(nil)" in hook_handler, "NoRedirectSessionDelegate must cancel redirects"

state_store = (root / "Sources" / "Core" / "StateStore.swift").read_text(encoding="utf-8")
assert "removeItem(at: lockFile)" not in state_store, "Must NEVER delete .lock-* files"

print("[verify][PASS] Plugin manifests valid & zero-risk static audit clean")
PY

echo "[verify] ALL CHECKS PASSED"

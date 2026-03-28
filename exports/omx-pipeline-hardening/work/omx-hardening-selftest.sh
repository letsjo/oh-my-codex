#!/bin/bash
set -euo pipefail

MODE="${1:-full}"
WORKSPACE_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OBJECTIVE_GUARD="$WORKSPACE_ROOT/work/omx-objective-guard.sh"
SHIP_DECISION_GUARD="$WORKSPACE_ROOT/work/omx-ship-decision-guard.sh"
MONITOR_RUN="$WORKSPACE_ROOT/work/omx-monitor-run.sh"
TERMINAL_REVIEW="$WORKSPACE_ROOT/work/omx-terminal-review.sh"
WATCHDOG_RUN="$WORKSPACE_ROOT/work/omx-monitor-watchdog.sh"
REVIEW_CRON="$WORKSPACE_ROOT/work/omx-review-cron.sh"
WATCHDOG_CRON="$WORKSPACE_ROOT/work/omx-watchdog-cron.sh"
TEAM_WRAPPER="$WORKSPACE_ROOT/work/omx-team-with-monitor.sh"
STATUS_PARSE_PY="$WORKSPACE_ROOT/work/omx-status-parse.py"

PASS_COUNT=0
FAIL_COUNT=0
TMP_DIR=""

usage() {
  cat <<'EOF'
usage: omx-hardening-selftest.sh [dry|live|full]

modes:
  dry   - syntax + dry-run + objective guard checks only
  live  - internal live cron dispatch/install checks only (no external messages)
  full  - dry + live (default)
EOF
}

py_compile_clean() {
  local tmp
  tmp="$(mktemp -d /tmp/omx-pycache.XXXXXX)"
  if PYTHONPYCACHEPREFIX="$tmp" python3 -m py_compile "$@"; then
    rm -rf "$tmp"
    return 0
  fi
  local exit_code=$?
  rm -rf "$tmp"
  return "$exit_code"
}

assert_contains() {
  local haystack="$1"
  local needle="$2"
  local label="$3"
  if grep -Fq -- "$needle" <<<"$haystack"; then
    echo "[PASS] $label"
    PASS_COUNT=$((PASS_COUNT + 1))
  else
    echo "[FAIL] $label -- missing: $needle" >&2
    FAIL_COUNT=$((FAIL_COUNT + 1))
  fi
}

assert_not_contains() {
  local haystack="$1"
  local needle="$2"
  local label="$3"
  if grep -Fq -- "$needle" <<<"$haystack"; then
    echo "[FAIL] $label -- unexpected: $needle" >&2
    FAIL_COUNT=$((FAIL_COUNT + 1))
  else
    echo "[PASS] $label"
    PASS_COUNT=$((PASS_COUNT + 1))
  fi
}

assert_equals() {
  local actual="$1"
  local expected="$2"
  local label="$3"
  if [ "$actual" = "$expected" ]; then
    echo "[PASS] $label"
    PASS_COUNT=$((PASS_COUNT + 1))
  else
    echo "[FAIL] $label -- expected '$expected' got '$actual'" >&2
    FAIL_COUNT=$((FAIL_COUNT + 1))
  fi
}

cleanup() {
  if [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ]; then
    rm -rf "$TMP_DIR"
  fi
}
trap cleanup EXIT

case "$MODE" in
  dry|live|full)
    ;;
  -h|--help|help)
    usage
    exit 0
    ;;
  *)
    echo "unsupported mode: $MODE" >&2
    usage >&2
    exit 1
    ;;
esac

TMP_DIR="$(mktemp -d /tmp/omx-hardening-selftest.XXXXXX)"
mkdir -p "$TMP_DIR/repo/.omx/state/monitor"
cat > "$TMP_DIR/repo/objectives.md" <<'MD'
# Practical OMX pilot

## Objective
1. debounce hover preview safely
2. reduce paged tree repeated work
3. reduce no-query search allocation

## Done when
- unit + smoke pass
MD

OBJECTIVE_JSON="$(bash "$OBJECTIVE_GUARD" extract --file "$TMP_DIR/repo/objectives.md")"
OBJECTIVE_TOTAL="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("total"))' <<<"$OBJECTIVE_JSON")"

cat > "$TMP_DIR/repo/.omx/state/monitor/omx-monitor-sample-team.json" <<JSON
{
  "team": "sample-team",
  "repo": "$TMP_DIR/repo",
  "jobName": "omx-monitor-sample-team",
  "jobId": "job-monitor-selftest",
  "cadence": {"every": "3m", "intervalMs": 180000},
  "attachedAtMs": 1774425343708,
  "attachedAt": "2026-03-25T16:55:43+09:00",
  "nextExpectedRunAtMs": 1774425523708,
  "nextExpectedRunAt": "2026-03-25T16:58:43+09:00",
  "launchBranch": "feature/sample",
  "launchHead": "1234567890abcdef1234567890abcdef12345678",
  "verifyCommandHint": "npm run test:unit && npm run test:e2e:smoke",
  "mainWakeEnabled": true,
  "terminal": true,
  "lastState": "completed-awaiting-review",
  "objectiveSourceFile": "$TMP_DIR/repo/objectives.md",
  "objectiveItems": $(python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin)["items"]))' <<<"$OBJECTIVE_JSON"),
  "objectiveCount": $OBJECTIVE_TOTAL,
  "objectiveReviewFile": "$TMP_DIR/repo/.omx/state/monitor/sample-team-objective-review.json"
}
JSON
cat > "$TMP_DIR/repo/.omx/state/monitor/sample-team-terminal-handoff.json" <<JSON
{
  "team": "sample-team",
  "repo": "$TMP_DIR/repo",
  "terminalState": "completed-awaiting-review",
  "sentAtMs": 1774426284094,
  "stateFile": "$TMP_DIR/repo/.omx/state/monitor/omx-monitor-sample-team.json"
}
JSON
cat > "$TMP_DIR/repo/.omx/state/monitor/sample-team-manual-terminal-handoff.json" <<JSON
{
  "team": "sample-team",
  "repo": "$TMP_DIR/repo",
  "terminalState": "manual-supervisor-review",
  "sentAtMs": 1774426285094,
  "stateFile": "$TMP_DIR/repo/.omx/state/monitor/omx-monitor-sample-team.json"
}
JSON

mkdir -p "$TMP_DIR/bin" "$TMP_DIR/wrapper-repo/.omx/state/monitor"
cat > "$TMP_DIR/bin/omx" <<'SH'
#!/bin/bash
set -euo pipefail
if [ "${1:-}" = "team" ] && [ "${2:-}" = "status" ]; then
  if [ -n "${OMX_SELFTEST_STATUS_JSON:-}" ]; then
    printf '%s\n' "$OMX_SELFTEST_STATUS_JSON"
    exit 0
  fi
  printf '%s\n' '{"status":"completed-awaiting-review","phase":"complete","pending":0,"in_progress":0,"completed":1,"failed":0,"dead":0,"non_reporting":0}'
  exit 0
fi
if [ "${1:-}" = "team" ]; then
  echo "Team started: sample-team-selftest"
  exit 0
fi
echo "unsupported fake omx invocation: $*" >&2
exit 1
SH
cat > "$TMP_DIR/bin/npm" <<'SH'
#!/bin/bash
set -euo pipefail
if [ "${1:-}" = "run" ] && [ "${2:-}" = "test:unit" ]; then
  echo "fake npm: test:unit"
  exit 0
fi
if [ "${1:-}" = "run" ] && [ "${2:-}" = "test:e2e:smoke" ]; then
  echo "fake npm: test:e2e:smoke"
  exit 0
fi
echo "unsupported fake npm invocation: $*" >&2
exit 1
SH
chmod +x "$TMP_DIR/bin/omx"
chmod +x "$TMP_DIR/bin/npm"
export PATH="$TMP_DIR/bin:$PATH"
FAKE_NPM="$TMP_DIR/bin/npm"
REAL_OPENCLAW="$(command -v openclaw)"
cat > "$TMP_DIR/bin/openclaw" <<'SH'
#!/bin/bash
set -euo pipefail

mode="${OMX_SELFTEST_OPENCLAW_MODE:-}"
capture_dir="${OMX_SELFTEST_OPENCLAW_CAPTURE_DIR:-}"

exec "__REAL_OPENCLAW__" "$@"
SH
python3 - <<'PY' "$TMP_DIR/bin/openclaw" "$REAL_OPENCLAW"
from pathlib import Path
import sys
path = Path(sys.argv[1])
path.write_text(path.read_text().replace("__REAL_OPENCLAW__", sys.argv[2]))
PY
chmod +x "$TMP_DIR/bin/openclaw"

cat > "$TMP_DIR/wrapper-repo/objectives.md" <<'MD'
# Wrapper selftest objective

## Goal
- prove launch preflight guards

## Done when
- clean repo launch can pass preflight
MD
(
  cd "$TMP_DIR/wrapper-repo"
  git init -q
  git config user.name "OMX Selftest"
  git config user.email "omx-selftest@example.com"
  git add objectives.md
  git commit -qm "test: init wrapper repo"
)

mkdir -p "$TMP_DIR/review-repo/.omx/state/monitor" "$TMP_DIR/review-repo/src" "$TMP_DIR/review-repo/tests"
cat > "$TMP_DIR/review-repo/objectives.md" <<'MD'
# Review selftest objective

## Goal
- add targeted smoke coverage for widget behavior

## Done when
- npm run test:e2e:smoke passes
- ship recommendation artifact is generated for commit/push
- OMX monitor reaches terminal handoff cleanly
MD
(
  cd "$TMP_DIR/review-repo"
  git init -q
  git config user.name "OMX Selftest"
  git config user.email "omx-selftest@example.com"
  cat > package.json <<'JSON'
{
  "name": "omx-review-selftest",
  "private": true,
  "scripts": {
    "test:unit": "echo selftest-unit-ok",
    "test:e2e:smoke": "echo selftest-e2e-ok"
  }
}
JSON
  cat > src/widget.js <<'SRC'
export function widgetValue() {
  return 1;
}
SRC
  cat > tests/widget.test.js <<'TEST'
import { widgetValue } from '../src/widget.js';

if (widgetValue() !== 1) {
  throw new Error('unexpected value');
}
TEST
  git add package.json src/widget.js tests/widget.test.js objectives.md
  git commit -qm "test: init review repo"
  REVIEW_BASE_HEAD="$(git rev-parse HEAD)"
  cat > src/widget.js <<'SRC'
export function widgetValue() {
  return 2;
}
SRC
  cat > tests/widget.test.js <<'TEST'
import { widgetValue } from '../src/widget.js';

if (widgetValue() !== 2) {
  throw new Error('unexpected value');
}
TEST
  git add src/widget.js tests/widget.test.js
  git commit -qm "test: mixed test-only intent with src drift"
  printf '%s' "$REVIEW_BASE_HEAD" > "$TMP_DIR/review-base-head.txt"
)
REVIEW_BASE_HEAD="$(cat "$TMP_DIR/review-base-head.txt")"
cat > "$TMP_DIR/review-repo/.omx/state/monitor/omx-monitor-review-clean-team.json" <<JSON
{
  "team": "review-clean-team",
  "repo": "$TMP_DIR/review-repo",
  "jobName": "omx-monitor-review-clean-team",
  "jobId": "job-monitor-review-clean",
  "cadence": {"every": "3m", "intervalMs": 180000},
  "attachedAtMs": 1774425343708,
  "attachedAt": "2026-03-25T16:55:43+09:00",
  "launchBranch": "feature/review-selftest",
  "launchHead": "$REVIEW_BASE_HEAD",
  "verifyCommandHint": "$FAKE_NPM run test:unit && $FAKE_NPM run test:e2e:smoke",
  "objectiveSourceFile": "$TMP_DIR/review-repo/objectives.md",
  "objectiveItems": $(python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin)["items"]))' <<<"$(bash "$OBJECTIVE_GUARD" extract --file "$TMP_DIR/review-repo/objectives.md")"),
  "objectiveCount": 4
}
JSON
cat > "$TMP_DIR/review-repo/.omx/state/monitor/review-clean-team-terminal-handoff.json" <<JSON
{
  "team": "review-clean-team",
  "repo": "$TMP_DIR/review-repo",
  "terminalState": "completed-awaiting-review",
  "sentAtMs": 1774426286094,
  "stateFile": "$TMP_DIR/review-repo/.omx/state/monitor/omx-monitor-review-clean-team.json",
  "manualReviewRecommended": false
}
JSON
cat > "$TMP_DIR/review-repo/.omx/state/monitor/omx-monitor-review-manual-team.json" <<JSON
{
  "team": "review-manual-team",
  "repo": "$TMP_DIR/review-repo",
  "jobName": "omx-monitor-review-manual-team",
  "jobId": "job-monitor-review-manual",
  "cadence": {"every": "3m", "intervalMs": 180000},
  "attachedAtMs": 1774425343708,
  "attachedAt": "2026-03-25T16:55:43+09:00",
  "launchBranch": "feature/review-selftest",
  "launchHead": "$REVIEW_BASE_HEAD",
  "verifyCommandHint": "$FAKE_NPM run test:unit && $FAKE_NPM run test:e2e:smoke",
  "objectiveSourceFile": "$TMP_DIR/review-repo/objectives.md",
  "objectiveItems": $(python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin)["items"]))' <<<"$(bash "$OBJECTIVE_GUARD" extract --file "$TMP_DIR/review-repo/objectives.md")"),
  "objectiveCount": 4
}
JSON
cat > "$TMP_DIR/review-repo/.omx/state/monitor/review-manual-team-terminal-handoff.json" <<JSON
{
  "team": "review-manual-team",
  "repo": "$TMP_DIR/review-repo",
  "terminalState": "manual-supervisor-review",
  "sentAtMs": 1774426287094,
  "stateFile": "$TMP_DIR/review-repo/.omx/state/monitor/omx-monitor-review-manual-team.json",
  "manualReviewRecommended": true
}
JSON
cat > "$TMP_DIR/review-repo/.omx/state/monitor/omx-monitor-requester-retry-team.json" <<JSON
{
  "team": "requester-retry-team",
  "repo": "$TMP_DIR/review-repo",
  "jobName": "omx-monitor-requester-retry-team",
  "jobId": "job-monitor-requester-retry",
  "cadence": {"every": "3m", "intervalMs": 180000},
  "attachedAtMs": 1774425343708,
  "attachedAt": "2026-03-25T16:55:43+09:00",
  "launchBranch": "feature/review-selftest",
  "launchHead": "$REVIEW_BASE_HEAD",
  "verifyCommandHint": "$FAKE_NPM run test:unit && $FAKE_NPM run test:e2e:smoke",
  "lastState": "completed-awaiting-review",
  "request": {
    "chatId": "-1000000000000",
    "topicId": "10"
  },
  "lastCounts": {"completed": 1, "failed": 0},
  "objectiveSourceFile": "$TMP_DIR/review-repo/objectives.md",
  "objectiveItems": $(python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin)["items"]))' <<<"$(bash "$OBJECTIVE_GUARD" extract --file "$TMP_DIR/review-repo/objectives.md")"),
  "objectiveCount": 4
}
JSON
cat > "$TMP_DIR/review-repo/.omx/state/monitor/requester-retry-team-terminal-handoff.json" <<JSON
{
  "team": "requester-retry-team",
  "repo": "$TMP_DIR/review-repo",
  "terminalState": "completed-awaiting-review",
  "sentAtMs": 1774426288094,
  "stateFile": "$TMP_DIR/review-repo/.omx/state/monitor/omx-monitor-requester-retry-team.json",
  "manualReviewRecommended": false
}
JSON

if [ "$MODE" = "dry" ] || [ "$MODE" = "full" ]; then
  echo "== dry checks =="
  bash -n "$OBJECTIVE_GUARD"
  bash -n "$SHIP_DECISION_GUARD"
  bash -n "$MONITOR_RUN"
  bash -n "$TERMINAL_REVIEW"
  bash -n "$WATCHDOG_RUN"
  bash -n "$REVIEW_CRON"
  bash -n "$WATCHDOG_CRON"
  bash -n "$TEAM_WRAPPER"
  py_compile_clean "$STATUS_PARSE_PY"
  echo "[PASS] syntax checks"
  PASS_COUNT=$((PASS_COUNT + 1))

  assert_contains "$(cat "$MONITOR_RUN")" "omx-status-parse.py" "monitor uses shared parser helper"
  assert_contains "$(cat "$WATCHDOG_RUN")" "omx-status-parse.py" "watchdog uses shared parser helper"

  assert_equals "$OBJECTIVE_TOTAL" "4" "objective extract total includes objective + done when bullets"

  INIT_JSON="$(bash "$OBJECTIVE_GUARD" init --review-file "$TMP_DIR/repo/.omx/state/monitor/sample-team-objective-review.json" --state-file "$TMP_DIR/repo/.omx/state/monitor/omx-monitor-sample-team.json")"
  INIT_FINAL_READY="$(python3 -c 'import json,sys; print("true" if json.load(sys.stdin).get("finalReady") else "false")' <<<"$INIT_JSON")"
  assert_equals "$INIT_FINAL_READY" "false" "objective init starts as not final ready"

  MARK1_JSON="$(bash "$OBJECTIVE_GUARD" mark --review-file "$TMP_DIR/repo/.omx/state/monitor/sample-team-objective-review.json" --id obj-1 --status done --evidence 'covered in diff')"
  MARK2_JSON="$(bash "$OBJECTIVE_GUARD" mark --review-file "$TMP_DIR/repo/.omx/state/monitor/sample-team-objective-review.json" --id obj-2 --status done --evidence 'covered in diff')"
  SUMMARY_JSON="$(bash "$OBJECTIVE_GUARD" summary --review-file "$TMP_DIR/repo/.omx/state/monitor/sample-team-objective-review.json")"
  MID_FINAL_READY="$(python3 -c 'import json,sys; print("true" if json.load(sys.stdin).get("finalReady") else "false")' <<<"$SUMMARY_JSON")"
  assert_equals "$MID_FINAL_READY" "false" "objective guard stays pending until all items done"
  bash "$OBJECTIVE_GUARD" mark --review-file "$TMP_DIR/repo/.omx/state/monitor/sample-team-objective-review.json" --id obj-3 --status done --evidence 'covered in diff' >/dev/null
  bash "$OBJECTIVE_GUARD" mark --review-file "$TMP_DIR/repo/.omx/state/monitor/sample-team-objective-review.json" --id obj-4 --status done --evidence 'verification command set' >/dev/null
  FINAL_SUMMARY_JSON="$(bash "$OBJECTIVE_GUARD" summary --review-file "$TMP_DIR/repo/.omx/state/monitor/sample-team-objective-review.json")"
  FINAL_READY="$(python3 -c 'import json,sys; print("true" if json.load(sys.stdin).get("finalReady") else "false")' <<<"$FINAL_SUMMARY_JSON")"
  assert_equals "$FINAL_READY" "true" "objective guard clears when all items done"

  cat > "$TMP_DIR/repo/objective-alternatives.md" <<'MD'
# Alternative outcome objective

## Goal
- decide whether to adopt a bounded optimization

## Done when
- Final review records one of:
  - adopted path is justified and explained
  - declined path is justified and explained
MD
  ALT_INIT_JSON="$(bash "$OBJECTIVE_GUARD" init --review-file "$TMP_DIR/repo/.omx/state/monitor/alt-team-objective-review.json" --file "$TMP_DIR/repo/objective-alternatives.md")"
  ALT_GROUP_COUNT="$(python3 -c 'import json,sys; print(len(json.load(sys.stdin).get("alternativeGroups") or []))' <<<"$ALT_INIT_JSON")"
  assert_equals "$ALT_GROUP_COUNT" "1" "objective guard detects one-of alternative group"
  cat > "$TMP_DIR/repo/.omx/state/monitor/alt-team-review-run.json" <<'JSON'
{
  "team": "alt-team",
  "repo": "REPO_PLACEHOLDER",
  "status": "running",
  "shipDecisionReady": true,
  "shipDecisionGuard": {"ready": true}
}
JSON
  python3 - <<'PY' "$TMP_DIR/repo/.omx/state/monitor/alt-team-review-run.json" "$TMP_DIR/repo"
import pathlib
import sys
path = pathlib.Path(sys.argv[1])
repo = sys.argv[2]
path.write_text(path.read_text().replace('REPO_PLACEHOLDER', repo))
PY
  bash "$OBJECTIVE_GUARD" mark --review-file "$TMP_DIR/repo/.omx/state/monitor/alt-team-objective-review.json" --id obj-1 --status done --evidence 'review completed' >/dev/null
  bash "$OBJECTIVE_GUARD" mark --review-file "$TMP_DIR/repo/.omx/state/monitor/alt-team-objective-review.json" --id obj-2 --status done --evidence 'one alternative selected' >/dev/null
  bash "$OBJECTIVE_GUARD" mark --review-file "$TMP_DIR/repo/.omx/state/monitor/alt-team-objective-review.json" --id obj-3 --status done --evidence 'adopted path chosen' >/dev/null
  ALT_SUMMARY_JSON="$(bash "$OBJECTIVE_GUARD" summary --review-file "$TMP_DIR/repo/.omx/state/monitor/alt-team-objective-review.json")"
  ALT_FINAL_READY="$(python3 -c 'import json,sys; print("true" if json.load(sys.stdin).get("finalReady") else "false")' <<<"$ALT_SUMMARY_JSON")"
  assert_equals "$ALT_FINAL_READY" "true" "objective guard clears when one alternative in a one-of group is done"
  ALT_REVIEW_FINAL_READY="$(python3 -c 'import json,sys; print("true" if json.load(open(sys.argv[1])).get("finalReady") else "false")' "$TMP_DIR/repo/.omx/state/monitor/alt-team-review-run.json")"
  assert_equals "$ALT_REVIEW_FINAL_READY" "true" "objective guard syncs review-run finalReady when ship decision is already ready"

  SHIP_INIT_JSON="$(bash "$SHIP_DECISION_GUARD" init --review-file "$TMP_DIR/repo/.omx/state/monitor/sample-team-ship-decision.json")"
  SHIP_READY_INIT="$(python3 -c 'import json,sys; print("true" if json.load(sys.stdin).get("ready") else "false")' <<<"$SHIP_INIT_JSON")"
  assert_equals "$SHIP_READY_INIT" "false" "ship decision guard starts pending"
  bash "$SHIP_DECISION_GUARD" recommend --review-file "$TMP_DIR/repo/.omx/state/monitor/sample-team-ship-decision.json" --kind commit --decision accepted --evidence 'review passed on feature branch' --source 'selftest' >/dev/null
  SHIP_RECOMMEND_JSON="$(bash "$SHIP_DECISION_GUARD" summary --review-file "$TMP_DIR/repo/.omx/state/monitor/sample-team-ship-decision.json")"
  SHIP_RECOMMEND_DECISION="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("commitRecommendation",{}).get("decision","pending"))' <<<"$SHIP_RECOMMEND_JSON")"
  SHIP_RECOMMEND_STATUS="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("commitDecision",{}).get("status","pending"))' <<<"$SHIP_RECOMMEND_JSON")"
  assert_equals "$SHIP_RECOMMEND_DECISION" "accepted" "ship decision guard stores commit recommendation"
  assert_equals "$SHIP_RECOMMEND_STATUS" "pending" "ship recommendation does not flip explicit commit decision"
  bash "$SHIP_DECISION_GUARD" mark --review-file "$TMP_DIR/repo/.omx/state/monitor/sample-team-ship-decision.json" --kind commit --decision accepted --evidence 'commit locally' >/dev/null
  SHIP_MID_JSON="$(bash "$SHIP_DECISION_GUARD" summary --review-file "$TMP_DIR/repo/.omx/state/monitor/sample-team-ship-decision.json")"
  SHIP_READY_MID="$(python3 -c 'import json,sys; print("true" if json.load(sys.stdin).get("ready") else "false")' <<<"$SHIP_MID_JSON")"
  assert_equals "$SHIP_READY_MID" "false" "ship decision guard stays pending until push is decided"
  bash "$SHIP_DECISION_GUARD" mark --review-file "$TMP_DIR/repo/.omx/state/monitor/sample-team-ship-decision.json" --kind push --decision rejected --evidence 'no push in selftest' >/dev/null
  SHIP_FINAL_JSON="$(bash "$SHIP_DECISION_GUARD" summary --review-file "$TMP_DIR/repo/.omx/state/monitor/sample-team-ship-decision.json")"
  SHIP_READY_FINAL="$(python3 -c 'import json,sys; print("true" if json.load(sys.stdin).get("ready") else "false")' <<<"$SHIP_FINAL_JSON")"
  assert_equals "$SHIP_READY_FINAL" "true" "ship decision guard clears when commit and push are both decided"
  rm -f "$TMP_DIR/repo/.omx/state/monitor/sample-team-ship-decision.json"

  MONITOR_DRY="$(bash "$MONITOR_RUN" --team sample-team --repo "$TMP_DIR/repo" --job-name omx-monitor-sample-team --dry-run)"
  assert_contains "$MONITOR_DRY" "review_dispatch=" "monitor dry-run shows dedicated review dispatch"
  assert_contains "$MONITOR_DRY" "main_wake_text=" "monitor dry-run shows main wake text"

  DEFERRED_LOG="$TMP_DIR/repo/.omx/logs/tmux-hook-$(date +%F).jsonl"
  mkdir -p "$(dirname "$DEFERRED_LOG")"
  python3 - "$DEFERRED_LOG" <<'PY'
import datetime
import json
import pathlib
import sys
path = pathlib.Path(sys.argv[1])
now = datetime.datetime.now(datetime.timezone.utc).astimezone()
events = []
for minutes_ago in (9, 6, 3):
    ts = (now - datetime.timedelta(minutes=minutes_ago)).isoformat(timespec='seconds')
    events.append({
        "timestamp": ts,
        "type": "leader_notification_deferred",
        "team": "deferred-team",
        "source_type": "leader_nudge",
        "reason": "leader_pane_shell_no_injection",
        "injection_skip_reason": "pane_running_shell_no_injection",
        "pane_current_command": "python3",
    })
path.write_text("\n".join(json.dumps(item, ensure_ascii=False) for item in events) + "\n")
PY
  NOW_MS="$(python3 - <<'PY'
import time
print(int(time.time() * 1000))
PY
)"
  ATTACHED_MS="$((NOW_MS - 15 * 60 * 1000))"
  ATTACHED_ISO="$(python3 - "$ATTACHED_MS" <<'PY'
import datetime
import sys
ms = int(sys.argv[1])
print(datetime.datetime.fromtimestamp(ms / 1000, tz=datetime.timezone.utc).astimezone().isoformat(timespec='seconds'))
PY
)"
  cat > "$TMP_DIR/repo/.omx/state/monitor/omx-monitor-deferred-team.json" <<JSON
{
  "team": "deferred-team",
  "repo": "$TMP_DIR/repo",
  "jobName": "omx-monitor-deferred-team",
  "jobId": "job-monitor-deferred",
  "cadence": {"every": "3m", "intervalMs": 180000},
  "attachedAtMs": $ATTACHED_MS,
  "attachedAt": "$ATTACHED_ISO",
  "nextExpectedRunAtMs": $((NOW_MS + 180000)),
  "nextExpectedRunAt": "$ATTACHED_ISO",
  "launchBranch": "feature/sample",
  "launchHead": "abcdef0123456789abcdef0123456789abcdef01",
  "verifyCommandHint": "npm run test:unit && npm run test:e2e:smoke"
}
JSON
  DEFERRED_MONITOR_DRY="$(OMX_SELFTEST_STATUS_JSON='{"status":"running","phase":"executing","pending":2,"in_progress":0,"completed":1,"failed":0,"dead":0,"non_reporting":0}' bash "$MONITOR_RUN" --team deferred-team --repo "$TMP_DIR/repo" --job-name omx-monitor-deferred-team --dry-run)"
  assert_contains "$DEFERRED_MONITOR_DRY" "terminal=true" "repeated deferred leader nudge escalates to terminal review"
  assert_contains "$DEFERRED_MONITOR_DRY" "terminal_review_state=manual-supervisor-review" "deferred leader nudge sets manual supervisor review state"

  cat > "$TMP_DIR/repo/.omx/state/monitor/omx-monitor-missing-leader-team.json" <<JSON
{
  "team": "missing-leader-team",
  "repo": "$TMP_DIR/repo",
  "jobName": "omx-monitor-missing-leader-team",
  "jobId": "job-monitor-missing-leader",
  "cadence": {"every": "3m", "intervalMs": 180000},
  "attachedAtMs": $ATTACHED_MS,
  "attachedAt": "$ATTACHED_ISO",
  "nextExpectedRunAtMs": $((NOW_MS + 180000)),
  "nextExpectedRunAt": "$ATTACHED_ISO",
  "launchBranch": "feature/sample",
  "launchHead": "fedcba9876543210fedcba9876543210fedcba98",
  "verifyCommandHint": "npm run test:unit && npm run test:e2e:smoke"
}
JSON
  MISSING_LEADER_MONITOR_DRY="$(OMX_SELFTEST_STATUS_JSON='{"status":"running","phase":"team-exec","pending":2,"in_progress":0,"completed":1,"failed":0,"dead":0,"non_reporting":0,"panes":{"leader_pane_id":"%999999"}}' bash "$MONITOR_RUN" --team missing-leader-team --repo "$TMP_DIR/repo" --job-name omx-monitor-missing-leader-team --dry-run)"
  assert_contains "$MISSING_LEADER_MONITOR_DRY" "terminal=true" "missing leader pane escalates to terminal review"
  assert_contains "$MISSING_LEADER_MONITOR_DRY" "terminal_review_state=manual-supervisor-review" "missing leader pane sets manual supervisor review state"
  assert_contains "$MISSING_LEADER_MONITOR_DRY" "leader pane" "missing leader pane detail is surfaced"

  # Regression: leader pane missing + in_progress > 0 (the 2026-03-26 incident scenario)
  cat > "$TMP_DIR/repo/.omx/state/monitor/omx-monitor-missing-leader-inprog-team.json" <<JSON
{
  "team": "missing-leader-inprog-team",
  "repo": "$TMP_DIR/repo",
  "jobName": "omx-monitor-missing-leader-inprog-team",
  "jobId": "job-monitor-missing-leader-inprog",
  "cadence": {"every": "3m", "intervalMs": 180000},
  "attachedAtMs": $ATTACHED_MS,
  "attachedAt": "$ATTACHED_ISO",
  "nextExpectedRunAtMs": $((NOW_MS + 180000)),
  "nextExpectedRunAt": "$ATTACHED_ISO",
  "launchBranch": "feature/sample",
  "launchHead": "fedcba9876543210fedcba9876543210fedcba98",
  "verifyCommandHint": "npm run test:unit && npm run test:e2e:smoke"
}
JSON
  MISSING_LEADER_INPROG_DRY="$(OMX_SELFTEST_STATUS_JSON='{"status":"running","phase":"team-exec","pending":3,"in_progress":2,"completed":12,"failed":0,"dead":0,"non_reporting":0,"panes":{"leader_pane_id":"%999999"}}' bash "$MONITOR_RUN" --team missing-leader-inprog-team --repo "$TMP_DIR/repo" --job-name omx-monitor-missing-leader-inprog-team --dry-run)"
  assert_contains "$MISSING_LEADER_INPROG_DRY" "terminal=true" "missing leader pane + in_progress>0 escalates to terminal (2026-03-26 regression)"
  assert_contains "$MISSING_LEADER_INPROG_DRY" "terminal_review_state=manual-supervisor-review" "missing leader pane + in_progress>0 sets manual supervisor review"

  cat > "$TMP_DIR/repo/.omx/state/monitor/omx-monitor-unresolved-leader-team.json" <<JSON
{
  "team": "unresolved-leader-team",
  "repo": "$TMP_DIR/repo",
  "jobName": "omx-monitor-unresolved-leader-team",
  "jobId": "job-monitor-unresolved-leader",
  "cadence": {"every": "3m", "intervalMs": 180000},
  "attachedAtMs": $ATTACHED_MS,
  "attachedAt": "$ATTACHED_ISO",
  "nextExpectedRunAtMs": $((NOW_MS + 180000)),
  "nextExpectedRunAt": "$ATTACHED_ISO",
  "launchBranch": "feature/sample",
  "launchHead": "1234567890abcdef1234567890abcdef12345678"
}
JSON
  python3 - "$DEFERRED_LOG" <<'PY'
import datetime
import json
import pathlib
import sys
path = pathlib.Path(sys.argv[1])
now = datetime.datetime.now(datetime.timezone.utc).astimezone()
entry = {
    "type": "leader_notification_deferred",
    "team": "unresolved-leader-team",
    "source_type": "leader_nudge",
    "reason": "leader_pane_missing_no_injection",
    "timestamp": now.isoformat().replace('+00:00', 'Z'),
}
with path.open('a', encoding='utf-8') as fh:
    fh.write(json.dumps(entry, ensure_ascii=False) + "\n")
PY
  UNRESOLVED_LEADER_DRY="$(OMX_SELFTEST_STATUS_JSON='{"status":"running","phase":"team-exec","pending":2,"in_progress":0,"completed":3,"failed":0,"dead":0,"non_reporting":0,"panes":{"leader_pane_id":null}}' bash "$MONITOR_RUN" --team unresolved-leader-team --repo "$TMP_DIR/repo" --job-name omx-monitor-unresolved-leader-team --dry-run)"
  assert_contains "$UNRESOLVED_LEADER_DRY" "terminal=true" "unresolved leader pane + missing deferred nudge escalates to terminal review"
  assert_contains "$UNRESOLVED_LEADER_DRY" "terminal_review_state=manual-supervisor-review" "unresolved leader pane sets manual supervisor review"
  assert_contains "$UNRESOLVED_LEADER_DRY" "leader pane 미확정 상태 지속" "unresolved leader pane headline is surfaced"

  cat > "$TMP_DIR/repo/.omx/state/monitor/omx-monitor-dead-worker-team.json" <<JSON
{
  "team": "dead-worker-team",
  "repo": "$TMP_DIR/repo",
  "jobName": "omx-monitor-dead-worker-team",
  "jobId": "job-monitor-dead-worker",
  "cadence": {"every": "3m", "intervalMs": 180000},
  "attachedAtMs": $ATTACHED_MS,
  "attachedAt": "$ATTACHED_ISO",
  "nextExpectedRunAtMs": $((NOW_MS + 180000)),
  "nextExpectedRunAt": "$ATTACHED_ISO",
  "launchBranch": "feature/sample",
  "launchHead": "2234567890abcdef1234567890abcdef12345678"
}
JSON
  DEAD_WORKER_DRY="$(OMX_SELFTEST_STATUS_JSON='{"status":"running","phase":"team-exec","pending":2,"in_progress":1,"completed":4,"failed":0,"dead":1,"non_reporting":0,"panes":{"leader_pane_id":"%1"}}' bash "$MONITOR_RUN" --team dead-worker-team --repo "$TMP_DIR/repo" --job-name omx-monitor-dead-worker-team --dry-run)"
  assert_contains "$DEAD_WORKER_DRY" "terminal=true" "dead worker with remaining work escalates to terminal review"
  assert_contains "$DEAD_WORKER_DRY" "terminal_review_state=manual-supervisor-review" "dead worker sets manual supervisor review"
  assert_contains "$DEAD_WORKER_DRY" "worker 사망 감지" "dead worker headline is surfaced"

  # Watchdog recovery: leaderPaneMissing=true but monitor stuck non-terminal
  cat > "$TMP_DIR/repo/.omx/state/monitor/omx-monitor-watchdog-recovery-team.json" <<JSON
{
  "team": "watchdog-recovery-team",
  "repo": "$TMP_DIR/repo",
  "jobName": "omx-monitor-watchdog-recovery-team",
  "jobId": "job-monitor-watchdog-recovery",
  "cadence": {"every": "3m", "intervalMs": 180000},
  "nextExpectedRunAtMs": $((NOW_MS + 180000)),
  "terminal": false,
  "lastState": "progressing",
  "leaderPaneMissing": true
}
JSON
  WATCHDOG_LEADER_RECOVERY_DRY="$(bash "$WATCHDOG_RUN" --team watchdog-recovery-team --repo "$TMP_DIR/repo" --monitor-job-name omx-monitor-watchdog-recovery-team --dry-run)"
  assert_contains "$WATCHDOG_LEADER_RECOVERY_DRY" "watchdog_leader_recovery=true" "watchdog independently recovers leader-pane-missing stuck non-terminal"

  SHELL_IDLE_SESSION="omx-selftest-shell-idle-$$"
  SHELL_IDLE_PANE="$(tmux new-session -d -P -F '#{pane_id}' -s "$SHELL_IDLE_SESSION" "bash")"
  SHELL_IDLE_MONITOR_DRY="$(OMX_SELFTEST_STATUS_JSON=$(python3 - "$SHELL_IDLE_PANE" <<'PY'
import json
import sys
pane = sys.argv[1]
print(json.dumps({
  "status": "running",
  "phase": "team-exec",
  "pending": 2,
  "in_progress": 0,
  "completed": 1,
  "failed": 0,
  "dead": 0,
  "non_reporting": 0,
  "panes": {"leader_pane_id": pane},
}))
PY
) bash "$MONITOR_RUN" --team shell-idle-team --repo "$TMP_DIR/repo" --job-name omx-monitor-shell-idle-team --dry-run)"
  tmux kill-session -t "$SHELL_IDLE_SESSION" >/dev/null 2>&1 || true
  assert_contains "$SHELL_IDLE_MONITOR_DRY" "terminal=true" "leader pane shell-idle escalates to terminal review"
  assert_contains "$SHELL_IDLE_MONITOR_DRY" "terminal_review_state=manual-supervisor-review" "leader pane shell-idle sets manual supervisor review state"
  assert_contains "$SHELL_IDLE_MONITOR_DRY" "leader idle" "leader pane shell-idle detail is surfaced"

  WRAPPER_CLEAN_OUT="$(bash "$TEAM_WRAPPER" --repo "$TMP_DIR/wrapper-repo" --objective-file "$TMP_DIR/wrapper-repo/objectives.md" --no-monitor --no-watchdog -- 2:executor 'wrapper clean launch selftest' 2>&1)"
  assert_contains "$WRAPPER_CLEAN_OUT" "monitor skipped by option" "wrapper clean repo launch passes preflight"

  set +e
  WRAPPER_NO_OBJECTIVE_OUT="$(bash "$TEAM_WRAPPER" --repo "$TMP_DIR/wrapper-repo" --no-monitor --no-watchdog -- 2:executor 'wrapper missing objective selftest' 2>&1)"
  WRAPPER_NO_OBJECTIVE_RC=$?
  set -e
  assert_equals "$WRAPPER_NO_OBJECTIVE_RC" "1" "wrapper blocks missing objective by default"
  assert_contains "$WRAPPER_NO_OBJECTIVE_OUT" "objective file is required by default" "wrapper missing objective block message"

  touch "$TMP_DIR/wrapper-repo/UNTRACKED.tmp"
  set +e
  WRAPPER_DIRTY_OUT="$(bash "$TEAM_WRAPPER" --repo "$TMP_DIR/wrapper-repo" --objective-file "$TMP_DIR/wrapper-repo/objectives.md" --no-monitor --no-watchdog -- 2:executor 'wrapper dirty repo selftest' 2>&1)"
  WRAPPER_DIRTY_RC=$?
  set -e
  rm -f "$TMP_DIR/wrapper-repo/UNTRACKED.tmp"
  assert_equals "$WRAPPER_DIRTY_RC" "1" "wrapper blocks dirty repo by default"
  assert_contains "$WRAPPER_DIRTY_OUT" "target repo must be clean before OMX launch" "wrapper dirty repo block message"

  set +e
  WRAPPER_ROOT_OUT="$(bash "$TEAM_WRAPPER" --repo "$WORKSPACE_ROOT" --objective-file "$TMP_DIR/repo/objectives.md" --no-monitor --no-watchdog -- 2:executor 'wrapper workspace root selftest' 2>&1)"
  WRAPPER_ROOT_RC=$?
  set -e
  assert_equals "$WRAPPER_ROOT_RC" "1" "wrapper blocks workspace root launch by default"
  assert_contains "$WRAPPER_ROOT_OUT" "workspace root launch is blocked by default" "wrapper workspace root block message"

  REVIEW_DRY="$(bash "$TERMINAL_REVIEW" --team sample-team --repo "$TMP_DIR/repo" --handoff-file "$TMP_DIR/repo/.omx/state/monitor/sample-team-terminal-handoff.json" --state-file "$TMP_DIR/repo/.omx/state/monitor/omx-monitor-sample-team.json" --dry-run)"
  assert_contains "$REVIEW_DRY" "objective_review_file=" "terminal review dry-run shows objective review file"
  assert_contains "$REVIEW_DRY" "ship_decision_review_file=" "terminal review dry-run shows ship decision review file"
  assert_contains "$REVIEW_DRY" "ship_recommendation_preview=" "terminal review dry-run previews ship recommendations"
  assert_contains "$REVIEW_DRY" "ship decision" "terminal review dry-run reports ship decision pending"
  assert_contains "$REVIEW_DRY" "dry-run=true" "terminal review dry-run reached"

  MANUAL_REVIEW_DRY="$(bash "$TERMINAL_REVIEW" --team sample-team --repo "$TMP_DIR/repo" --handoff-file "$TMP_DIR/repo/.omx/state/monitor/sample-team-manual-terminal-handoff.json" --state-file "$TMP_DIR/repo/.omx/state/monitor/omx-monitor-sample-team.json" --dry-run)"
  assert_contains "$MANUAL_REVIEW_DRY" "force_shutdown=true" "manual supervisor review auto-enables force shutdown"

  REQUESTER_HANDOFF_DRY="$(bash "$TERMINAL_REVIEW" --team requester-retry-team --repo "$TMP_DIR/review-repo" --handoff-file "$TMP_DIR/review-repo/.omx/state/monitor/requester-retry-team-terminal-handoff.json" --state-file "$TMP_DIR/review-repo/.omx/state/monitor/omx-monitor-requester-retry-team.json" --dry-run)"
  assert_contains "$REQUESTER_HANDOFF_DRY" "requester_handoff_chat_id=-1000000000000 topic_id=10" "requester handoff dry-run loads request topic routing"
  REQUESTER_HANDOFF_TEXT="$(printf '%s\n' "$REQUESTER_HANDOFF_DRY" | sed -n 's/^\[dry-run\] requester_handoff_text=//p')"
  assert_contains "$REQUESTER_HANDOFF_TEXT" "📋 OMX 자동 검토 완료 — requester-retry-team" "requester handoff uses slim Korean headline"
  assert_contains "$REQUESTER_HANDOFF_TEXT" "상태=추가 확인 필요" "requester handoff keeps concise pending state"
  assert_contains "$REQUESTER_HANDOFF_TEXT" "종료=검토 인계" "requester handoff keeps terminal state summary"
  assert_contains "$REQUESTER_HANDOFF_TEXT" "집계=완료 1 / 실패 0" "requester handoff keeps short count summary"
  assert_not_contains "$REQUESTER_HANDOFF_TEXT" "$TMP_DIR/review-repo" "requester handoff omits internal repo path"

  REVIEW_REAL_CLEAN_OUT="$(bash "$TERMINAL_REVIEW" --team review-clean-team --repo "$TMP_DIR/review-repo" --handoff-file "$TMP_DIR/review-repo/.omx/state/monitor/review-clean-team-terminal-handoff.json" --state-file "$TMP_DIR/review-repo/.omx/state/monitor/omx-monitor-review-clean-team.json" --no-report --no-shutdown)"
  assert_contains "$REVIEW_REAL_CLEAN_OUT" "== scope facts ==" "terminal review prints scope facts block"
  assert_contains "$REVIEW_REAL_CLEAN_OUT" "possible scope drift" "terminal review warns on conservative scope drift"
  CLEAN_E2E_STATUS="$(python3 - <<'PY' "$TMP_DIR/review-repo/.omx/state/monitor/review-clean-team-objective-review.json"
import json
import sys
payload = json.load(open(sys.argv[1]))
for item in payload.get("items", []):
    if "test:e2e:smoke" in str(item.get("text") or ""):
        print(item.get("status") or "")
        break
PY
)"
  assert_equals "$CLEAN_E2E_STATUS" "done" "terminal review auto-marks e2e smoke pass objective"
  CLEAN_SHIP_STATUS="$(python3 - <<'PY' "$TMP_DIR/review-repo/.omx/state/monitor/review-clean-team-objective-review.json"
import json
import sys
payload = json.load(open(sys.argv[1]))
for item in payload.get("items", []):
    if "ship recommendation artifact" in str(item.get("text") or "").lower():
        print(item.get("status") or "")
        break
PY
)"
  assert_equals "$CLEAN_SHIP_STATUS" "done" "terminal review auto-marks ship recommendation artifact objective"
  CLEAN_HANDOFF_STATUS="$(python3 - <<'PY' "$TMP_DIR/review-repo/.omx/state/monitor/review-clean-team-objective-review.json"
import json
import sys
payload = json.load(open(sys.argv[1]))
for item in payload.get("items", []):
    if "terminal handoff cleanly" in str(item.get("text") or "").lower():
        print(item.get("status") or "")
        break
PY
)"
  assert_equals "$CLEAN_HANDOFF_STATUS" "done" "clean terminal handoff auto-marks clean handoff objective"
  CLEAN_SCOPE_DRIFT="$(python3 - <<'PY' "$TMP_DIR/review-repo/.omx/state/monitor/review-clean-team-review-run.json"
import json
import sys
payload = json.load(open(sys.argv[1]))
facts = payload.get("scopeFacts") or {}
print("true" if facts.get("testOnlyIntent") and facts.get("nonTestFilesChanged") and facts.get("possibleScopeDrift") else "false")
PY
)"
  assert_equals "$CLEAN_SCOPE_DRIFT" "true" "review-run stores conservative scope drift facts"
  CLEAN_SHIP_PREFILL_READY="$(python3 - <<'PY' "$TMP_DIR/review-repo/.omx/state/monitor/review-clean-team-ship-decision.json"
import json
import sys
payload = json.load(open(sys.argv[1]))
commit_rec = payload.get("commitRecommendation") or {}
push_rec = payload.get("pushRecommendation") or {}
print("true" if commit_rec.get("lastUpdatedAt") and push_rec.get("lastUpdatedAt") else "false")
PY
)"
  assert_equals "$CLEAN_SHIP_PREFILL_READY" "true" "ship recommendation artifact records commit/push recommendations"
  CLEAN_COMMIT_PREFILL="$(python3 - <<'PY' "$TMP_DIR/review-repo/.omx/state/monitor/review-clean-team-ship-decision.json"
import json
import sys
payload = json.load(open(sys.argv[1]))
print((payload.get("commitRecommendation") or {}).get("decision") or "")
PY
)"
  assert_equals "$CLEAN_COMMIT_PREFILL" "pending" "scope drift keeps commit recommendation pending"
  CLEAN_PUSH_PREFILL="$(python3 - <<'PY' "$TMP_DIR/review-repo/.omx/state/monitor/review-clean-team-ship-decision.json"
import json
import sys
payload = json.load(open(sys.argv[1]))
print((payload.get("pushRecommendation") or {}).get("decision") or "")
PY
)"
  assert_equals "$CLEAN_PUSH_PREFILL" "pending" "scope drift keeps push recommendation pending"
  CLEAN_PREFILL_EVIDENCE="$(python3 - <<'PY' "$TMP_DIR/review-repo/.omx/state/monitor/review-clean-team-ship-decision.json"
import json
import sys
payload = json.load(open(sys.argv[1]))
print((payload.get("commitRecommendation") or {}).get("evidence") or "")
PY
)"
  assert_contains "$CLEAN_PREFILL_EVIDENCE" "possible scope drift detected" "scope drift evidence is recorded in ship recommendation"

  REVIEW_REAL_MANUAL_OUT="$(bash "$TERMINAL_REVIEW" --team review-manual-team --repo "$TMP_DIR/review-repo" --handoff-file "$TMP_DIR/review-repo/.omx/state/monitor/review-manual-team-terminal-handoff.json" --state-file "$TMP_DIR/review-repo/.omx/state/monitor/omx-monitor-review-manual-team.json" --no-report --no-shutdown)"
  MANUAL_REVIEW_STATE="$(python3 - <<'PY' "$TMP_DIR/review-repo/.omx/state/monitor/review-manual-team-review-run.json"
import json
import sys
payload = json.load(open(sys.argv[1]))
print(payload.get("terminalState") or "")
PY
)"
  assert_equals "$MANUAL_REVIEW_STATE" "manual-supervisor-review" "manual review keeps manual terminal state in review-run"
  MANUAL_HANDOFF_STATUS="$(python3 - <<'PY' "$TMP_DIR/review-repo/.omx/state/monitor/review-manual-team-objective-review.json"
import json
import sys
payload = json.load(open(sys.argv[1]))
for item in payload.get("items", []):
    if "terminal handoff cleanly" in str(item.get("text") or "").lower():
        print(item.get("status") or "")
        break
PY
)"
  assert_equals "$MANUAL_HANDOFF_STATUS" "pending" "manual supervisor review does not auto-mark clean handoff objective"

  # Requester handoff now uses Bot API topic delivery only (no session-id, no retry cron)
  # Verify dry-run shows topic routing without session fallback complexity
  REQUESTER_TOPIC_DRY="$(bash "$TERMINAL_REVIEW" --team requester-retry-team --repo "$TMP_DIR/review-repo" --handoff-file "$TMP_DIR/review-repo/.omx/state/monitor/requester-retry-team-terminal-handoff.json" --state-file "$TMP_DIR/review-repo/.omx/state/monitor/omx-monitor-requester-retry-team.json" --dry-run)"
  assert_contains "$REQUESTER_TOPIC_DRY" "requester_handoff_chat_id=-1000000000000 topic_id=10" "requester handoff dry-run uses direct topic routing"
  assert_contains "$REQUESTER_TOPIC_DRY" "requester_handoff_text=" "requester handoff dry-run outputs handoff text"
  assert_not_contains "$REQUESTER_TOPIC_DRY" "session_id" "requester handoff has no session-id path"

  cat > "$TMP_DIR/repo/.omx/state/monitor/omx-monitor-stale-team.json" <<JSON
{
  "team": "stale-team",
  "repo": "$TMP_DIR/repo",
  "jobName": "omx-monitor-stale-team",
  "jobId": "job-monitor-stale",
  "cadence": {"every": "3m", "intervalMs": 180000},
  "nextExpectedRunAtMs": 1000,
  "terminal": false,
  "lastState": "progressing"
}
JSON
  WATCHDOG_STALE_DRY="$(bash "$WATCHDOG_RUN" --team stale-team --repo "$TMP_DIR/repo" --monitor-job-name omx-monitor-stale-team --dry-run)"
  assert_contains "$WATCHDOG_STALE_DRY" "would run cron job now" "watchdog stale dry-run forces monitor"

  WATCHDOG_TERM_DRY="$(bash "$WATCHDOG_RUN" --team sample-team --repo "$TMP_DIR/repo" --monitor-job-name omx-monitor-sample-team --dry-run)"
  assert_contains "$WATCHDOG_TERM_DRY" "review_dispatch=" "watchdog terminal dry-run redispatches review"

  cat > "$TMP_DIR/repo/.omx/state/monitor/sample-team-review-run.json" <<JSON
{
  "status": "running",
  "handoffSentAtMs": 1774426284094
}
JSON
  WATCHDOG_TERM_RUNNING_DRY="$(bash "$WATCHDOG_RUN" --team sample-team --repo "$TMP_DIR/repo" --monitor-job-name omx-monitor-sample-team --dry-run)"
  assert_contains "$WATCHDOG_TERM_RUNNING_DRY" "keeping watchdog armed" "watchdog keeps itself armed while review is running"
  assert_not_contains "$WATCHDOG_TERM_RUNNING_DRY" "review_dispatch=" "watchdog does not redispatch while review is already running"
  assert_not_contains "$WATCHDOG_TERM_RUNNING_DRY" "remove itself because review completed" "watchdog does not remove itself on running review"
  rm -f "$TMP_DIR/repo/.omx/state/monitor/sample-team-review-run.json"
fi

if [ "$MODE" = "live" ] || [ "$MODE" = "full" ]; then
  echo
  echo "== live internal checks =="
  LIVE_REVIEW_OUT="$(bash "$REVIEW_CRON" dispatch --team sample-team --repo "$TMP_DIR/repo" --handoff-file "$TMP_DIR/repo/.omx/state/monitor/sample-team-terminal-handoff.json" --state-file "$TMP_DIR/repo/.omx/state/monitor/omx-monitor-sample-team.json" --at +10m)"
  assert_contains "$LIVE_REVIEW_OUT" "dispatched omx review cron:" "live review cron dispatch"
  bash "$REVIEW_CRON" remove --team sample-team --repo "$TMP_DIR/repo" >/dev/null
  echo "[PASS] live review cron remove"
  PASS_COUNT=$((PASS_COUNT + 1))

  LIVE_WATCHDOG_OUT="$(bash "$WATCHDOG_CRON" install --team sample-team --repo "$TMP_DIR/repo" --monitor-name omx-monitor-sample-team --disabled)"
  assert_contains "$LIVE_WATCHDOG_OUT" "installed omx watchdog cron:" "live watchdog cron install"
  bash "$WATCHDOG_CRON" remove --team sample-team --repo "$TMP_DIR/repo" >/dev/null
  echo "[PASS] live watchdog cron remove"
  PASS_COUNT=$((PASS_COUNT + 1))
fi

echo
echo "selftest results: pass=$PASS_COUNT fail=$FAIL_COUNT"
if [ "$FAIL_COUNT" -ne 0 ]; then
  exit 1
fi

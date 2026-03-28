#!/usr/bin/env bash
# omx-pipeline-review.sh — Pipeline review phase (runs as isolated one-shot cron)
# Performs comprehensive review and prepares supervisor handoff.
# It MUST NOT send final user reports or directly trigger retry/escalate.
#
# Usage: bash work/omx-pipeline-review.sh --pipeline-id <id> --repo <path>
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
STATE_HELPER="${SCRIPT_DIR}/omx-state-update.py"

# ── error trap: always notify on unexpected failure ──
_review_error_handler() {
  local exit_code=$?
  local line_no=${1:-unknown}
  # try to send alert
  local BOT_TOKEN
  BOT_TOKEN=$(python3 -c "import json;print(json.load(open('${OPENCLAW_CONFIG:-$HOME/.openclaw/openclaw.json}')).get('channels',{}).get('telegram',{}).get('botToken',''))" 2>/dev/null || echo "")
  if [[ -n "$BOT_TOKEN" ]]; then
    curl -s "https://api.telegram.org/bot${BOT_TOKEN}/sendMessage" \
      -d "chat_id=-1000000000000" \
      -d "message_thread_id=454" \
      -d "text=❌ Pipeline Review 스크립트 에러
Pipeline: ${PIPELINE_ID:-unknown}
Line: ${line_no}
Exit: ${exit_code}
주인님 확인 필요" >/dev/null 2>&1 || true
  fi
}
trap '_review_error_handler ${LINENO}' ERR

PIPELINE_ID=""
REPO=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --pipeline-id) PIPELINE_ID="$2"; shift 2;;
    --repo) REPO="$2"; shift 2;;
    *) shift;;
  esac
done

if [[ -z "$PIPELINE_ID" || -z "$REPO" ]]; then
  echo "❌ --pipeline-id and --repo required" >&2; exit 1
fi

PIPELINE_DIR="${REPO}/.omx/state/pipeline/${PIPELINE_ID}"
CONFIG="${PIPELINE_DIR}/config.json"
LOOP_META="${PIPELINE_DIR}/loop-meta.json"

if [[ ! -f "$CONFIG" ]]; then echo "❌ Pipeline not found" >&2; exit 1; fi

# ── load config ──
ALERTS="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('alerts','on'))")"
PROGRESS_TOPIC="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('progressTopic','454'))")"
REPORT_TOPIC="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('reportTopic','454'))")"
REPORT_TO="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('reportTo','alarm'))")"
OBJECTIVE_FILE="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('objectiveFile',''))")"
OBJECTIVE_CLASS="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('objectiveClass','implementation'))")"
ALLOW_NOOP_PASS="$(python3 -c "import json;print('true' if json.load(open('${CONFIG}')).get('allowNoopPass', False) else 'false')")"
REFERENCE_DOCS="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('referenceDocs',''))")"
MAX_RETRIES="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('maxRetries',2))")"
BASE_COMMIT="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('baseCommit',''))")"
SKIP_SUPERVISOR_RUNNER_CONFIG="$(python3 -c "import json;print('true' if json.load(open('${CONFIG}')).get('skipSupervisorRunner', False) else 'false')")"
SKIP_SUPERVISOR_RUNNER="${OMX_PIPELINE_SKIP_SUPERVISOR_RUNNER:-$SKIP_SUPERVISOR_RUNNER_CONFIG}"
CURRENT_ATTEMPT="$(python3 -c "import json;print(json.load(open('${LOOP_META}')).get('currentAttempt',1))")"
CURRENT_REVIEW_EPOCH="$(python3 -c "import json;print(json.load(open('${LOOP_META}')).get('reviewEpoch',0))")"
export CURRENT_ATTEMPT CURRENT_REVIEW_EPOCH

ATTEMPT_DIR="${PIPELINE_DIR}/attempt-${CURRENT_ATTEMPT}"
mkdir -p "$ATTEMPT_DIR"
REVIEW_LOCK_DIR="${ATTEMPT_DIR}/review.lock"
REVIEW_RUN_FILE="${ATTEMPT_DIR}/review-run.json"
REVIEW_STARTED_MARKER="${ATTEMPT_DIR}/review.started"
REVIEW_DONE_MARKER="${ATTEMPT_DIR}/review.done"
REVIEW_WATCHDOG_JOB="pipeline-review-watchdog-${PIPELINE_ID}"
REVIEW_STARTED_MS="$(python3 -c 'import time; print(int(time.time()*1000))')"
REVIEW_STARTED_AT="$(python3 - "$REVIEW_STARTED_MS" <<'PY'
from datetime import datetime, timezone
import sys
print(datetime.fromtimestamp(int(sys.argv[1]) / 1000, tz=timezone.utc).isoformat().replace('+00:00', 'Z'))
PY
)"
REVIEW_HEARTBEAT_COUNT=0
REVIEW_ACTIVE=false
REVIEW_FINALIZED=false

if [[ -f "$REVIEW_DONE_MARKER" ]]; then
  echo "ℹ️ Review already completed for attempt ${CURRENT_ATTEMPT}; skipping duplicate run"
  exit 0
fi

# ── helpers ──
state_get_field() {
  local field="$1"
  python3 - "$LOOP_META" "$field" <<'PY'
import json, sys
path, field = sys.argv[1], sys.argv[2]
try:
    data = json.load(open(path))
except Exception:
    print("")
    raise SystemExit
value = data.get(field, "")
if isinstance(value, bool):
    print("true" if value else "false")
elif value is None:
    print("")
else:
    print(value)
PY
}

state_merge_json() {
  local reason="$1" patch_json="$2"
  shift 2 || true
  python3 "$STATE_HELPER" merge \
    --file "$LOOP_META" \
    --writer pipeline-review \
    --reason "$reason" \
    --patch-json "$patch_json" \
    "$@"
}

state_transition_json() {
  local reason="$1" to_status="$2"
  local patch_json='{}'
  if [[ $# -ge 3 ]]; then
    patch_json="$3"
  fi
  shift 3 || true
  python3 "$STATE_HELPER" transition \
    --file "$LOOP_META" \
    --writer pipeline-review \
    --reason "$reason" \
    --to-status "$to_status" \
    --status-owner pipeline-review \
    --status-reason "$reason" \
    --patch-json "$patch_json" \
    "$@"
}

review_state_merge_json() {
  local reason="$1" patch_json="$2"
  shift 2 || true
  python3 "$STATE_HELPER" merge \
    --file "$REVIEW_RUN_FILE" \
    --writer pipeline-review \
    --reason "$reason" \
    --patch-json "$patch_json" \
    --skip-transition-guard \
    "$@"
}

json_changed() {
  RESULT_JSON="$1" python3 - <<'PY'
import json, os
raw = os.environ.get('RESULT_JSON', '').strip() or '{}'
try:
    data = json.loads(raw)
except Exception:
    print('false')
    raise SystemExit
print('true' if data.get('changed') else 'false')
PY
}

write_review_lock_owner() {
  python3 - "$REVIEW_LOCK_DIR/owner.json" <<'PY'
import json, os, socket, sys, time
from datetime import datetime, timezone
path = sys.argv[1]
now = datetime.now(timezone.utc)
payload = {
    'writer': 'pipeline-review',
    'pid': os.getpid(),
    'host': socket.gethostname(),
    'reason': 'review-run-lock',
    'startedAtMs': int(time.time() * 1000),
    'startedAt': now.isoformat().replace('+00:00', 'Z'),
}
with open(path, 'w') as f:
    json.dump(payload, f, indent=2)
PY
}

bot_send() {
  local topic_id="$1" text="$2"
  local BOT_TOKEN
  BOT_TOKEN=$(python3 -c "import json;print(json.load(open('${OPENCLAW_CONFIG:-$HOME/.openclaw/openclaw.json}')).get('channels',{}).get('telegram',{}).get('botToken',''))")
  curl -s "https://api.telegram.org/bot${BOT_TOKEN}/sendMessage" \
    -d "chat_id=-1000000000000" \
    -d "message_thread_id=${topic_id}" \
    -d "text=${text}" \
    -d "parse_mode=Markdown" >/dev/null 2>&1 || true
}

record_event_once() {
  local event_key="$1" payload_json="${2:-{}}"
  local patch_json
  shift 2 || true
  patch_json="$(EVENT_KEY="$event_key" EVENT_PAYLOAD_JSON="$payload_json" python3 - <<'PY'
import json, os, time
from datetime import datetime, timezone
now = datetime.now(timezone.utc)
base = json.loads(os.environ['EVENT_PAYLOAD_JSON'])
if not isinstance(base, dict):
    base = {'value': base}
base.setdefault('notifiedAt', now.isoformat().replace('+00:00', 'Z'))
base.setdefault('notifiedAtMs', int(time.time() * 1000))
patch = {'notificationState': {'events': {os.environ['EVENT_KEY']: base}}}
print(json.dumps(patch, ensure_ascii=False))
PY
)"
  python3 "$STATE_HELPER" merge \
    --file "$LOOP_META" \
    --writer pipeline-review \
    --reason "event_${event_key}" \
    --patch-json "$patch_json" \
    "$@"
}

review_progress() {
  local phase="$1" step="$2"
  local queued_at queued_at_ms expected_by expected_by_ms redispatch_count now_ms now_iso patch_json run_patch_json
  queued_at="$(state_get_field reviewQueuedAt)"
  queued_at_ms="$(state_get_field reviewQueuedAtMs)"
  expected_by="$(state_get_field reviewExpectedBy)"
  expected_by_ms="$(state_get_field reviewExpectedByMs)"
  redispatch_count="$(state_get_field reviewRedispatchCount)"
  [[ -n "$redispatch_count" ]] || redispatch_count=0
  REVIEW_HEARTBEAT_COUNT=$(( REVIEW_HEARTBEAT_COUNT + 1 ))
  now_ms="$(python3 -c 'import time; print(int(time.time()*1000))')"
  now_iso="$(python3 - "$now_ms" <<'PY'
from datetime import datetime, timezone
import sys
print(datetime.fromtimestamp(int(sys.argv[1]) / 1000, tz=timezone.utc).isoformat().replace('+00:00', 'Z'))
PY
)"
  patch_json="$(python3 - "$queued_at" "$queued_at_ms" "$expected_by" "$expected_by_ms" "$now_iso" "$now_ms" "$phase" "$step" "$REVIEW_HEARTBEAT_COUNT" "$CURRENT_REVIEW_EPOCH" "$CURRENT_ATTEMPT" "$PIPELINE_ID" "$redispatch_count" "$REVIEW_STARTED_AT" "$REVIEW_STARTED_MS" <<'PY'
import json, os, sys
queued_at, queued_at_ms, expected_by, expected_by_ms, now_iso, now_ms, phase, step, heartbeat_count, review_epoch, current_attempt, pipeline_id, redispatch_count, started_at, started_ms = sys.argv[1:16]
payload = {
    'reviewStartedAt': started_at,
    'reviewStartedAtMs': int(started_ms),
    'reviewStartedEpoch': int(review_epoch),
    'reviewLastProgressAt': now_iso,
    'reviewLastProgressAtMs': int(now_ms),
    'reviewLastProgressEpoch': int(review_epoch),
    'reviewHeartbeatCount': int(heartbeat_count),
    'reviewPhase': phase,
    'reviewStep': step,
    'reviewLease': {
        'status': 'running',
        'owner': 'pipeline-review',
        'pipelineId': pipeline_id,
        'attempt': int(current_attempt),
        'reviewEpoch': int(review_epoch),
        'phase': phase,
        'step': step,
        'heartbeatCount': int(heartbeat_count),
        'lastProgressAt': now_iso,
        'lastProgressAtMs': int(now_ms),
        'pid': os.getpid(),
    },
}
if queued_at:
    payload['reviewQueuedAt'] = queued_at
if queued_at_ms:
    payload['reviewQueuedAtMs'] = int(queued_at_ms)
if expected_by:
    payload['reviewExpectedBy'] = expected_by
if expected_by_ms:
    payload['reviewExpectedByMs'] = int(expected_by_ms)
payload['reviewRedispatchCount'] = int(redispatch_count)
print(json.dumps(payload, ensure_ascii=False))
PY
)"
  run_patch_json="$(python3 - "$PIPELINE_ID" "$CURRENT_ATTEMPT" "$queued_at" "$queued_at_ms" "$expected_by" "$expected_by_ms" "$REVIEW_STARTED_AT" "$REVIEW_STARTED_MS" "$now_iso" "$now_ms" "$phase" "$step" "$REVIEW_HEARTBEAT_COUNT" "$CURRENT_REVIEW_EPOCH" "$redispatch_count" <<'PY'
import json, sys
pipeline_id, current_attempt, queued_at, queued_at_ms, expected_by, expected_by_ms, started_at, started_ms, now_iso, now_ms, phase, step, heartbeat_count, review_epoch, redispatch_count = sys.argv[1:16]
payload = {
    'pipelineId': pipeline_id,
    'attempt': int(current_attempt),
    'status': 'running',
    'reviewEpoch': int(review_epoch),
    'reviewQueuedAt': queued_at or None,
    'reviewQueuedAtMs': int(queued_at_ms) if queued_at_ms else None,
    'reviewExpectedBy': expected_by or None,
    'reviewExpectedByMs': int(expected_by_ms) if expected_by_ms else None,
    'reviewStartedAt': started_at,
    'reviewStartedAtMs': int(started_ms),
    'handoffSentAtMs': None,
    'startedAt': started_at,
    'startedAtMs': int(started_ms),
    'lastProgressAt': now_iso,
    'lastProgressAtMs': int(now_ms),
    'heartbeatCount': int(heartbeat_count),
    'phase': phase,
    'step': step,
    'redispatchCount': int(redispatch_count),
}
print(json.dumps(payload, ensure_ascii=False))
PY
)"
  review_state_merge_json "review_progress_${phase}_${step}" "$run_patch_json" \
    --expect-review-epoch "$CURRENT_REVIEW_EPOCH" \
    --noop-on-expect-mismatch >/dev/null || true
  state_merge_json "review_progress_${phase}_${step}" "$patch_json" \
    --expect-status reviewing \
    --expect-review-epoch "$CURRENT_REVIEW_EPOCH" \
    --noop-on-expect-mismatch >/dev/null || true
}

finalize_review_exit() {
  local rc=$?
  rm -f "$REVIEW_LOCK_DIR/owner.json" 2>/dev/null || true
  rmdir "$REVIEW_LOCK_DIR" 2>/dev/null || true
  if [[ "$REVIEW_ACTIVE" == "true" && "$REVIEW_FINALIZED" != "true" && "$rc" -ne 0 ]]; then
    local failed_now_ms failed_now_iso failed_patch_json failed_loop_patch_json
    failed_now_ms="$(python3 -c 'import time; print(int(time.time()*1000))')"
    failed_now_iso="$(python3 - "$failed_now_ms" <<'PY'
from datetime import datetime, timezone
import sys
print(datetime.fromtimestamp(int(sys.argv[1]) / 1000, tz=timezone.utc).isoformat().replace('+00:00', 'Z'))
PY
)"
    failed_patch_json="$(python3 - "$PIPELINE_ID" "$CURRENT_ATTEMPT" "$CURRENT_REVIEW_EPOCH" "$REVIEW_STARTED_AT" "$REVIEW_STARTED_MS" "$failed_now_iso" "$failed_now_ms" "$REVIEW_HEARTBEAT_COUNT" <<'PY'
import json, sys
pipeline_id, current_attempt, review_epoch, started_at, started_ms, failed_at, failed_ms, heartbeat_count = sys.argv[1:9]
payload = {
    'pipelineId': pipeline_id,
    'attempt': int(current_attempt),
    'status': 'failed',
    'reviewEpoch': int(review_epoch),
    'reviewStartedAt': started_at,
    'reviewStartedAtMs': int(started_ms),
    'startedAt': started_at,
    'startedAtMs': int(started_ms),
    'completedAt': failed_at,
    'completedAtMs': int(failed_ms),
    'lastProgressAt': failed_at,
    'lastProgressAtMs': int(failed_ms),
    'heartbeatCount': int(heartbeat_count),
    'phase': 'failed',
    'step': 'script-exit',
    'failureReason': 'review_script_failed',
}
print(json.dumps(payload, ensure_ascii=False))
PY
)"
    failed_loop_patch_json='{"reviewFailureReason":"review_script_failed","reviewPhase":"failed","reviewStep":"script-exit","reviewLease":null}'
    review_state_merge_json review_script_failed "$failed_patch_json" \
      --expect-review-epoch "$CURRENT_REVIEW_EPOCH" \
      --noop-on-expect-mismatch >/dev/null || true
    state_merge_json review_script_failed "$failed_loop_patch_json" \
      --expect-status reviewing \
      --expect-review-epoch "$CURRENT_REVIEW_EPOCH" \
      --noop-on-expect-mismatch >/dev/null || true
  fi
  exit $rc
}

if ! mkdir "$REVIEW_LOCK_DIR" 2>/dev/null; then
  REVIEW_DUPLICATE_BLOCKED_NEXT="$(python3 - "$LOOP_META" <<'PY'
import json, sys
try:
    meta = json.load(open(sys.argv[1]))
except Exception:
    meta = {}
print(int(meta.get('reviewDuplicateBlocked') or 0) + 1)
PY
)"
  state_merge_json "review_duplicate_blocked" "{\"reviewDuplicateBlocked\": ${REVIEW_DUPLICATE_BLOCKED_NEXT}}" \
    --expect-status reviewing \
    --noop-on-expect-mismatch >/dev/null || true
  echo "ℹ️ Review lock already held for attempt ${CURRENT_ATTEMPT}; skipping duplicate run"
  exit 0
fi
write_review_lock_owner

date -u +%Y-%m-%dT%H:%M:%SZ > "$REVIEW_STARTED_MARKER"
START_PATCH_JSON="$(python3 - "$PIPELINE_ID" "$CURRENT_ATTEMPT" "$CURRENT_REVIEW_EPOCH" "$REVIEW_STARTED_AT" "$REVIEW_STARTED_MS" <<'PY'
import json, sys
pipeline_id, current_attempt, review_epoch, started_at, started_ms = sys.argv[1:6]
payload = {
    'pipelineId': pipeline_id,
    'attempt': int(current_attempt),
    'status': 'running',
    'reviewEpoch': int(review_epoch),
    'reviewStartedAt': started_at,
    'reviewStartedAtMs': int(started_ms),
    'handoffSentAtMs': None,
    'startedAt': started_at,
    'startedAtMs': int(started_ms),
    'heartbeatCount': 0,
    'phase': 'startup',
    'step': 'lock-acquired',
}
print(json.dumps(payload, ensure_ascii=False))
PY
)"
review_state_merge_json review_started "$START_PATCH_JSON" >/dev/null || true
START_LOOP_PATCH_JSON='{"reviewStartedEpoch":'"$CURRENT_REVIEW_EPOCH"',"reviewAttemptLock":"attempt-'"$CURRENT_ATTEMPT"'"}'
START_RESULT="$(state_merge_json review_started "$START_LOOP_PATCH_JSON" \
  --expect-status reviewing \
  --expect-review-epoch "$CURRENT_REVIEW_EPOCH" \
  --noop-on-expect-mismatch)"
if [[ "$(json_changed "$START_RESULT")" != "true" ]]; then
  rm -f "$REVIEW_LOCK_DIR/owner.json" 2>/dev/null || true
  rmdir "$REVIEW_LOCK_DIR" 2>/dev/null || true
  echo "ℹ️ Review epoch/status advanced before start; skipping stale review run"
  exit 0
fi
record_event_once \
  "review_started_attempt_${CURRENT_ATTEMPT}_epoch_${CURRENT_REVIEW_EPOCH}" \
  "{\"attempt\": ${CURRENT_ATTEMPT}, \"reviewEpoch\": ${CURRENT_REVIEW_EPOCH}, \"startedAt\": \"${REVIEW_STARTED_AT}\", \"startedAtMs\": ${REVIEW_STARTED_MS}}" \
  --expect-status reviewing \
  --expect-review-epoch "$CURRENT_REVIEW_EPOCH" \
  --noop-on-expect-mismatch >/dev/null || true
REVIEW_ACTIVE=true
trap finalize_review_exit EXIT
review_progress startup lock-acquired

# ── Step 1: Shutdown team if still running ──
echo "🛑 Step 1: Shutdown team..."
review_progress step-1 shutdown-team
CURRENT_TEAM="$(python3 -c "import json;print(json.load(open('${LOOP_META}')).get('currentTeam',''))")"
if [[ -n "$CURRENT_TEAM" ]]; then
  (cd "$REPO" && omx team shutdown "$CURRENT_TEAM" 2>/dev/null) || true
  sleep 3
fi

# ── Step 2: Collect diff ──
echo "📝 Step 2: Collecting diff..."
review_progress step-2 collect-diff
DIFF_FILE="${ATTEMPT_DIR}/diff.patch"
if [[ -n "$BASE_COMMIT" ]]; then
  (cd "$REPO" && git diff "${BASE_COMMIT}..HEAD" > "$DIFF_FILE" 2>/dev/null) || true
else
  (cd "$REPO" && git diff HEAD~10..HEAD > "$DIFF_FILE" 2>/dev/null) || true
fi

DIFF_STAT="$(cd "$REPO" && git diff --stat "${BASE_COMMIT}..HEAD" 2>/dev/null || echo "(no diff stat)")"
COMMIT_LOG="$(cd "$REPO" && git log --oneline "${BASE_COMMIT}..HEAD" 2>/dev/null || echo "(no commits)")"
FILES_CHANGED="$(echo "$DIFF_STAT" | tail -1)"

# ── Step 3: Run tests ──
echo "🧪 Step 3: Running tests..."
review_progress step-3 run-tests
TEST_RESULT_FILE="${ATTEMPT_DIR}/test-results.txt"
TEST_EXIT_CODE=0

# detect test runner
cd "$REPO"
if [[ -f "package.json" ]]; then
  if grep -q '"test"' package.json 2>/dev/null; then
    npm test > "$TEST_RESULT_FILE" 2>&1 || TEST_EXIT_CODE=$?
  fi
elif [[ -f "Makefile" ]] && grep -q '^test:' Makefile 2>/dev/null; then
  make test > "$TEST_RESULT_FILE" 2>&1 || TEST_EXIT_CODE=$?
elif [[ -f "pytest.ini" || -f "setup.py" || -f "pyproject.toml" ]]; then
  python3 -m pytest > "$TEST_RESULT_FILE" 2>&1 || TEST_EXIT_CODE=$?
else
  echo "(no test runner detected)" > "$TEST_RESULT_FILE"
fi

# ── Step 4: Run lint/typecheck ──
echo "🔍 Step 4: Running lint/typecheck..."
review_progress step-4 run-lint
LINT_RESULT_FILE="${ATTEMPT_DIR}/lint-results.txt"
LINT_EXIT_CODE=0

if [[ -f "package.json" ]]; then
  if grep -q '"lint"' package.json 2>/dev/null; then
    npm run lint > "$LINT_RESULT_FILE" 2>&1 || LINT_EXIT_CODE=$?
  fi
  if grep -q '"typecheck"' package.json 2>/dev/null; then
    npm run typecheck >> "$LINT_RESULT_FILE" 2>&1 || LINT_EXIT_CODE=$?
  fi
else
  echo "(no lint/typecheck detected)" > "$LINT_RESULT_FILE"
fi

# ── Step 5: Read objective ──
echo "📋 Step 5: Reading objective..."
review_progress step-5 read-objective
OBJECTIVE_CONTENT=""
if [[ -n "$OBJECTIVE_FILE" && -f "$OBJECTIVE_FILE" ]]; then
  OBJECTIVE_CONTENT="$(cat "$OBJECTIVE_FILE")"
fi

# ── Step 6: Read reference docs ──
echo "📚 Step 6: Reading reference docs..."
review_progress step-6 read-reference-docs
REF_CONTENT=""
if [[ -n "$REFERENCE_DOCS" ]]; then
  IFS=',' read -ra DOC_PATHS <<< "$REFERENCE_DOCS"
  for doc_path in "${DOC_PATHS[@]}"; do
    doc_path="$(echo "$doc_path" | xargs)"  # trim
    if [[ -f "$doc_path" ]]; then
      REF_CONTENT+="
--- ${doc_path} ---
$(head -200 "$doc_path")
"
    fi
  done
fi

# ── Step 7: Build review verdict ──
echo "⚖️ Step 7: Building verdict..."
review_progress step-7 build-verdict

# truncate large outputs
DIFF_TRUNCATED="$(head -500 "$DIFF_FILE" 2>/dev/null || echo "")"
TEST_OUTPUT="$(tail -100 "$TEST_RESULT_FILE" 2>/dev/null || echo "")"
LINT_OUTPUT="$(tail -50 "$LINT_RESULT_FILE" 2>/dev/null || echo "")"

REVIEW_JSON="${ATTEMPT_DIR}/review-result.json"

export ATTEMPT_DIR TEST_EXIT_CODE LINT_EXIT_CODE DIFF_STAT COMMIT_LOG FILES_CHANGED OBJECTIVE_CONTENT
export OBJECTIVE_CLASS ALLOW_NOOP_PASS
export TEST_OUTPUT="$(tail -100 "$TEST_RESULT_FILE" 2>/dev/null || echo "")"
export LINT_OUTPUT="$(tail -50 "$LINT_RESULT_FILE" 2>/dev/null || echo "")"
export CHANGED_FILES_RAW="$(cd "$REPO" && git diff --name-only "${BASE_COMMIT}..HEAD" 2>/dev/null || echo "")"
export DIFF_CONTENT_RAW="$(head -800 "$DIFF_FILE" 2>/dev/null || echo "")"

python3 << 'PYEOF'
import json, sys, os, re

attempt_dir = os.environ.get("ATTEMPT_DIR", "")
current_attempt = int(os.environ.get("CURRENT_ATTEMPT", "1"))
test_exit = int(os.environ.get("TEST_EXIT_CODE", "0"))
lint_exit = int(os.environ.get("LINT_EXIT_CODE", "0"))
diff_stat = os.environ.get("DIFF_STAT", "")
commit_log = os.environ.get("COMMIT_LOG", "")
files_changed = os.environ.get("FILES_CHANGED", "")
objective_content = os.environ.get("OBJECTIVE_CONTENT", "")
objective_class = os.environ.get("OBJECTIVE_CLASS", "implementation")
allow_noop_pass = os.environ.get("ALLOW_NOOP_PASS", "false").lower() == "true"
test_output = os.environ.get("TEST_OUTPUT", "")
lint_output = os.environ.get("LINT_OUTPUT", "")
changed_files_raw = os.environ.get("CHANGED_FILES_RAW", "")
diff_content_raw = os.environ.get("DIFF_CONTENT_RAW", "")

# Determine test results
test_passed = 0
test_failed = 0
test_skipped = 0

# Try to parse common test output formats
for line in test_output.split('\n'):
    # Jest/vitest format: Tests: X passed, Y failed
    m = re.search(r'(\d+)\s+passed', line)
    if m: test_passed = max(test_passed, int(m.group(1)))
    m = re.search(r'(\d+)\s+failed', line)
    if m: test_failed = max(test_failed, int(m.group(1)))
    m = re.search(r'(\d+)\s+skipped', line)
    if m: test_skipped = max(test_skipped, int(m.group(1)))
    # pytest format
    m = re.search(r'(\d+) passed', line)
    if m: test_passed = max(test_passed, int(m.group(1)))
    m = re.search(r'(\d+) failed', line)
    if m: test_failed = max(test_failed, int(m.group(1)))

# Determine objective completion
# Parse only items under "## Objectives" or "## Done When" sections
# Skip items under other sections like Constraints, Reference Files, etc.
objective_items = []
objective_done = []
objective_missing = []

if objective_content:
    in_objective_section = False
    objective_sections = {'objectives', 'done when', 'done_when', 'requirements', 'tasks', 'goals'}
    skip_sections = {'constraints', 'reference files', 'reference', 'context', 'notes', 'goal'}
    
    for line in objective_content.split('\n'):
        stripped = line.strip()
        
        # detect section headers
        if stripped.startswith('## '):
            section_name = stripped[3:].strip().lower()
            in_objective_section = section_name in objective_sections
            continue
        elif stripped.startswith('# '):
            # top-level header — not a section, reset
            in_objective_section = False
            continue
        
        if not in_objective_section:
            continue
        
        if stripped.startswith('- [x]') or stripped.startswith('- [X]'):
            objective_done.append(stripped)
            objective_items.append(stripped)
        elif stripped.startswith('- [ ]'):
            objective_missing.append(stripped)
            objective_items.append(stripped)
        elif stripped.startswith('- ') and len(stripped) > 4:
            # plain bullet in objective section = unchecked
            objective_items.append(stripped)
            objective_missing.append(stripped)

def glob_to_regex(pattern: str) -> str:
    import re
    escaped = re.escape(pattern)
    escaped = escaped.replace(r'\*\*', '.*').replace(r'\*', '[^/]*')
    return '^' + escaped + '$'

def parse_attempt_path_rules(markdown: str, attempt: int):
    allowed = []
    forbidden = []
    current = None
    allowed_header = f'attempt {attempt} allowed paths'
    forbidden_header = f'attempt {attempt} forbidden paths'
    for raw in markdown.split('\n'):
        line = raw.strip()
        if line.startswith('## '):
            name = line[3:].strip().lower()
            if name == allowed_header:
                current = 'allowed'
            elif name == forbidden_header:
                current = 'forbidden'
            else:
                current = None
            continue
        if current and line.startswith('- '):
            path = line[2:].strip().strip('`')
            if path:
                if current == 'allowed':
                    allowed.append(path)
                else:
                    forbidden.append(path)
    return allowed, forbidden

def parse_single_allowed_file(markdown: str):
    for raw in markdown.split('\n'):
        line = raw.strip()
        m = re.match(r'-\s*Allowed file:\s*`([^`]+)`', line, re.I)
        if m:
            return m.group(1).strip()
        m = re.match(r'Allowed file:\s*`([^`]+)`', line, re.I)
        if m:
            return m.group(1).strip()
    return ''

def is_generated_or_cache_file(path: str) -> bool:
    lowered = path.lower()
    return (
        '/__pycache__/' in lowered
        or lowered.startswith('__pycache__/')
        or lowered.endswith('.pyc')
        or lowered.endswith('.pyo')
        or lowered.endswith('.pyd')
    )

# Build fail reasons
fail_reasons = []
warnings = []
quality_flags = []
if test_exit != 0:
    fail_reasons.append(f"Tests failed (exit code {test_exit}, {test_failed} failures)")
if lint_exit != 0:
    fail_reasons.append(f"Lint/typecheck failed (exit code {lint_exit})")

changed_files = [x.strip() for x in changed_files_raw.split('\n') if x.strip()]
changed_files_count = len(changed_files)
objective_paths = re.findall(r'`([^`]+)`', objective_content)
objective_file_paths = [p for p in objective_paths if '/' in p or '.' in p]
relevant_test_mentioned = bool(re.search(r'test|lint|typecheck|vitest|jest|pytest', objective_content, re.I))
single_allowed_file = parse_single_allowed_file(objective_content)
generated_changed_files = [cf for cf in changed_files if is_generated_or_cache_file(cf)]
non_allowed_changed_files = [cf for cf in changed_files if single_allowed_file and cf != single_allowed_file]

# attempt-aware phase guard
allowed_paths, forbidden_paths = parse_attempt_path_rules(objective_content, current_attempt)
phase_guard = {
    'attempt': current_attempt,
    'allowedPaths': allowed_paths,
    'forbiddenPaths': forbidden_paths,
    'violations': []
}
if forbidden_paths:
    forbidden_rx = [(p, re.compile(glob_to_regex(p))) for p in forbidden_paths]
    for cf in changed_files:
        for raw, rx in forbidden_rx:
            if rx.match(cf):
                phase_guard['violations'].append({'type': 'forbidden', 'path': cf, 'rule': raw})
                break
if allowed_paths:
    allowed_rx = [(p, re.compile(glob_to_regex(p))) for p in allowed_paths]
    for cf in changed_files:
        if not any(rx.match(cf) for _, rx in allowed_rx):
            phase_guard['violations'].append({'type': 'outside_allowed', 'path': cf, 'rule': 'allowedPaths'})

# Objective completion is informational — checkbox state in the file
if objective_missing and objective_items:
    completion_pct = len(objective_done) / len(objective_items) * 100 if objective_items else 100
    if completion_pct < 80:
        warnings.append(f"Objective checkboxes unchecked ({completion_pct:.0f}%): {len(objective_missing)} items — verify via code review")
else:
    completion_pct = 100

# selftest/noop objectives should not fail solely because checklist boxes remain unchecked
if objective_class in {"validation-selftest", "noop-safe"} and objective_items and completion_pct < 100:
    warnings.append("Objective checkbox state kept informational for validation/no-op objective")

# hard-ish evidence
commit_count = len([l for l in commit_log.split('\n') if l.strip()])
noop_pass_candidate = (
    allow_noop_pass
    and objective_class in {"validation-selftest", "noop-safe"}
    and test_exit == 0
    and lint_exit == 0
    and test_failed == 0
)
noop_pass_applied = False
noop_pass_basis = ""
if not fail_reasons and commit_count == 0:
    if noop_pass_candidate:
        noop_pass_applied = True
        noop_pass_basis = "allowNoopPass + clean validation signals + zero-commit objective"
    else:
        fail_reasons.append("No commits found — work may not have been done")
if not fail_reasons and not changed_files:
    if noop_pass_candidate:
        noop_pass_applied = True
        if not noop_pass_basis:
            noop_pass_basis = "allowNoopPass + clean validation signals + zero-diff objective"
    else:
        fail_reasons.append("No changed files detected")

# quality signals
if objective_file_paths:
    touched_objective_paths = sum(1 for p in objective_file_paths if any(cf.endswith(p) or p in cf for cf in changed_files))
    if touched_objective_paths == 0:
        quality_flags.append("objective_mismatch")
        warnings.append("None of the objective file paths appear in changed files")

if changed_files_count >= 8:
    quality_flags.append("broad_diff")
    warnings.append(f"Broad change scope: {changed_files_count} files changed")

if re.search(r'console\.log|debugger|TODO|FIXME', diff_content_raw, re.I):
    quality_flags.append("debug_artifacts")
    warnings.append("Debug/TODO/FIXME artifacts detected in diff")

if relevant_test_mentioned and test_passed == 0 and test_exit == 0:
    quality_flags.append("weak_test_evidence")
    warnings.append("Objective mentions tests but parsed passed count is 0")

if phase_guard['violations']:
    violation_types = {v['type'] for v in phase_guard['violations']}
    if 'forbidden' in violation_types:
        quality_flags.append('phase_guard_violation')
        fail_reasons.append('Attempt phase guard violated: forbidden path changed')
    if 'outside_allowed' in violation_types:
        quality_flags.append('attempt_scope_violation')
        fail_reasons.append('Attempt scope violation: changed file outside allowed paths')

if single_allowed_file and non_allowed_changed_files:
    quality_flags.append('exact_allowed_file_violation')
    fail_reasons.append(f"Exact allowed file violation: only {single_allowed_file} may change")
    warnings.append('Extra changed files detected outside the single allowed file')

if generated_changed_files:
    quality_flags.append('generated_artifact_violation')
    fail_reasons.append('Generated/cache artifact changed during run')
    warnings.append('Generated/cache files must not be part of retry-live output')

# Verdict
verdict = "pass" if not fail_reasons else "fail"

# Score
score = 100
if test_exit != 0: score -= 40
if lint_exit != 0: score -= 25
if commit_count == 0: score -= 30
if not changed_files: score -= 30
if objective_missing: score -= min(10, int(len(objective_missing) / max(len(objective_items),1) * 10))
if "objective_mismatch" in quality_flags: score -= 15
if "broad_diff" in quality_flags: score -= 10
if "debug_artifacts" in quality_flags: score -= 15
if "weak_test_evidence" in quality_flags: score -= 10
if "phase_guard_violation" in quality_flags: score -= 35
if "attempt_scope_violation" in quality_flags: score -= 25
if "exact_allowed_file_violation" in quality_flags: score -= 25
if "generated_artifact_violation" in quality_flags: score -= 20
score = max(0, score)

# Suggestions (basic)
suggestions = []
if test_failed > 0:
    suggestions.append(f"Fix {test_failed} failing test(s)")
if lint_exit != 0:
    suggestions.append("Fix lint/typecheck errors")
if objective_missing:
    suggestions.append(f"Complete {len(objective_missing)} remaining objective item(s)")
if "objective_mismatch" in quality_flags:
    suggestions.append("Align changed files with objective target files")
if "debug_artifacts" in quality_flags:
    suggestions.append("Remove debug/TODO/FIXME artifacts before completion")
if "exact_allowed_file_violation" in quality_flags:
    suggestions.append("Restrict the run to the exact single allowed file only")
if "generated_artifact_violation" in quality_flags:
    suggestions.append("Clean generated/cache artifacts before review and keep them out of the diff")

result = {
    "verdict": verdict,
    "score": score,
    "objectiveClass": objective_class,
    "noopPassEvaluated": allow_noop_pass,
    "noopPassAllowed": allow_noop_pass,
    "noopPassApplied": noop_pass_applied,
    "noopPassBasis": noop_pass_basis,
    "failReasons": fail_reasons,
    "suggestions": suggestions,
    "testResults": {
        "exitCode": test_exit,
        "passed": test_passed,
        "failed": test_failed,
        "skipped": test_skipped
    },
    "lintResults": {
        "exitCode": lint_exit
    },
    "objectiveCompletion": {
        "total": len(objective_items),
        "done": len(objective_done),
        "missing": [m[:80] for m in objective_missing[:10]],
        "completionPct": round(len(objective_done) / len(objective_items) * 100) if objective_items else 100
    },
    "diffStat": files_changed,
    "changedFiles": changed_files[:50],
    "changedFilesCount": changed_files_count,
    "commitCount": commit_count,
    "warnings": warnings,
    "qualityFlags": quality_flags,
    "phaseGuard": phase_guard,
    "reviewedAt": __import__('datetime').datetime.now(__import__('datetime').timezone.utc).isoformat()
}

review_path = os.path.join(attempt_dir, "review-result.json")
with open(review_path, 'w') as f:
    json.dump(result, f, indent=2)

print(json.dumps(result, indent=2))
PYEOF

# re-read verdict
VERDICT="$(python3 -c "import json;print(json.load(open('${REVIEW_JSON}')).get('verdict','unknown'))" 2>/dev/null || echo "unknown")"
SCORE="$(python3 -c "import json;print(json.load(open('${REVIEW_JSON}')).get('score',0))" 2>/dev/null || echo 0)"
FAIL_REASONS="$(python3 -c "import json;print('\n'.join(json.load(open('${REVIEW_JSON}')).get('failReasons',[])))" 2>/dev/null || echo "")"

echo "📊 Verdict: ${VERDICT} (score: ${SCORE})"

# ── Step 8: Prepare supervisor handoff ──
review_progress step-8 prepare-supervisor-handoff
HANDOFF_JSON="${ATTEMPT_DIR}/supervisor-handoff.json"

# record verdict in history first (idempotent + epoch-guarded)
VERDICT_HISTORY_PATCH_JSON="$(python3 - "$LOOP_META" "$CURRENT_ATTEMPT" "$VERDICT" "$SCORE" "$REVIEW_JSON" <<'PY'
import json, sys
loop_meta, current_attempt, verdict, score, review_json = sys.argv[1:6]
try:
    meta = json.load(open(loop_meta))
except Exception:
    meta = {}
verdict_history = meta.get('verdictHistory', [])
if not isinstance(verdict_history, list):
    verdict_history = []
entry = {'attempt': int(current_attempt), 'verdict': verdict, 'score': int(score)}
if verdict != 'pass':
    try:
        entry['reasons'] = json.load(open(review_json)).get('failReasons', [])
    except Exception:
        entry['reasons'] = []
if not any(v.get('attempt') == int(current_attempt) and v.get('verdict') == verdict and int(v.get('score', -1)) == int(score) for v in verdict_history if isinstance(v, dict)):
    verdict_history.append(entry)
print(json.dumps({'verdictHistory': verdict_history}, ensure_ascii=False))
PY
)"
state_merge_json review_verdict_history "$VERDICT_HISTORY_PATCH_JSON" \
  --expect-status reviewing \
  --expect-review-epoch "$CURRENT_REVIEW_EPOCH" \
  --noop-on-expect-mismatch >/dev/null || true

# decide recommendation for supervisor (NOT final decision)
SAME_FAILURE=false
if [[ "$CURRENT_ATTEMPT" -gt 1 ]]; then
  prev_attempt_dir="${PIPELINE_DIR}/attempt-$(( CURRENT_ATTEMPT - 1 ))"
  if [[ -f "${prev_attempt_dir}/review-result.json" ]]; then
    prev_reasons="$(python3 -c "import json;print(json.dumps(sorted(json.load(open('${prev_attempt_dir}/review-result.json')).get('failReasons',[]))))" 2>/dev/null || echo "[]")"
    curr_reasons="$(python3 -c "import json;print(json.dumps(sorted(json.load(open('${REVIEW_JSON}')).get('failReasons',[]))))" 2>/dev/null || echo "[]")"
    if [[ "$prev_reasons" == "$curr_reasons" ]]; then
      SAME_FAILURE=true
    fi
  fi
fi

RECOMMENDED_ACTION="retry"
RECOMMENDATION_BASIS="review_fail_retryable"
if [[ "$VERDICT" == "pass" ]]; then
  RECOMMENDED_ACTION="pass"
  RECOMMENDATION_BASIS="tests_lint_commits_ok"
elif [[ "$CURRENT_ATTEMPT" -ge "$MAX_RETRIES" || "$SAME_FAILURE" == "true" ]]; then
  RECOMMENDED_ACTION="escalate"
  RECOMMENDATION_BASIS="same_failure_repeat_or_max_retries"
fi

python3 -c "
import json
payload={
  'pipelineId':'${PIPELINE_ID}',
  'attempt':${CURRENT_ATTEMPT},
  'currentTeam':'${CURRENT_TEAM}',
  'reviewVerdict':'${VERDICT}',
  'score':${SCORE},
  'recommendedAction':'${RECOMMENDED_ACTION}',
  'recommendationBasis':'${RECOMMENDATION_BASIS}',
  'reviewResultPath':'${REVIEW_JSON}',
  'diffPath':'${DIFF_FILE}',
  'testResultPath':'${TEST_RESULT_FILE}',
  'lintResultPath':'${LINT_RESULT_FILE}',
  'requiresSupervisorDecision':True,
  'createdAt':'$(date -u +%Y-%m-%dT%H:%M:%SZ)'
}
with open('${HANDOFF_JSON}','w') as f: json.dump(payload,f,indent=2)
"

review_progress finalize supervisor-handoff-ready
SUPERVISOR_EPOCH_NEXT="$(python3 -c "import json;print(int(json.load(open('${LOOP_META}')).get('supervisorEpoch',0))+1)" 2>/dev/null || echo 1)"
FINAL_TRANSITION_PATCH_JSON="$(python3 - "$VERDICT" "$SCORE" "$HANDOFF_JSON" "$RECOMMENDED_ACTION" "$RECOMMENDATION_BASIS" "$SUPERVISOR_EPOCH_NEXT" <<'PY'
import json, sys
from datetime import datetime, timezone
verdict, score, handoff_json, recommended_action, recommendation_basis, supervisor_epoch_next = sys.argv[1:7]
now = datetime.now(timezone.utc)
payload = {
    'finalVerdict': verdict,
    'finalScore': int(score),
    'supervisorHandoff': handoff_json,
    'recommendedAction': recommended_action,
    'recommendedActionBasis': recommendation_basis,
    'reviewFinishedAt': now.isoformat().replace('+00:00', 'Z'),
    'reviewFinishedAtMs': int(now.timestamp() * 1000),
    'supervisorEpoch': int(supervisor_epoch_next),
    'supervisorDecision': '',
    'supervisorReviewedAt': '',
    'supervisorDecisionAt': '',
    'supervisorDecisionAtMs': None,
    'supervisorDecisionEpoch': int(supervisor_epoch_next),
    'supervisorDecisionBasis': {},
    'supervisorRunnerStartedAt': '',
    'supervisorRunnerLastAttemptAt': '',
    'supervisorRunnerCount': 0,
    'manualSupervisorNotifiedAt': '',
    'reviewLease': None,
    'reviewPhase': 'completed',
    'reviewStep': 'awaiting-supervisor-review',
}
print(json.dumps(payload, ensure_ascii=False))
PY
)"
FINAL_TRANSITION_RESULT="$(state_transition_json review_finished awaiting_supervisor_review "$FINAL_TRANSITION_PATCH_JSON" \
  --expect-status reviewing \
  --expect-review-epoch "$CURRENT_REVIEW_EPOCH" \
  --noop-on-expect-mismatch \
  --noop-on-transition-reject)"
if [[ "$(json_changed "$FINAL_TRANSITION_RESULT")" != "true" ]]; then
  echo "ℹ️ Review state already advanced; skipping stale supervisor handoff"
  exit 0
fi
record_event_once \
  "awaiting_supervisor_review_attempt_${CURRENT_ATTEMPT}_epoch_${SUPERVISOR_EPOCH_NEXT}" \
  "{\"attempt\": ${CURRENT_ATTEMPT}, \"supervisorEpoch\": ${SUPERVISOR_EPOCH_NEXT}, \"reviewEpoch\": ${CURRENT_REVIEW_EPOCH}, \"recommendedAction\": \"${RECOMMENDED_ACTION}\", \"handoff\": \"${HANDOFF_JSON}\"}" \
  --expect-status awaiting_supervisor_review \
  --expect-review-epoch "$CURRENT_REVIEW_EPOCH" \
  --expect-supervisor-epoch "$SUPERVISOR_EPOCH_NEXT" \
  --noop-on-expect-mismatch >/dev/null || true
FINAL_REVIEW_RUN_PATCH_JSON="$(python3 - "$PIPELINE_ID" "$CURRENT_ATTEMPT" "$CURRENT_REVIEW_EPOCH" "$REVIEW_STARTED_AT" "$REVIEW_STARTED_MS" "$VERDICT" "$SCORE" "$RECOMMENDED_ACTION" "$HANDOFF_JSON" "$REVIEW_JSON" "$REVIEW_HEARTBEAT_COUNT" <<'PY'
import json, sys
from datetime import datetime, timezone
pipeline_id, current_attempt, review_epoch, started_at, started_ms, verdict, score, recommended_action, handoff_json, review_json, heartbeat_count = sys.argv[1:12]
now = datetime.now(timezone.utc)
payload = {
    'pipelineId': pipeline_id,
    'attempt': int(current_attempt),
    'status': 'success',
    'reviewEpoch': int(review_epoch),
    'reviewStartedAt': started_at,
    'reviewStartedAtMs': int(started_ms),
    'handoffSentAtMs': int(now.timestamp() * 1000),
    'startedAt': started_at,
    'startedAtMs': int(started_ms),
    'completedAt': now.isoformat().replace('+00:00', 'Z'),
    'completedAtMs': int(now.timestamp() * 1000),
    'lastProgressAt': now.isoformat().replace('+00:00', 'Z'),
    'lastProgressAtMs': int(now.timestamp() * 1000),
    'heartbeatCount': int(heartbeat_count),
    'phase': 'completed',
    'step': 'awaiting-supervisor-review',
    'verdict': verdict,
    'score': int(score),
    'recommendedAction': recommended_action,
    'supervisorHandoffPath': handoff_json,
    'reviewResultPath': review_json,
}
print(json.dumps(payload, ensure_ascii=False))
PY
)"
review_state_merge_json review_completed "$FINAL_REVIEW_RUN_PATCH_JSON" \
  --expect-review-epoch "$CURRENT_REVIEW_EPOCH" \
  --noop-on-expect-mismatch >/dev/null || true
REVIEW_FINALIZED=true

echo "🧭 Supervisor handoff ready: ${HANDOFF_JSON}"
if [[ "$ALERTS" == "on" ]]; then
  bot_send "$PROGRESS_TOPIC" "🧭 *Supervisor review 필요*
Pipeline: \`${PIPELINE_ID}\`
Attempt: ${CURRENT_ATTEMPT}
Review: ${VERDICT} (${SCORE})
권고: ${RECOMMENDED_ACTION}

메인 피피가 검토 후 최종 판정해야 합니다."
fi

# install bounded supervisor runner cron (30s cadence, max 5m handled by runner)
openclaw cron rm "pipeline-supervisor-${PIPELINE_ID}" 2>/dev/null || true
openclaw cron rm "pipeline-supervisor-ping-${PIPELINE_ID}" 2>/dev/null || true
openclaw cron rm "pipeline-supervisor-runner-${PIPELINE_ID}" 2>/dev/null || true
if [[ "$SKIP_SUPERVISOR_RUNNER" != "true" ]]; then
  openclaw cron add \
    --name "pipeline-supervisor-runner-${PIPELINE_ID}" \
    --every 30s \
    --session isolated \
    --no-deliver \
    --model openai-codex/gpt-5.4 \
    --thinking minimal \
    --timeout-seconds 90 \
    --message "bash ${SCRIPT_DIR}/omx-pipeline-supervisor-runner.sh --pipeline-id ${PIPELINE_ID} --repo ${REPO}" 2>/dev/null || true
else
  echo "ℹ️ Skipping supervisor runner cron for ${PIPELINE_ID} (fixture/test mode)"
fi

# cleanup review cron + liveness watchdog + mark review done
openclaw cron rm "pipeline-review-${PIPELINE_ID}" 2>/dev/null || true
openclaw cron rm "$REVIEW_WATCHDOG_JOB" 2>/dev/null || true
date -u +%Y-%m-%dT%H:%M:%SZ > "$REVIEW_DONE_MARKER"

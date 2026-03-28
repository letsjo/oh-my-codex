#!/usr/bin/env bash
# omx-pipeline-review-watchdog.sh — Review liveness watchdog for OMX pipeline.
# Detects review queued-but-not-started, stale running reviews, stale locks,
# and allows only one redispatch before manual escalation.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
STATE_HELPER="${SCRIPT_DIR}/omx-state-update.py"
STATUS_PARSE_PY="${SCRIPT_DIR}/omx-status-parse.py"
PIPELINE_ID=""
REPO=""
REVIEW_START_GRACE_SECONDS="${OMX_PIPELINE_REVIEW_START_GRACE_SECONDS:-90}"
REVIEW_STUCK_SECONDS="${OMX_PIPELINE_REVIEW_STUCK_SECONDS:-180}"
REVIEW_LOCK_STALE_SECONDS="${OMX_PIPELINE_REVIEW_LOCK_STALE_SECONDS:-180}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --pipeline-id) PIPELINE_ID="$2"; shift 2 ;;
    --repo) REPO="$2"; shift 2 ;;
    *) shift ;;
  esac
done

[[ -n "$PIPELINE_ID" && -n "$REPO" ]] || { echo "--pipeline-id and --repo required" >&2; exit 1; }

PIPELINE_DIR="${REPO}/.omx/state/pipeline/${PIPELINE_ID}"
CONFIG="${PIPELINE_DIR}/config.json"
LOOP_META="${PIPELINE_DIR}/loop-meta.json"
WATCHDOG_JOB="pipeline-review-watchdog-${PIPELINE_ID}"
REVIEW_JOB="pipeline-review-${PIPELINE_ID}"
[[ -f "$CONFIG" && -f "$LOOP_META" ]] || exit 0

remove_watchdog() {
  openclaw cron rm "$WATCHDOG_JOB" 2>/dev/null || true
}

bot_send() {
  local topic_id="$1" text="$2"
  local BOT_TOKEN
  BOT_TOKEN=$(python3 -c "import json;print(json.load(open('${OPENCLAW_CONFIG:-$HOME/.openclaw/openclaw.json}')).get('channels',{}).get('telegram',{}).get('botToken',''))" 2>/dev/null || echo "")
  [[ -n "$BOT_TOKEN" ]] || return 0
  curl -s "https://api.telegram.org/bot${BOT_TOKEN}/sendMessage" \
    -d "chat_id=-1000000000000" \
    -d "message_thread_id=${topic_id}" \
    -d "text=${text}" \
    -d "parse_mode=Markdown" >/dev/null 2>&1 || true
}

state_merge() {
  local reason="$1" patch_json="$2"
  shift 2 || true
  python3 "$STATE_HELPER" merge \
    --file "$LOOP_META" \
    --writer pipeline-review-watchdog \
    --reason "$reason" \
    --patch-json "$patch_json" \
    "$@"
}

state_transition() {
  local reason="$1" to_status="$2"
  local patch_json='{}'
  if [[ $# -ge 3 ]]; then
    patch_json="$3"
  fi
  shift 3 || true
  python3 "$STATE_HELPER" transition \
    --file "$LOOP_META" \
    --writer pipeline-review-watchdog \
    --reason "$reason" \
    --to-status "$to_status" \
    --status-owner pipeline-review-watchdog \
    --status-reason "$reason" \
    --patch-json "$patch_json" \
    "$@"
}

review_state_merge() {
  local file="$1" reason="$2" patch_json="$3"
  shift 3 || true
  python3 "$STATE_HELPER" merge \
    --file "$file" \
    --writer pipeline-review-watchdog \
    --reason "$reason" \
    --patch-json "$patch_json" \
    --skip-transition-guard \
    "$@"
}

normalize_reason() {
  python3 "$STATUS_PARSE_PY" normalize-reason --reason "$1"
}

notify_event_once() {
  local event_key="$1" text="$2"
  local event_result should_send
  event_result="$(python3 "$STATE_HELPER" event-once \
    --file "$LOOP_META" \
    --writer pipeline-review-watchdog \
    --reason "notify_${event_key}" \
    --event-key "$event_key" \
    --event-payload-json '{}' \
    --noop-on-expect-mismatch 2>/dev/null || true)"
  should_send="$(EVENT_RESULT="$event_result" python3 - <<'PY'
import json, os
raw = os.environ.get('EVENT_RESULT', '').strip() or '{}'
try:
    data = json.loads(raw)
except Exception:
    print('false')
    raise SystemExit
print('true' if data.get('changed') else 'false')
PY
)"
  if [[ "$should_send" == "true" ]]; then
    bot_send "$PROGRESS_TOPIC" "$text"
  fi
}

json_field() {
  local field="$1"
  python3 -c "import json,sys; print(json.load(sys.stdin).get('${field}',''))"
}

PROGRESS_TOPIC="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('progressTopic','454'))" 2>/dev/null || echo 454)"
REVIEW_MODEL="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('reviewModel','openai-codex/gpt-5.4'))" 2>/dev/null || echo 'openai-codex/gpt-5.4')"
REVIEW_THINKING="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('reviewThinking','xhigh'))" 2>/dev/null || echo xhigh)"
ALERTS="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('alerts','on'))" 2>/dev/null || echo on)"

SUMMARY_JSON="$(python3 - "$LOOP_META" "$PIPELINE_DIR" "$REVIEW_START_GRACE_SECONDS" "$REVIEW_STUCK_SECONDS" "$REVIEW_LOCK_STALE_SECONDS" <<'PY'
import json
import pathlib
import sys
import time

loop_meta_path = pathlib.Path(sys.argv[1])
pipeline_dir = pathlib.Path(sys.argv[2])
start_grace_ms = int(sys.argv[3]) * 1000
stuck_ms = int(sys.argv[4]) * 1000
lock_stale_ms = int(sys.argv[5]) * 1000
now_ms = int(time.time() * 1000)

meta = json.loads(loop_meta_path.read_text())
current_attempt = int(meta.get('currentAttempt') or 1)
status = str(meta.get('status') or 'unknown')
review_epoch = int(meta.get('reviewEpoch') or 0)
review_redispatch_count = int(meta.get('reviewRedispatchCount') or 0)
review_queued_at_ms = int(meta.get('reviewQueuedAtMs') or 0)
review_expected_by_ms = int(meta.get('reviewExpectedByMs') or 0)
review_started_epoch = meta.get('reviewStartedEpoch')
review_last_progress_at_ms = int(meta.get('reviewLastProgressAtMs') or 0)
review_heartbeat_count = int(meta.get('reviewHeartbeatCount') or 0)
review_phase = meta.get('reviewPhase')
review_step = meta.get('reviewStep')
attempt_dir = pipeline_dir / f'attempt-{current_attempt}'
review_run_path = attempt_dir / 'review-run.json'
review_lock_dir = attempt_dir / 'review.lock'
review_run = {}
if review_run_path.exists():
    try:
        review_run = json.loads(review_run_path.read_text())
    except Exception:
        review_run = {}
run_status = str(review_run.get('status') or '')
run_epoch = int(review_run.get('reviewEpoch') or 0)
run_started_at_ms = int(review_run.get('startedAtMs') or review_run.get('reviewStartedAtMs') or 0)
run_last_progress_at_ms = int(review_run.get('lastProgressAtMs') or 0)
run_heartbeat_count = int(review_run.get('heartbeatCount') or 0)
run_matches = bool(review_epoch and run_epoch == review_epoch)
started = bool((run_matches and run_started_at_ms > 0) or (review_started_epoch == review_epoch and review_epoch > 0))
last_progress_at_ms = 0
for value in (run_last_progress_at_ms, review_last_progress_at_ms, run_started_at_ms):
    if isinstance(value, int) and value > 0:
        last_progress_at_ms = max(last_progress_at_ms, value)
healthy_running = bool(run_matches and run_status == 'running' and last_progress_at_ms > 0 and now_ms - last_progress_at_ms <= stuck_ms)
stuck_running = bool(run_matches and run_status == 'running' and last_progress_at_ms > 0 and now_ms - last_progress_at_ms > stuck_ms)
failed_running = bool(run_matches and run_status == 'failed')
not_started = bool(status == 'reviewing' and review_expected_by_ms > 0 and now_ms > review_expected_by_ms and not started)
lock_exists = review_lock_dir.exists()
lock_owner = {}
lock_started_at_ms = 0
lock_age_ms = 0
lock_stale = False
owner_path = review_lock_dir / 'owner.json'
if owner_path.exists():
    try:
        lock_owner = json.loads(owner_path.read_text())
    except Exception:
        lock_owner = {}
lock_started_at_ms = int(lock_owner.get('startedAtMs') or 0)
if lock_exists:
    if lock_started_at_ms > 0:
        lock_age_ms = now_ms - lock_started_at_ms
    else:
        try:
            lock_age_ms = now_ms - int(owner_path.stat().st_mtime * 1000)
        except Exception:
            lock_age_ms = 0
    if lock_age_ms >= lock_stale_ms and not healthy_running:
        lock_stale = True
print(json.dumps({
    'nowMs': now_ms,
    'status': status,
    'currentAttempt': current_attempt,
    'reviewEpoch': review_epoch,
    'reviewRedispatchCount': review_redispatch_count,
    'reviewQueuedAtMs': review_queued_at_ms,
    'reviewExpectedByMs': review_expected_by_ms,
    'reviewStartedEpoch': review_started_epoch,
    'reviewLastProgressAtMs': review_last_progress_at_ms,
    'reviewHeartbeatCount': review_heartbeat_count,
    'reviewPhase': review_phase,
    'reviewStep': review_step,
    'attemptDir': str(attempt_dir),
    'reviewRunFile': str(review_run_path),
    'reviewLockDir': str(review_lock_dir),
    'reviewLockOwnerFile': str(owner_path),
    'runStatus': run_status,
    'runEpoch': run_epoch,
    'runStartedAtMs': run_started_at_ms,
    'runLastProgressAtMs': run_last_progress_at_ms,
    'runHeartbeatCount': run_heartbeat_count,
    'runMatchesCurrentEpoch': run_matches,
    'started': started,
    'healthyRunning': healthy_running,
    'stuckRunning': stuck_running,
    'failedRunning': failed_running,
    'notStarted': not_started,
    'lockExists': lock_exists,
    'lockStartedAtMs': lock_started_at_ms,
    'lockAgeMs': lock_age_ms,
    'lockStale': lock_stale,
}))
PY
)"

STATUS="$(printf '%s' "$SUMMARY_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("status",""))')"
if [[ "$STATUS" != "reviewing" ]]; then
  remove_watchdog
  exit 0
fi

RUN_STATUS="$(printf '%s' "$SUMMARY_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("runStatus",""))')"
CURRENT_ATTEMPT="$(printf '%s' "$SUMMARY_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("currentAttempt",1))')"
CURRENT_REVIEW_EPOCH="$(printf '%s' "$SUMMARY_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("reviewEpoch",0))')"
CURRENT_REDISPATCH_COUNT="$(printf '%s' "$SUMMARY_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("reviewRedispatchCount",0))')"
ATTEMPT_DIR="$(printf '%s' "$SUMMARY_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("attemptDir",""))')"
REVIEW_RUN_FILE="$(printf '%s' "$SUMMARY_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("reviewRunFile",""))')"
REVIEW_LOCK_DIR="$(printf '%s' "$SUMMARY_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("reviewLockDir",""))')"
REVIEW_LOCK_OWNER_FILE="$(printf '%s' "$SUMMARY_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("reviewLockOwnerFile",""))')"
LOCK_STALE="$(printf '%s' "$SUMMARY_JSON" | python3 -c 'import json,sys; print("true" if json.load(sys.stdin).get("lockStale") else "false")')"
NOT_STARTED="$(printf '%s' "$SUMMARY_JSON" | python3 -c 'import json,sys; print("true" if json.load(sys.stdin).get("notStarted") else "false")')"
STUCK_RUNNING="$(printf '%s' "$SUMMARY_JSON" | python3 -c 'import json,sys; print("true" if json.load(sys.stdin).get("stuckRunning") else "false")')"
FAILED_RUNNING="$(printf '%s' "$SUMMARY_JSON" | python3 -c 'import json,sys; print("true" if json.load(sys.stdin).get("failedRunning") else "false")')"
HEALTHY_RUNNING="$(printf '%s' "$SUMMARY_JSON" | python3 -c 'import json,sys; print("true" if json.load(sys.stdin).get("healthyRunning") else "false")')"
RUN_MATCHES_CURRENT="$(printf '%s' "$SUMMARY_JSON" | python3 -c 'import json,sys; print("true" if json.load(sys.stdin).get("runMatchesCurrentEpoch") else "false")')"
RUN_COMPLETE_CURRENT="false"
if [[ "$RUN_STATUS" == "success" && "$RUN_MATCHES_CURRENT" == "true" ]]; then
  RUN_COMPLETE_CURRENT="true"
fi

if [[ "$RUN_COMPLETE_CURRENT" == "true" ]]; then
  remove_watchdog
  exit 0
fi

if [[ "$HEALTHY_RUNNING" == "true" ]]; then
  exit 0
fi

RECOVERED_STALE_LOCK="false"
if [[ "$LOCK_STALE" == "true" ]]; then
  rm -f "$REVIEW_LOCK_OWNER_FILE" 2>/dev/null || true
  rmdir "$REVIEW_LOCK_DIR" 2>/dev/null || true
  RECOVERED_STALE_LOCK="true"
fi

FAIL_REASON=""
if [[ "$RECOVERED_STALE_LOCK" == "true" ]]; then
  FAIL_REASON="$(normalize_reason review_stale_lock)"
elif [[ "$NOT_STARTED" == "true" ]]; then
  FAIL_REASON="$(normalize_reason review_not_started)"
elif [[ "$STUCK_RUNNING" == "true" || "$FAILED_RUNNING" == "true" ]]; then
  FAIL_REASON="$(normalize_reason review_stuck)"
fi

[[ -n "$FAIL_REASON" ]] || exit 0

schedule_review_dispatch() {
  local review_cmd="bash ${SCRIPT_DIR}/omx-pipeline-review.sh --pipeline-id ${PIPELINE_ID} --repo ${REPO}"
  local review_at
  review_at="$(date -v+10S +%Y-%m-%dT%H:%M:%S%z 2>/dev/null || date -d '+10 seconds' +%Y-%m-%dT%H:%M:%S%z 2>/dev/null)"
  openclaw cron rm "$REVIEW_JOB" 2>/dev/null || true
  local cron_ok=false
  openclaw cron add \
    --name "$REVIEW_JOB" \
    --at "$review_at" \
    --session isolated \
    --no-deliver \
    --model "$REVIEW_MODEL" \
    --thinking "$REVIEW_THINKING" \
    --timeout-seconds 600 \
    --delete-after-run \
    --message "$review_cmd" 2>/dev/null && cron_ok=true
  if [[ "$cron_ok" != "true" ]]; then
    bash "${SCRIPT_DIR}/omx-pipeline-review.sh" --pipeline-id "$PIPELINE_ID" --repo "$REPO" &
  fi
}

if [[ "$CURRENT_REDISPATCH_COUNT" -ge 1 ]]; then
  ESCALATE_PATCH="$(python3 - "$FAIL_REASON" <<'PY'
import json, sys
from datetime import datetime, timezone
reason = sys.argv[1]
now = datetime.now(timezone.utc)
now_iso = now.isoformat().replace('+00:00', 'Z')
now_ms = int(now.timestamp() * 1000)
payload = {
    'blockReason': 'review_redispatch_budget_exhausted',
    'manualReviewRequired': True,
    'manualReviewReason': reason,
    'reviewFailureReason': reason,
    'reviewRedispatchBudgetExhaustedAt': now_iso,
    'reviewRedispatchBudgetExhaustedAtMs': now_ms,
    'reviewPhase': 'manual-required',
    'reviewStep': 'redispatch-budget-exhausted',
    'reviewLease': None,
}
print(json.dumps(payload, ensure_ascii=False))
PY
)"
  TRANSITION_RESULT="$(state_transition "review_redispatch_budget_exhausted" blocked "$ESCALATE_PATCH" \
    --expect-status reviewing \
    --expect-review-epoch "$CURRENT_REVIEW_EPOCH" \
    --noop-on-expect-mismatch \
    --noop-on-transition-reject 2>/dev/null || true)"
  CHANGED="$(TRANSITION_RESULT="$TRANSITION_RESULT" python3 - <<'PY'
import json, os
raw = os.environ.get('TRANSITION_RESULT', '').strip() or '{}'
try:
    data = json.loads(raw)
except Exception:
    print('false')
    raise SystemExit
print('true' if data.get('changed') else 'false')
PY
)"
  if [[ "$CHANGED" == "true" ]]; then
    MANUAL_REVIEW_PATCH="$(python3 - "$CURRENT_REVIEW_EPOCH" "$FAIL_REASON" <<'PY'
import json, sys
from datetime import datetime, timezone
review_epoch = int(sys.argv[1])
reason = sys.argv[2]
now = datetime.now(timezone.utc)
payload = {
    'status': 'manual-required',
    'reviewEpoch': review_epoch,
    'phase': 'manual-required',
    'step': 'redispatch-budget-exhausted',
    'lastProgressAtMs': int(now.timestamp() * 1000),
    'lastProgressAt': now.isoformat().replace('+00:00', 'Z'),
    'failureReason': reason,
}
print(json.dumps(payload, ensure_ascii=False))
PY
)"
    review_state_merge "$REVIEW_RUN_FILE" manual_review_required "$MANUAL_REVIEW_PATCH" \
      --expect-review-epoch "$CURRENT_REVIEW_EPOCH" \
      --noop-on-expect-mismatch >/dev/null || true
    openclaw cron rm "$REVIEW_JOB" 2>/dev/null || true
    remove_watchdog
    if [[ "$ALERTS" == "on" ]]; then
      notify_event_once "review_manual_required_attempt_${CURRENT_ATTEMPT}" "⚠️ *Pipeline review 수동 개입 필요*\nPipeline: \`${PIPELINE_ID}\`\nAttempt: ${CURRENT_ATTEMPT}\n원인: ${FAIL_REASON}\n상태: redispatch budget exhausted → blocked\n\nRun: \`bash ${SCRIPT_DIR}/omx-pipeline-review.sh --pipeline-id ${PIPELINE_ID} --repo ${REPO}\`"
    fi
  fi
  exit 0
fi

NOW_MS="$(printf '%s' "$SUMMARY_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("nowMs",0))')"
NEXT_REVIEW_EPOCH=$(( CURRENT_REVIEW_EPOCH + 1 ))
REDISPATCH_COUNT=$(( CURRENT_REDISPATCH_COUNT + 1 ))
REDISPATCH_PATCH="$(python3 - "$NOW_MS" "$NEXT_REVIEW_EPOCH" "$REDISPATCH_COUNT" "$FAIL_REASON" "$REVIEW_START_GRACE_SECONDS" <<'PY'
import json, sys
from datetime import datetime, timezone
now_ms = int(sys.argv[1])
next_epoch = int(sys.argv[2])
redispatch_count = int(sys.argv[3])
reason = sys.argv[4]
start_grace_seconds = int(sys.argv[5])
now = datetime.fromtimestamp(now_ms / 1000, tz=timezone.utc)
expected_by_ms = now_ms + start_grace_seconds * 1000
payload = {
    'reviewEpoch': next_epoch,
    'reviewQueuedAtMs': now_ms,
    'reviewQueuedAt': now.isoformat().replace('+00:00', 'Z'),
    'reviewExpectedByMs': expected_by_ms,
    'reviewExpectedBy': datetime.fromtimestamp(expected_by_ms / 1000, tz=timezone.utc).isoformat().replace('+00:00', 'Z'),
    'reviewStartedAtMs': None,
    'reviewStartedAt': None,
    'reviewStartedEpoch': None,
    'reviewLastProgressAtMs': None,
    'reviewLastProgressAt': None,
    'reviewLastProgressEpoch': None,
    'reviewHeartbeatCount': 0,
    'reviewPhase': 'queued',
    'reviewStep': 'redispatch',
    'reviewRedispatchCount': redispatch_count,
    'reviewLastRedispatchReason': reason,
    'reviewLastRedispatchedAtMs': now_ms,
    'reviewLastRedispatchedAt': now.isoformat().replace('+00:00', 'Z'),
    'reviewFailureReason': reason,
    'reviewLease': {
        'status': 'queued',
        'owner': 'pipeline-review-watchdog',
        'reviewEpoch': next_epoch,
        'queuedAtMs': now_ms,
        'queuedAt': now.isoformat().replace('+00:00', 'Z'),
        'redispatchCount': redispatch_count,
    },
    'statusOwner': 'pipeline-review-watchdog',
    'statusReason': f'review_watchdog_{reason}',
}
if reason == 'review_stale_lock':
    payload['reviewStaleLockRecoveredAtMs'] = now_ms
    payload['reviewStaleLockRecoveredAt'] = now.isoformat().replace('+00:00', 'Z')
print(json.dumps(payload, ensure_ascii=False))
PY
)"
REDISPATCH_RESULT="$(state_merge "review_watchdog_${FAIL_REASON}" "$REDISPATCH_PATCH" \
  --expect-status reviewing \
  --expect-review-epoch "$CURRENT_REVIEW_EPOCH" \
  --noop-on-expect-mismatch 2>/dev/null || true)"
REDISPATCH_CHANGED="$(REDISPATCH_RESULT="$REDISPATCH_RESULT" python3 - <<'PY'
import json, os
raw = os.environ.get('REDISPATCH_RESULT', '').strip() or '{}'
try:
    data = json.loads(raw)
except Exception:
    print('false')
    raise SystemExit
print('true' if data.get('changed') else 'false')
PY
)"
if [[ "$REDISPATCH_CHANGED" != "true" ]]; then
  exit 0
fi

REVIEW_RUN_PATCH="$(python3 - "$PIPELINE_ID" "$NOW_MS" "$NEXT_REVIEW_EPOCH" "$REDISPATCH_COUNT" "$FAIL_REASON" "$CURRENT_ATTEMPT" <<'PY'
import json, sys
from datetime import datetime, timezone
pipeline_id = sys.argv[1]
now_ms = int(sys.argv[2])
next_epoch = int(sys.argv[3])
redispatch_count = int(sys.argv[4])
reason = sys.argv[5]
attempt = int(sys.argv[6])
now = datetime.fromtimestamp(now_ms / 1000, tz=timezone.utc)
payload = {
    'pipelineId': pipeline_id,
    'attempt': attempt,
    'status': 'queued',
    'reviewEpoch': next_epoch,
    'reviewQueuedAtMs': now_ms,
    'reviewQueuedAt': now.isoformat().replace('+00:00', 'Z'),
    'reviewStartedAtMs': None,
    'reviewStartedAt': None,
    'handoffSentAtMs': None,
    'lastProgressAtMs': None,
    'lastProgressAt': None,
    'heartbeatCount': 0,
    'phase': 'queued',
    'step': 'redispatch',
    'redispatchCount': redispatch_count,
    'lastRedispatchReason': reason,
    'lastRedispatchAtMs': now_ms,
    'lastRedispatchAt': now.isoformat().replace('+00:00', 'Z'),
    'failureReason': reason,
}
print(json.dumps(payload, ensure_ascii=False))
PY
)"
review_state_merge "$REVIEW_RUN_FILE" review_redispatch "$REVIEW_RUN_PATCH" >/dev/null || true
schedule_review_dispatch
if [[ "$ALERTS" == "on" ]]; then
  notify_event_once "review_redispatch_attempt_${CURRENT_ATTEMPT}_${REDISPATCH_COUNT}" "🔁 *Pipeline review 재시도*\nPipeline: \`${PIPELINE_ID}\`\nAttempt: ${CURRENT_ATTEMPT}\n원인: ${FAIL_REASON}\nredispatch: ${REDISPATCH_COUNT}/1"
fi

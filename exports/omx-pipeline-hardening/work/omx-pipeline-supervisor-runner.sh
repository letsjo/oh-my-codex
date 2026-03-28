#!/usr/bin/env bash
# omx-pipeline-supervisor-runner.sh
# Repeatedly attempts supervisor review for a bounded time window.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
STATE_HELPER="${SCRIPT_DIR}/omx-state-update.py"
PIPELINE_MAIN_SCRIPT="${OMX_PIPELINE_MAIN_SCRIPT:-${OMX_WORKSPACE_ROOT:-$HOME/.openclaw/workspace}/work/omx-pipeline.sh}"
PIPELINE_ID=""
REPO=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --pipeline-id) PIPELINE_ID="$2"; shift 2;;
    --repo) REPO="$2"; shift 2;;
    *) shift;;
  esac
done

[[ -n "$PIPELINE_ID" && -n "$REPO" ]] || { echo "--pipeline-id and --repo required" >&2; exit 1; }

PIPELINE_DIR="${REPO}/.omx/state/pipeline/${PIPELINE_ID}"
CONFIG="${PIPELINE_DIR}/config.json"
LOOP_META="${PIPELINE_DIR}/loop-meta.json"
RUNNER_JOB="pipeline-supervisor-runner-${PIPELINE_ID}"
RUNNER_LOCK_DIR="${PIPELINE_DIR}/supervisor-runner.lock"
[[ -f "$CONFIG" && -f "$LOOP_META" ]] || exit 0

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
    --writer supervisor-runner \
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
    --writer supervisor-runner \
    --reason "$reason" \
    --to-status "$to_status" \
    --status-owner supervisor-runner \
    --status-reason "$reason" \
    --patch-json "$patch_json" \
    "$@"
}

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

write_runner_lock_owner() {
  python3 - "$RUNNER_LOCK_DIR/owner.json" <<'PY'
import json, os, socket, sys, time
from datetime import datetime, timezone
path = sys.argv[1]
now = datetime.now(timezone.utc)
payload = {
    'writer': 'supervisor-runner',
    'pid': os.getpid(),
    'host': socket.gethostname(),
    'reason': 'runner-loop-lock',
    'startedAtMs': int(time.time() * 1000),
    'startedAt': now.isoformat().replace('+00:00', 'Z'),
}
with open(path, 'w') as f:
    json.dump(payload, f, indent=2)
PY
}

cleanup_runner_lock() {
  rm -f "$RUNNER_LOCK_DIR/owner.json" 2>/dev/null || true
  rmdir "$RUNNER_LOCK_DIR" 2>/dev/null || true
}

notify_event_once() {
  local event_key="$1" text="$2"
  local event_result should_send
  event_result="$(python3 "$STATE_HELPER" event-once \
    --file "$LOOP_META" \
    --writer supervisor-runner \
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

PROGRESS_TOPIC="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('progressTopic','454'))" 2>/dev/null || echo 454)"
SUPERVISOR_MODE="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('supervisorMode','hybrid'))" 2>/dev/null || echo hybrid)"
IFS='|' read -r STATUS SUPERVISOR_DECISION MANUAL_REQUIRED CURRENT_ATTEMPT CURRENT_SUPERVISOR_EPOCH <<< "$(python3 - <<PY
import json
m=json.load(open('${LOOP_META}'))
b=m.get('supervisorDecisionBasis',{})
parts = [
    str(m.get('status','unknown')),
    str(m.get('supervisorDecision','')),
    'true' if b.get('manualReviewRequired') else 'false',
    str(int(m.get('currentAttempt',1) or 1)),
    str(int(m.get('supervisorEpoch',0) or 0)),
]
print('|'.join(parts))
PY
)"

if [[ -n "$SUPERVISOR_DECISION" || "$STATUS" =~ ^(completed|escalated|completed-awaiting-report|escalated-awaiting-report|reported|aborted|timeout|retrying|awaiting_supervisor_review_timeout)$ ]]; then
  openclaw cron rm "$RUNNER_JOB" 2>/dev/null || true
  exit 0
fi

if ! mkdir "$RUNNER_LOCK_DIR" 2>/dev/null; then
  duplicate_blocked_next="$(python3 - "$LOOP_META" <<'PY'
import json, sys
try:
    meta = json.load(open(sys.argv[1]))
except Exception:
    meta = {}
print(int(meta.get('supervisorRunnerDuplicateBlocked') or 0) + 1)
PY
)"
  state_merge "supervisor_runner_duplicate_blocked" "{\"supervisorRunnerDuplicateBlocked\": ${duplicate_blocked_next}}" \
    --expect-status 'awaiting_supervisor_review' \
    --expect-supervisor-epoch "$CURRENT_SUPERVISOR_EPOCH" \
    --noop-on-expect-mismatch >/dev/null || true
  exit 0
fi
write_runner_lock_owner
trap cleanup_runner_lock EXIT

read -r ELAPSED_SECONDS RUN_COUNT FIRST_RUN <<EOF
$(python3 - <<PY
import json
from datetime import datetime, timezone
p='${LOOP_META}'
m=json.load(open(p))
started=m.get('supervisorRunnerStartedAt')
count=int(m.get('supervisorRunnerCount',0))
if not started:
    print(0, count, 1)
else:
    start=datetime.fromisoformat(started.replace('Z','+00:00'))
    now=datetime.now(timezone.utc)
    print(int((now-start).total_seconds()), count, 0)
PY
)
EOF

RUNNER_PATCH_JSON="$(FIRST_RUN="$FIRST_RUN" python3 - <<'PY'
import json, os
from datetime import datetime, timezone
now = datetime.now(timezone.utc).isoformat()
patch = {
    'supervisorRunnerCount': None,
    'supervisorRunnerLastAttemptAt': now,
}
if os.environ.get('FIRST_RUN') == '1':
    patch['supervisorRunnerStartedAt'] = now
print(json.dumps(patch))
PY
)"
RUNNER_COUNT_NEXT=$((RUN_COUNT + 1))
RUNNER_PATCH_JSON="$(RUNNER_PATCH_JSON="$RUNNER_PATCH_JSON" RUNNER_COUNT_NEXT="$RUNNER_COUNT_NEXT" python3 - <<'PY'
import json, os
patch = json.loads(os.environ['RUNNER_PATCH_JSON'])
patch['supervisorRunnerCount'] = int(os.environ['RUNNER_COUNT_NEXT'])
print(json.dumps(patch))
PY
)"
state_merge "supervisor_runner_tick" "$RUNNER_PATCH_JSON" \
  --expect-status 'awaiting_supervisor_review' \
  --expect-supervisor-epoch "$CURRENT_SUPERVISOR_EPOCH" \
  --noop-on-expect-mismatch >/dev/null || true

if [[ "$ELAPSED_SECONDS" -ge 300 ]]; then
  state_transition "supervisor_runner_timeout" awaiting_supervisor_review_timeout "{\"supervisorRunnerExpiredAt\": \"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"}" \
    --expect-status 'awaiting_supervisor_review' \
    --expect-supervisor-epoch "$CURRENT_SUPERVISOR_EPOCH" \
    --noop-on-expect-mismatch \
    --noop-on-transition-reject >/dev/null || true
  notify_event_once "awaiting_supervisor_review_timeout_attempt_${CURRENT_ATTEMPT}_epoch_${CURRENT_SUPERVISOR_EPOCH}" "⏰ *Supervisor review timeout*\nPipeline: \`${PIPELINE_ID}\`\n5분 동안 supervisor review가 완료되지 않아 runner를 중단합니다."
  openclaw cron rm "$RUNNER_JOB" 2>/dev/null || true
  exit 0
fi

CMD="bash ${PIPELINE_MAIN_SCRIPT} supervisor-review --pipeline ${PIPELINE_ID} --repo ${REPO} --decision auto"

if [[ "$SUPERVISOR_MODE" == "manual" || "$MANUAL_REQUIRED" == "true" ]]; then
  SHOULD_NOTIFY="$(python3 - "$LOOP_META" <<'PY'
import json, sys
from pathlib import Path
loop_meta = Path(sys.argv[1])
try:
    data = json.load(loop_meta.open())
except Exception:
    print('false')
    raise SystemExit
print('false' if data.get('manualSupervisorNotifiedAt') else 'true')
PY
)"
  if [[ "$SHOULD_NOTIFY" == "true" ]]; then
    state_merge "manual_supervisor_notified" "{\"manualSupervisorNotifiedAt\": \"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"}" \
      --expect-status 'awaiting_supervisor_review' \
      --expect-supervisor-epoch "$CURRENT_SUPERVISOR_EPOCH" \
      --noop-on-expect-mismatch >/dev/null || true
  fi
  if [[ "$SHOULD_NOTIFY" == "true" ]]; then
    notify_event_once "awaiting_supervisor_review_manual_attempt_${CURRENT_ATTEMPT}_epoch_${CURRENT_SUPERVISOR_EPOCH}" "🧭 *Manual supervisor review required*\nPipeline: \`${PIPELINE_ID}\`\nMode: ${SUPERVISOR_MODE}\n\nRun one of:\n\`${CMD}\`\n\`bash ${PIPELINE_MAIN_SCRIPT} supervisor-review --pipeline ${PIPELINE_ID} --repo ${REPO} --decision pass\`\n\`bash ${PIPELINE_MAIN_SCRIPT} supervisor-review --pipeline ${PIPELINE_ID} --repo ${REPO} --decision retry\`\n\`bash ${PIPELINE_MAIN_SCRIPT} supervisor-review --pipeline ${PIPELINE_ID} --repo ${REPO} --decision escalate\`"
  fi
  exit 0
fi

if bash "$PIPELINE_MAIN_SCRIPT" supervisor-review --pipeline "${PIPELINE_ID}" --repo "${REPO}" --decision auto >/tmp/omx-supervisor-runner-${PIPELINE_ID}.log 2>&1; then
  openclaw cron rm "$RUNNER_JOB" 2>/dev/null || true
  decision_after="$(state_get_field supervisorDecision)"
  if [[ -n "$decision_after" ]]; then
    notify_event_once "supervisor_decision_notice_${decision_after}_attempt_${CURRENT_ATTEMPT}_epoch_${CURRENT_SUPERVISOR_EPOCH}" "🧭 *Supervisor review 완료*\nPipeline: \`${PIPELINE_ID}\`\n결정: ${decision_after}\n\n이 메시지는 supervisor 판정 완료 알림입니다. **최종 종료 메시지는 이어지는 OMX Pipeline 최종 보고**를 확인하세요."
  fi
else
  notify_event_once "supervisor_decision_retry_notice_attempt_${CURRENT_ATTEMPT}_epoch_${CURRENT_SUPERVISOR_EPOCH}" "🧭 *Supervisor review 재시도 중*\nPipeline: \`${PIPELINE_ID}\`\nAttempt: $((RUN_COUNT+1))\n\nRun: \`${CMD}\`"
fi

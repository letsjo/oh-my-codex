#!/usr/bin/env bash
# omx-pipeline-monitor.sh — Pipeline progress monitor (runs as isolated cron)
# Called by cron every N minutes. Reports progress, detects completion,
# chains to review phase when done.
#
# Usage: bash work/omx-pipeline-monitor.sh --pipeline-id <id> --repo <path>
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
STATE_HELPER="${SCRIPT_DIR}/omx-state-update.py"
STATUS_PARSE_PY="${SCRIPT_DIR}/omx-status-parse.py"

# ── error trap ──
_monitor_error_handler() {
  local exit_code=$? line_no=${1:-unknown}
  local BOT_TOKEN
  BOT_TOKEN=$(python3 -c "import json;print(json.load(open('${OPENCLAW_CONFIG:-$HOME/.openclaw/openclaw.json}')).get('channels',{}).get('telegram',{}).get('botToken',''))" 2>/dev/null || echo "")
  if [[ -n "$BOT_TOKEN" ]]; then
    curl -s "https://api.telegram.org/bot${BOT_TOKEN}/sendMessage" \
      -d "chat_id=-1000000000000" -d "message_thread_id=454" \
      -d "text=❌ Pipeline Monitor 에러 (line ${line_no}, exit ${exit_code})" >/dev/null 2>&1 || true
  fi
}
trap '_monitor_error_handler ${LINENO}' ERR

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

if [[ ! -f "${PIPELINE_DIR}/config.json" ]]; then
  echo "❌ Pipeline not found: ${PIPELINE_ID}" >&2; exit 1
fi

# ── load config ──
CONFIG="${PIPELINE_DIR}/config.json"
LOOP_META="${PIPELINE_DIR}/loop-meta.json"

ALERTS="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('alerts','on'))")"
PROGRESS_TOPIC="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('progressTopic','454'))")"
REPORT_TOPIC="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('reportTopic','454'))")"
REPORT_TO="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('reportTo','alarm'))")"
TIMEOUT_MINUTES="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('timeoutMinutes',60))")"
REVIEW_MODEL="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('reviewModel','openai-codex/gpt-5.4'))")"
REVIEW_THINKING="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('reviewThinking','xhigh'))")"
OBJECTIVE_FILE="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('objectiveFile',''))")"
REFERENCE_DOCS="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('referenceDocs',''))")"
MAX_RETRIES="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('maxRetries',2))")"

CURRENT_ATTEMPT="$(python3 -c "import json;print(json.load(open('${LOOP_META}')).get('currentAttempt',1))")"
CURRENT_STATUS="$(python3 -c "import json;print(json.load(open('${LOOP_META}')).get('status','unknown'))")"
CURRENT_TEAM="$(python3 -c "import json;print(json.load(open('${LOOP_META}')).get('currentTeam',''))")"

ATTEMPT_DIR="${PIPELINE_DIR}/attempt-${CURRENT_ATTEMPT}"

# ── helpers ──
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

monitor_state_py() {
  python3 "${SCRIPT_DIR}/omx-pipeline-monitor-state.py" "$@"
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

state_merge() {
  local reason="$1" patch_json="$2"
  python3 "$STATE_HELPER" merge \
    --file "$LOOP_META" \
    --writer pipeline-monitor \
    --reason "$reason" \
    --patch-json "$patch_json"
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
    --writer pipeline-monitor \
    --reason "$reason" \
    --to-status "$to_status" \
    --status-owner pipeline-monitor \
    --status-reason "$reason" \
    --patch-json "$patch_json" \
    "$@"
}

# ── check timeout ──
check_timeout() {
  local timeout_at current_status final_status
  timeout_at="$(python3 -c "import json; d=json.load(open('${LOOP_META}')); print(d.get('timeoutAt',''))")"
  current_status="$(python3 -c "import json; d=json.load(open('${LOOP_META}')); print(d.get('status',''))")"
  final_status="$(python3 -c "import json; d=json.load(open('${LOOP_META}')); print(d.get('finalStatus',''))")"
  if [[ "$current_status" =~ ^(aborted|reported|completed|escalated|completed-awaiting-report|escalated-awaiting-report|failed|timeout)$ ]]; then
    return 0
  fi
  if [[ "$final_status" =~ ^(completed|escalated|reported|failed|aborted)$ ]]; then
    return 0
  fi
  if [[ -n "$timeout_at" ]]; then
    local now_epoch timeout_epoch
    now_epoch="$(date +%s)"
    timeout_epoch="$(python3 -c "from datetime import datetime;print(int(datetime.fromisoformat('${timeout_at}'.replace('Z','+00:00')).timestamp()))" 2>/dev/null || echo 0)"
    if [[ "$timeout_epoch" -gt 0 && "$now_epoch" -ge "$timeout_epoch" ]]; then
      # timeout!
      state_transition "timeout_elapsed" timeout '{}' \
        --expect-status 'launching,monitoring,blocked,reviewing,awaiting_supervisor_review,retrying,retry_launching,retry_launch_pending_detection' \
        --noop-on-expect-mismatch \
        --noop-on-transition-reject >/dev/null
      if [[ "$ALERTS" == "on" ]]; then
        bot_send "$PROGRESS_TOPIC" "⏰ *Pipeline 타임아웃*
Pipeline: \`${PIPELINE_ID}\`
경과: ${TIMEOUT_MINUTES}분 초과
시도: ${CURRENT_ATTEMPT}/${MAX_RETRIES}

주인님 확인이 필요합니다."
      fi
      # remove self cron
      openclaw cron rm "pipeline-monitor-${PIPELINE_ID}" 2>/dev/null || true
      exit 0
    fi
  fi
}

# ── collect team status ──
collect_status() {
  local status_text=""
  local status_rc=0

  if [[ -n "$CURRENT_TEAM" ]]; then
    set +e
    status_text="$(cd "$REPO" && omx team status "$CURRENT_TEAM" 2>&1)"
    status_rc=$?
    set -e
  fi

  local normalized_status
  normalized_status="$(printf '%s' "$status_text" | python3 "$STATUS_PARSE_PY" parse-team-status --status-rc "$status_rc" 2>/dev/null || echo '{"status":"parse_error","reason_codes":["parse_error"]}')"
  local parsed_status primary_reason
  parsed_status="$(echo "$normalized_status" | python3 -c "import json,sys;print(json.load(sys.stdin).get('status','unknown'))" 2>/dev/null || echo "unknown")"
  primary_reason="$(echo "$normalized_status" | python3 -c "import json,sys;print(json.load(sys.stdin).get('primary_reason') or '')" 2>/dev/null || echo "")"

  if [[ -z "$CURRENT_TEAM" || "$parsed_status" == "not_found" ]]; then
    local base_commit
    base_commit="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('baseCommit',''))")"
    local commits_since_base=0
    if [[ -n "$base_commit" ]]; then
      commits_since_base="$(cd "$REPO" && git rev-list --count "${base_commit}..HEAD" 2>/dev/null || echo 0)"
    fi

    if [[ "$commits_since_base" -gt 0 ]]; then
      python3 - <<'PY'
import json
print(json.dumps({
    "status": "completed",
    "pending": 0,
    "in_progress": 0,
    "completed": 1,
    "failed": 0,
    "total": 1,
    "worker_panes": [],
    "worker_pane_ids": {},
    "dead_workers": 0,
    "non_reporting_workers": 0,
    "progress_pct": 100,
    "reason_codes": [],
    "primary_reason": None,
    "source": "git_fallback",
}, ensure_ascii=False))
PY
    else
      if [[ -z "$primary_reason" ]]; then
        primary_reason="not_found_ambiguous"
      fi
      echo "$normalized_status" | python3 - "$primary_reason" <<'PY'
import json
import sys
data = json.load(sys.stdin)
primary_reason = sys.argv[1]
reasons = list(data.get("reason_codes") or [])
if primary_reason and primary_reason not in reasons:
    reasons.insert(0, primary_reason)
data["status"] = "not_found"
data["primary_reason"] = primary_reason
data["reason_codes"] = reasons
print(json.dumps(data, ensure_ascii=False))
PY
    fi
    return 0
  fi

  echo "$normalized_status"
}

# ── format progress message ──
format_progress() {
  local status_data="$1"
  local status pending in_progress completed total progress_pct workers_text
  
  status="$(echo "$status_data" | python3 -c "import json,sys;print(json.load(sys.stdin).get('status','unknown'))")"
  pending="$(echo "$status_data" | python3 -c "import json,sys;print(json.load(sys.stdin).get('pending',0))")"
  in_progress="$(echo "$status_data" | python3 -c "import json,sys;print(json.load(sys.stdin).get('in_progress',0))")"
  completed="$(echo "$status_data" | python3 -c "import json,sys;print(json.load(sys.stdin).get('completed',0))")"
  total="$(echo "$status_data" | python3 -c "import json,sys;print(json.load(sys.stdin).get('total',0))")"
  progress_pct="$(echo "$status_data" | python3 -c "import json,sys;print(json.load(sys.stdin).get('progress_pct',0))")"
  
  # progress bar
  local filled=$(( progress_pct / 10 ))
  local empty=$(( 10 - filled ))
  local bar=""
  for ((i=0; i<filled; i++)); do bar+="█"; done
  for ((i=0; i<empty; i++)); do bar+="░"; done

  # elapsed time
  local started_at
  started_at="$(python3 -c "import json;print(json.load(open('${LOOP_META}')).get('startedAt',''))")"
  local elapsed_min="?"
  if [[ -n "$started_at" ]]; then
    elapsed_min="$(python3 -c "
from datetime import datetime,timezone
start=datetime.fromisoformat('${started_at}'.replace('Z','+00:00'))
now=datetime.now(timezone.utc)
print(int((now-start).total_seconds()//60))
" 2>/dev/null || echo "?")"
  fi

  # worker details with working summary
  local worker_lines dead_workers non_reporting_workers
  dead_workers="$(echo "$status_data" | python3 -c "import json,sys;print(json.load(sys.stdin).get('dead_workers',0))")"
  non_reporting_workers="$(echo "$status_data" | python3 -c "import json,sys;print(json.load(sys.stdin).get('non_reporting_workers',0))")"
  worker_lines="$(echo "$status_data" | python3 -c "import json,sys; d=json.load(sys.stdin); [print(f\"{w['name']}|{w.get('role','?')}|{w['pane']}\") for w in d.get('worker_panes',[])]" | while IFS='|' read -r worker_name worker_role pane_id; do
    [[ -z "$worker_name" || -z "$pane_id" ]] && continue
    pane_dump="$(tmux capture-pane -t "$pane_id" -p -J -S -120 2>/dev/null || true)"
    working_line="$(PANE_DUMP="$pane_dump" python3 -c "import os,re
text=os.environ.get('PANE_DUMP','')
lines=[l.rstrip() for l in text.splitlines() if l.strip()]
noise=[
    r'^\\s*[›%$]', r'Use /skills', r'^━━', r'^---', r'^pipi@',
    r'^Error: Team mode requires', r'^staffing_plan:', r'^tasks:',
    r'^monitor_perf_ms:', r'^leader_', r'^inspect_', r'^sparkshell_hint:'
]
priority=[r'working', r'implement', r'fix', r'add', r'update', r'test', r'lint', r'typecheck', r'pass', r'fail', r'idle', r'waiting', r'next', r'완료', r'통과', r'대기', r'수정', r'구현']
filtered=[]
for line in lines:
    s=line.strip()
    if any(re.search(p, s, re.I) for p in noise):
        continue
    filtered.append(s)
for line in reversed(filtered):
    if any(re.search(p, line, re.I) for p in priority):
        print(line[:160])
        raise SystemExit
if filtered:
    print(filtered[-1][:160])
elif lines:
    print(lines[-1].strip()[:160])
else:
    print('(no recent worker activity)')")"
    meta="$(PANE_DUMP="$pane_dump" python3 -c "import os,re
text=os.environ.get('PANE_DUMP','')
model='?'; think='?'; ctx='?'
for line in text.splitlines():
    s=line.strip()
    m=re.search(r'(gpt-[^·]+|claude[^·]+|codex[^·]+)\\s+([a-z]+)\\s+·\\s+(\\d+% left)', s, re.I)
    if m:
        model=m.group(1).strip(); think=m.group(2).strip(); ctx=m.group(3).strip()
    m2=re.search(r'(gpt-[^·]+|claude[^·]+|codex[^·]+)', s, re.I)
    if m2 and model == '?':
        model=m2.group(1).strip()
print(f'{model}|{think}|{ctx}')")"
    worker_model="${meta%%|*}"
    rest="${meta#*|}"
    worker_think="${rest%%|*}"
    worker_ctx="${rest##*|}"
    status_icon="🟢"
    if echo "$working_line" | grep -qiE 'idle|대기|wait|waiting|next'; then status_icon="🟡"; fi
    if echo "$working_line" | grep -qiE 'error|failed|stuck|blocked'; then status_icon="🔴"; fi
    printf "%s %s\n- role: %s\n- pane: %s\n- model: %s | think: %s | ctx: %s\n- working: %s\n\n" "$status_icon" "$worker_name" "$worker_role" "$pane_id" "$worker_model" "$worker_think" "$worker_ctx" "$working_line"
  done)"
  [[ -z "$worker_lines" ]] && worker_lines="(no worker info)"

  cat <<MSG
📊 *OMX Pipeline* — attempt ${CURRENT_ATTEMPT}/${MAX_RETRIES}
━━━━━━━━━━━━━━━━━━━━━━

${worker_lines}$( [[ "$dead_workers" -gt 0 ]] && echo "💀 dead workers: ${dead_workers}" )$( [[ "$non_reporting_workers" -gt 0 ]] && printf "\n📡 non-reporting: %s" "$non_reporting_workers" )

진행: ${bar} ${progress_pct}% (${completed}/${total} tasks)
경과: ${elapsed_min}분 | Team: \`${CURRENT_TEAM}\`
MSG
}

# ── chain to review ──
chain_to_review() {
  echo "🔍 Chaining to review phase..."

  local duplicate_guard
  duplicate_guard="$(python3 -c "import json; m=json.load(open('${LOOP_META}')); print(m.get('status','unknown'))")"
  if [[ "$duplicate_guard" =~ ^(reviewing|awaiting_supervisor_review|completed|escalated|completed-awaiting-report|escalated-awaiting-report|reported|retrying)$ ]]; then
    echo "ℹ️ Review chain already advanced: ${duplicate_guard}"
    openclaw cron rm "pipeline-monitor-${PIPELINE_ID}" 2>/dev/null || true
    return 0
  fi

  # remove self cron
  openclaw cron rm "pipeline-monitor-${PIPELINE_ID}" 2>/dev/null || true

  # update state
  local current_review_epoch next_review_epoch review_queued_at review_queued_at_ms review_expected_by_ms review_expected_by
  local loop_patch_json review_run_patch_json review_run_file review_watchdog_job
  current_review_epoch="$(state_get_field reviewEpoch)"
  [[ -n "$current_review_epoch" ]] || current_review_epoch=0
  next_review_epoch=$(( current_review_epoch + 1 ))
  review_queued_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  review_queued_at_ms="$(python3 -c 'import time; print(int(time.time()*1000))')"
  review_expected_by_ms=$(( review_queued_at_ms + 90000 ))
  review_expected_by="$(python3 - "$review_expected_by_ms" <<'PY'
from datetime import datetime, timezone
import sys
print(datetime.fromtimestamp(int(sys.argv[1]) / 1000, tz=timezone.utc).isoformat().replace('+00:00', 'Z'))
PY
)"
  loop_patch_json="$(python3 - "$review_queued_at" "$review_queued_at_ms" "$review_expected_by" "$review_expected_by_ms" "$next_review_epoch" <<'PY'
import json, sys
review_queued_at, review_queued_at_ms, review_expected_by, review_expected_by_ms, next_review_epoch = sys.argv[1:6]
payload = {
    'reviewQueuedAt': review_queued_at,
    'reviewQueuedAtMs': int(review_queued_at_ms),
    'reviewExpectedBy': review_expected_by,
    'reviewExpectedByMs': int(review_expected_by_ms),
    'reviewEpoch': int(next_review_epoch),
    'reviewStartedAt': None,
    'reviewStartedAtMs': None,
    'reviewStartedEpoch': None,
    'reviewLastProgressAt': None,
    'reviewLastProgressAtMs': None,
    'reviewLastProgressEpoch': None,
    'reviewHeartbeatCount': 0,
    'reviewPhase': 'queued',
    'reviewStep': 'scheduled',
    'reviewRedispatchCount': 0,
    'reviewFailureReason': '',
    'reviewLease': {
        'status': 'queued',
        'owner': 'pipeline-monitor',
        'reviewEpoch': int(next_review_epoch),
        'queuedAtMs': int(review_queued_at_ms),
        'queuedAt': review_queued_at,
        'heartbeatCount': 0,
    },
}
print(json.dumps(payload, ensure_ascii=False))
PY
)"
  state_transition "queue_review" reviewing "$loop_patch_json" \
    --expect-status 'monitoring,blocked,launching,retry_launch_pending_detection' \
    --expect-review-epoch "$current_review_epoch" \
    --noop-on-expect-mismatch \
    --noop-on-transition-reject >/dev/null

  review_run_file="${ATTEMPT_DIR}/review-run.json"
  review_run_patch_json="$(python3 - "$PIPELINE_ID" "$CURRENT_ATTEMPT" "$review_queued_at" "$review_queued_at_ms" "$review_expected_by" "$review_expected_by_ms" "$next_review_epoch" <<'PY'
import json, sys
pipeline_id, current_attempt, review_queued_at, review_queued_at_ms, review_expected_by, review_expected_by_ms, next_review_epoch = sys.argv[1:8]
payload = {
    'pipelineId': pipeline_id,
    'attempt': int(current_attempt),
    'status': 'queued',
    'reviewEpoch': int(next_review_epoch),
    'reviewQueuedAt': review_queued_at,
    'reviewQueuedAtMs': int(review_queued_at_ms),
    'reviewExpectedBy': review_expected_by,
    'reviewExpectedByMs': int(review_expected_by_ms),
    'reviewStartedAt': None,
    'reviewStartedAtMs': None,
    'handoffSentAtMs': None,
    'lastProgressAt': None,
    'lastProgressAtMs': None,
    'heartbeatCount': 0,
    'phase': 'queued',
    'step': 'scheduled',
    'redispatchCount': 0,
    'failureReason': '',
}
print(json.dumps(payload, ensure_ascii=False))
PY
)"
  python3 "$STATE_HELPER" merge \
    --file "$review_run_file" \
    --writer pipeline-monitor \
    --reason queue_review \
    --patch-json "$review_run_patch_json" \
    --skip-transition-guard >/dev/null 2>&1 || true

  # register review one-shot cron + liveness watchdog
  local review_cmd="bash ${SCRIPT_DIR}/omx-pipeline-review.sh --pipeline-id ${PIPELINE_ID} --repo ${REPO}"
  local review_at
  review_at="$(date -v+30S +%Y-%m-%dT%H:%M:%S%z 2>/dev/null || date -d '+30 seconds' +%Y-%m-%dT%H:%M:%S%z 2>/dev/null)"
  local job_name="pipeline-review-${PIPELINE_ID}"

  openclaw cron rm "${job_name}" 2>/dev/null || true
  local cron_ok=false
  openclaw cron add \
    --name "${job_name}" \
    --at "${review_at}" \
    --session isolated \
    --no-deliver \
    --model "${REVIEW_MODEL}" \
    --thinking "${REVIEW_THINKING}" \
    --timeout-seconds 600 \
    --delete-after-run \
    --message "${review_cmd}" 2>/dev/null && cron_ok=true

  review_watchdog_job="pipeline-review-watchdog-${PIPELINE_ID}"
  openclaw cron rm "${review_watchdog_job}" 2>/dev/null || true
  openclaw cron add \
    --name "${review_watchdog_job}" \
    --every 30s \
    --session isolated \
    --no-deliver \
    --model openai-codex/gpt-5.4 \
    --thinking minimal \
    --timeout-seconds 90 \
    --message "bash ${SCRIPT_DIR}/omx-pipeline-review-watchdog.sh --pipeline-id ${PIPELINE_ID} --repo ${REPO}" >/dev/null 2>&1 || true

  if [[ "$cron_ok" != "true" ]]; then
    echo "⚠️ CLI cron failed, falling back to direct review execution..."
    # fallback: run review directly instead of via cron
    if [[ "$ALERTS" == "on" ]]; then
      bot_send "$PROGRESS_TOPIC" "⚠️ Review cron 등록 실패 — 직접 실행합니다"
    fi
    bash "${SCRIPT_DIR}/omx-pipeline-review.sh" --pipeline-id "${PIPELINE_ID}" --repo "${REPO}" &
  fi

  if [[ "$ALERTS" == "on" ]]; then
    bot_send "$PROGRESS_TOPIC" "🔍 *Pipeline Review 시작*
Pipeline: \`${PIPELINE_ID}\`
모델: ${REVIEW_MODEL} (${REVIEW_THINKING})
attempt ${CURRENT_ATTEMPT}/${MAX_RETRIES}"
  fi
}

# ── main ──
check_timeout

# skip if already terminal / transitional
monitor_entry_decision="$(monitor_state_py decision --loop-meta "$LOOP_META")"
case "$monitor_entry_decision" in
  REMOVE)
    echo "Pipeline already in terminal state: ${CURRENT_STATUS}"
    openclaw cron rm "pipeline-monitor-${PIPELINE_ID}" 2>/dev/null || true
    exit 0
    ;;
  WAIT)
    echo "Pipeline waiting in transition state: ${CURRENT_STATUS}"
    exit 0
    ;;
esac

# collect status
status_result="$(collect_status)"

# parse status JSON
team_status="$(echo "$status_result" | python3 -c "import json,sys;print(json.load(sys.stdin).get('status','unknown'))" 2>/dev/null || echo "unknown")"
primary_reason="$(echo "$status_result" | python3 -c "import json,sys;print(json.load(sys.stdin).get('primary_reason') or '')" 2>/dev/null || echo "")"
worker_reason="$(echo "$status_result" | python3 -c "import json,sys; data=json.load(sys.stdin); reasons=set(data.get('reason_codes') or []); print('worker_dead' if 'worker_dead' in reasons else ('worker_non_reporting_persistent' if 'worker_non_reporting_persistent' in reasons else ''))" 2>/dev/null || echo "")"

case "$team_status" in
  completed)
    echo "✅ All tasks completed"
    if [[ "$ALERTS" == "on" ]]; then
      progress_msg="$(format_progress "$status_result")"
      bot_send "$PROGRESS_TOPIC" "${progress_msg}

✅ *작업 완료 → 리뷰 시작*"
    fi
    chain_to_review
    ;;
  failed)
    echo "❌ Tasks failed"
    if [[ "$ALERTS" == "on" ]]; then
      bot_send "$PROGRESS_TOPIC" "❌ *Worker 실패 감지*
Pipeline: \`${PIPELINE_ID}\`
→ 리뷰 단계에서 분석합니다..."
    fi
    chain_to_review
    ;;
  in_progress|pending)
    if [[ -n "$worker_reason" ]]; then
    unhealthy_dead="$(echo "$status_result" | python3 -c "import json,sys;print(json.load(sys.stdin).get('dead_workers',0))" 2>/dev/null || echo 0)"
    unhealthy_non_reporting="$(echo "$status_result" | python3 -c "import json,sys;print(json.load(sys.stdin).get('non_reporting_workers',0))" 2>/dev/null || echo 0)"
      echo "🛑 Worker unhealthy detected (reason=${worker_reason}, dead=${unhealthy_dead}, non_reporting=${unhealthy_non_reporting})"
      if [[ "$ALERTS" == "on" ]]; then
        bot_send "$PROGRESS_TOPIC" "🛑 *Worker unhealthy 감지*
Pipeline: \`${PIPELINE_ID}\`
reason=${worker_reason}
dead=${unhealthy_dead}, non_reporting=${unhealthy_non_reporting}
→ 자동 shutdown 후 review 단계로 전환합니다."
      fi
      (cd "$REPO" && omx team shutdown --force "$CURRENT_TEAM" 2>/dev/null) || true
      sleep 3
      chain_to_review
      exit 0
    fi
    # ── leader stall detection ──
    # pending>0 + in_progress=0 + completed>0 = workers idle, leader not dispatching
    stall_pending="$(echo "$status_result" | python3 -c "import json,sys;print(json.load(sys.stdin).get('pending',0))" 2>/dev/null || echo 0)"
    stall_in_progress="$(echo "$status_result" | python3 -c "import json,sys;print(json.load(sys.stdin).get('in_progress',0))" 2>/dev/null || echo 0)"
    stall_completed="$(echo "$status_result" | python3 -c "import json,sys;print(json.load(sys.stdin).get('completed',0))" 2>/dev/null || echo 0)"

    if [[ "$stall_pending" -gt 0 && "$stall_in_progress" -eq 0 && "$stall_completed" -gt 0 ]]; then
      # possible stall — check counter
      prev_stall_count="$(python3 -c "import json;print(json.load(open('${LOOP_META}')).get('stallCount',0))" 2>/dev/null || echo 0)"
      new_stall_count=$(( prev_stall_count + 1 ))

      state_merge "stall_count_increment" "{\"stallCount\": ${new_stall_count}}" >/dev/null

      if [[ "$new_stall_count" -ge 2 ]]; then
        echo "🛑 Leader stall detected (${new_stall_count}x consecutive)"
        if [[ "$ALERTS" == "on" ]]; then
          bot_send "$PROGRESS_TOPIC" "🛑 *Leader Stall 감지*
Pipeline: \`${PIPELINE_ID}\`
pending=${stall_pending}, in_progress=0, completed=${stall_completed}
${new_stall_count}회 연속 — 자동 shutdown → review 전환"
        fi
        # force shutdown and chain to review
        (cd "$REPO" && omx team shutdown --force "$CURRENT_TEAM" 2>/dev/null) || true
        sleep 3
        chain_to_review
        exit 0
      else
        echo "⚠️ Possible leader stall (${new_stall_count}/2)"
        if [[ "$ALERTS" == "on" ]]; then
          progress_msg="$(format_progress "$status_result")"
          bot_send "$PROGRESS_TOPIC" "${progress_msg}

⚠️ _리더가 다음 작업 분배를 안 하는 듯해요 (${new_stall_count}/2) — 다음 체크에서 재확인_"
        fi
      fi
    else
      # not stalled — reset counter
      state_merge "stall_count_reset" '{"stallCount": 0}' >/dev/null 2>&1 || true

      # normal progress — report and continue
      if [[ "$ALERTS" == "on" ]]; then
        progress_msg="$(format_progress "$status_result")"
        bot_send "$PROGRESS_TOPIC" "$progress_msg"
      fi
      echo "🔄 Still in progress"
    fi
    ;;
  not_found)
    echo "⚠️ Team missing and no progress detected"
    if [[ "$ALERTS" == "on" ]]; then
      bot_send "$PROGRESS_TOPIC" "⚠️ *Team 실종 — 진행 없음*
Pipeline: \`${PIPELINE_ID}\`
Team: \`${CURRENT_TEAM}\`
reason=${primary_reason:-not_found_ambiguous}
확인이 필요합니다."
    fi
    state_transition "team_missing_no_progress" blocked "{\"blockReason\":\"${primary_reason:-not_found_ambiguous}\"}" \
      --expect-status 'launching,monitoring,blocked,retrying,retry_launching,retry_launch_pending_detection' \
      --noop-on-expect-mismatch \
      --noop-on-transition-reject >/dev/null
    openclaw cron rm "pipeline-monitor-${PIPELINE_ID}" 2>/dev/null || true
    exit 0
    ;;
  parse_error|unknown)
    echo "❓ Monitor parse/unknown status: $team_status"
    if [[ "$ALERTS" == "on" ]]; then
      bot_send "$PROGRESS_TOPIC" "⚠️ *Pipeline monitor 상태 판독 실패*
Pipeline: \`${PIPELINE_ID}\`
status=${team_status}
→ monitor가 안전하게 blocked로 승격합니다."
    fi
    state_transition "monitor_${team_status}" blocked '{"blockReason":"parse_error"}' \
      --expect-status 'launching,monitoring,blocked,retrying,retry_launching,retry_launch_pending_detection,reviewing' \
      --noop-on-expect-mismatch \
      --noop-on-transition-reject >/dev/null
    openclaw cron rm "pipeline-monitor-${PIPELINE_ID}" 2>/dev/null || true
    exit 0
    ;;
  *)
    echo "❓ Unknown status: $team_status"
    if [[ "$ALERTS" == "on" ]]; then
      bot_send "$PROGRESS_TOPIC" "⚠️ *Pipeline monitor 예상 밖 상태*
Pipeline: \`${PIPELINE_ID}\`
status=${team_status}
→ monitor가 안전하게 blocked로 승격합니다."
    fi
    state_transition "monitor_unhandled_${team_status}" blocked "{\"blockReason\": \"monitor_unhandled_${team_status}\"}" \
      --expect-status 'launching,monitoring,blocked,retrying,retry_launching,retry_launch_pending_detection,reviewing' \
      --noop-on-expect-mismatch \
      --noop-on-transition-reject >/dev/null
    openclaw cron rm "pipeline-monitor-${PIPELINE_ID}" 2>/dev/null || true
    exit 0
    ;;
esac

#!/usr/bin/env bash
# omx-pipeline-retry.sh — Retry failed pipeline attempt
# Analyzes failure, builds reinforced prompt, launches new team + monitor
#
# Usage: bash work/omx-pipeline-retry.sh --pipeline-id <id> --repo <path>
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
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
WORKERS="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('workers',2))")"
WORKER_ROLE="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('workerRole','executor'))")"
MONITOR_EVERY="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('monitorEvery','1m'))")"
REVIEW_MODEL="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('reviewModel','openai-codex/gpt-5.4'))")"
REVIEW_THINKING="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('reviewThinking','xhigh'))")"
SUPERVISOR_MODE="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('supervisorMode','hybrid'))")"
MAX_RETRIES="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('maxRetries',2))")"
ORIGINAL_PROMPT="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('prompt',''))")"
OBJECTIVE_FILE="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('objectiveFile',''))")"

CURRENT_ATTEMPT="$(python3 -c "import json;print(json.load(open('${LOOP_META}')).get('currentAttempt',1))")"
NEXT_ATTEMPT=$(( CURRENT_ATTEMPT + 1 ))

ATTEMPT_DIR="${PIPELINE_DIR}/attempt-${CURRENT_ATTEMPT}"
NEXT_ATTEMPT_DIR="${PIPELINE_DIR}/attempt-${NEXT_ATTEMPT}"
mkdir -p "$NEXT_ATTEMPT_DIR"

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

update_loop_meta() {
  local py="$1"
  python3 - <<PY
import json
from pathlib import Path
p = Path(${LOOP_META@Q})
m = json.loads(p.read_text())
${py}
p.write_text(json.dumps(m, indent=2))
PY
}

retry_state_py() {
  python3 "${SCRIPT_DIR}/omx-pipeline-retry-state.py" "$@"
}

extract_team_name_from_output() {
  local team_output="$1"
  local source="unknown"
  local name=""
  name="$(echo "$team_output" | grep -oE 'team=[a-zA-Z0-9][-a-zA-Z0-9]*' | head -1 | sed 's/team=//' || true)"
  if [[ -n "$name" ]]; then echo "$name|pane_team_eq"; return 0; fi
  name="$(echo "$team_output" | grep -oE 'Team started: [^ ]+' | awk '{print $3}' | head -1 || true)"
  if [[ -n "$name" ]]; then echo "$name|pane_team_started"; return 0; fi
  name="$(echo "$team_output" | grep -oE 'omx team status [a-zA-Z0-9][-a-zA-Z0-9]*' | head -1 | awk '{print $NF}' || true)"
  if [[ -n "$name" ]]; then echo "$name|pane_leader_check"; return 0; fi
  echo "|unknown"
}

scan_team_candidate_from_state() {
  local previous_team="$1"
  python3 - "$REPO" "$LOOP_META" "$previous_team" <<'PY'
import json, os, sys
from pathlib import Path
repo = Path(sys.argv[1]).resolve()
loop_meta = Path(sys.argv[2])
previous_team = sys.argv[3]
meta = json.loads(loop_meta.read_text())
detection = meta.get('retryLaunchDetection', {})
launch_epoch_ms = int(detection.get('launchEpochMs') or 0)
current_attempt = int(meta.get('currentAttempt') or 0)
now_ms = int(__import__('time').time() * 1000)
files = list((repo / '.omx').glob('**/team-state.json')) + list((repo / '.omx').glob('**/state.json'))
seen = {}
for p in files:
    try:
        d = json.loads(p.read_text())
    except Exception:
        continue
    name = d.get('teamName') or d.get('team') or d.get('name') or ''
    if not name:
        continue
    score = 0
    reasons = []
    path_str = str(p)
    lower = path_str.lower()
    if str(repo) in path_str or '/.omx/team/' in path_str:
        score += 3
        reasons.append('repo_path_match')
    if name == previous_team:
        score -= 6
        reasons.append('same_as_previous_team')
    if f'attempt-{current_attempt}' in lower or f'retry-{current_attempt}' in lower:
        score += 2
        reasons.append('attempt_path_match')
    mtime_ms = int(p.stat().st_mtime * 1000)
    if launch_epoch_ms and mtime_ms >= launch_epoch_ms - 2000:
        score += 3
        reasons.append('state_touched_near_launch')
    elif launch_epoch_ms and mtime_ms < launch_epoch_ms - 60000:
        score -= 4
        reasons.append('state_too_old')
    if now_ms - mtime_ms < 60000:
        score += 1
        reasons.append('state_recent')
    phase = str(d.get('status') or d.get('phase') or '').lower()
    if any(k in phase for k in ('progress', 'running', 'launch', 'init', 'pending')):
        score += 1
        reasons.append('active_phase')
    if 'abort' in phase or 'fail' in phase or 'complete' in phase:
        score -= 1
        reasons.append('terminalish_phase')
    prev = seen.get(name)
    candidate = {'name': name, 'score': score, 'reasons': reasons, 'path': path_str, 'mtime_ms': mtime_ms}
    if not prev or candidate['score'] > prev['score']:
        seen[name] = candidate
if not seen:
    print('')
    raise SystemExit(0)
best = sorted(seen.values(), key=lambda x: (x['score'], x['mtime_ms']), reverse=True)[0]
print(json.dumps(best))
PY
}

verify_team_candidate() {
  local candidate="$1"
  local previous_team="$2"
  python3 - "$candidate" "$previous_team" <<'PY'
import json, sys
cand = json.loads(sys.argv[1])
prev = sys.argv[2]
name = cand.get('name','')
score = int(cand.get('score',0))
if not name:
    print('REJECT|candidate_missing_name')
elif prev and name == prev:
    print('REJECT|candidate_same_as_previous_team')
elif score < 3:
    print('REJECT|candidate_score_too_low')
else:
    print('ACCEPT|ok')
PY
}

notify_retry_failure_once() {
  local reason="$1" detail="$2"
  [[ "$ALERTS" != "on" ]] && return 0
  local verdict
  verdict="$(retry_state_py notify-failure --loop-meta "$LOOP_META" --reason "$reason")"
  if [[ "$verdict" == "SEND" ]]; then
    bot_send "$PROGRESS_TOPIC" "❌ *Pipeline retry 실패*
Pipeline: \`${PIPELINE_ID}\`
Attempt: ${NEXT_ATTEMPT}
원인: ${reason}
${detail}"
  fi
}

notify_retry_recovered_once() {
  [[ "$ALERTS" != "on" ]] && return 0
  local should_send
  should_send="$(retry_state_py notify-recovered --loop-meta "$LOOP_META")"
  if [[ "$should_send" == "SEND" ]]; then
    bot_send "$PROGRESS_TOPIC" "✅ *Pipeline retry 복구됨*
Pipeline: \`${PIPELINE_ID}\`
Attempt: ${NEXT_ATTEMPT}/${MAX_RETRIES}
🎯 Team: \`${team_name}\`
상태: retry launch recovered → monitoring"
  fi
}

# ── Step 1: Analyze failure ──
echo "🔍 Step 1: Analyzing failure..."

REVIEW_JSON="${ATTEMPT_DIR}/review-result.json"
FAIL_REASONS=""
SUGGESTIONS=""
TEST_FAILURES=""
QUALITY_FLAGS=""
CHANGED_FILES=""
OBJECTIVE_MISSING=""
PREV_SCORE=""

if [[ -f "$REVIEW_JSON" ]]; then
  FAIL_REASONS="$(python3 -c "import json;print('\n'.join(json.load(open('${REVIEW_JSON}')).get('failReasons',[])))")"
  SUGGESTIONS="$(python3 -c "import json;print('\n'.join(json.load(open('${REVIEW_JSON}')).get('suggestions',[])))")"
  TEST_FAILURES="$(python3 -c "
import json
r=json.load(open('${REVIEW_JSON}'))
t=r.get('testResults',{})
print(f\"Tests: {t.get('passed',0)} passed, {t.get('failed',0)} failed\")
")"
  QUALITY_FLAGS="$(python3 -c "import json;print('\n'.join(json.load(open('${REVIEW_JSON}')).get('qualityFlags',[])))")"
  CHANGED_FILES="$(python3 -c "import json;print('\n'.join(json.load(open('${REVIEW_JSON}')).get('changedFiles',[])))")"
  OBJECTIVE_MISSING="$(python3 -c "import json;print('\n'.join(json.load(open('${REVIEW_JSON}')).get('objectiveCompletion',{}).get('missing',[])))")"
  PREV_SCORE="$(python3 -c "import json;print(json.load(open('${REVIEW_JSON}')).get('score',0))")"
fi

# ── Step 2: Read test output for specific failures ──
TEST_RESULT_FILE="${ATTEMPT_DIR}/test-results.txt"
SPECIFIC_FAILURES=""
if [[ -f "$TEST_RESULT_FILE" ]]; then
  # extract failing test names (common patterns)
  SPECIFIC_FAILURES="$(grep -E '(FAIL|✕|✗|FAILED|Error:)' "$TEST_RESULT_FILE" | head -20 || echo "")"
fi

# ── Step 3: Build reinforced prompt ──
echo "📝 Step 3: Building retry prompt..."

RETRY_PROMPT_FILE="${NEXT_ATTEMPT_DIR}/retry-prompt.txt"

cat > "$RETRY_PROMPT_FILE" << PROMPT
# Retry Task (attempt ${NEXT_ATTEMPT}/${MAX_RETRIES})

## Original Task
${ORIGINAL_PROMPT}

## Retry Objective
Previous attempt did not meet pass criteria. Treat this as a corrective attempt.
Your job is to make the **minimum sufficient changes** needed to satisfy the original objective and clear the review/supervisor gates.

## Previous Attempt Summary
- Previous score: ${PREV_SCORE}
- Supervisor mode: ${SUPERVISOR_MODE}
- Current branch already contains prior attempt commits

### Failure Reasons
${FAIL_REASONS:-No explicit failReasons captured}

### Specific Test Failures
${SPECIFIC_FAILURES:-No specific test failure details available}

### Suggestions
${SUGGESTIONS:-No explicit suggestions captured}

### Quality Flags
${QUALITY_FLAGS:-None}

### Changed Files In Previous Attempt
${CHANGED_FILES:-No changed files captured}

### Objective Items Still Not Satisfied / Unchecked
${OBJECTIVE_MISSING:-None captured}

## Retry Rules
- Keep what already works; do not regress passing behavior
- Fix the blocking issues above first
- Minimize scope: no unrelated refactor, no drive-by cleanup
- If tests failed, fix the code or tests that caused the failure and rerun validation
- If warnings/quality flags exist, reduce them where possible within scope
- Run tests, lint, and typecheck before committing
- Commit with conventional commit format: fix(scope): description

## Done When
- Original task intent is satisfied
- Previous fail reasons are addressed
- Tests/lint/typecheck pass
- Retry is likely to clear supervisor review
PROMPT

echo "📝 Retry prompt saved: ${RETRY_PROMPT_FILE}"

# ── Step 4: Reduce workers for retry ──
# Conservative: use fewer workers on retry
RETRY_WORKERS=$WORKERS
if [[ "$WORKERS" -gt 2 ]]; then
  RETRY_WORKERS=2
  echo "👷 Reducing workers: ${WORKERS} → ${RETRY_WORKERS}"
fi

# ── Step 5: Update state ──
retry_state_py mark-launching --loop-meta "$LOOP_META" --attempt "$NEXT_ATTEMPT"

# ── Step 6: Launch new team ──
echo "🚀 Step 6: Launching retry team..."

previous_team="$(python3 -c "import json;print(json.load(open('${LOOP_META}')).get('currentTeam',''))" 2>/dev/null || true)"
if [[ -n "$previous_team" ]]; then
  echo "🧹 Preflight: shutting down previous team ${previous_team}"
  (cd "$REPO" && omx team shutdown "$previous_team" 2>/dev/null) || \
  (cd "$REPO" && omx team shutdown "$previous_team" --force 2>/dev/null) || true
  sleep 3
fi

RETRY_PROMPT="$(cat "$RETRY_PROMPT_FILE")"
PROMPT_TMP="/tmp/omx-pipeline-retry-${PIPELINE_ID}-${NEXT_ATTEMPT}.txt"
echo "$RETRY_PROMPT" > "$PROMPT_TMP"

# OMX team requires tmux — launch via tmux session
TMX_SESSION="omx-pipeline-retry-${PIPELINE_ID}-${NEXT_ATTEMPT}"
tmux kill-session -t "$TMX_SESSION" 2>/dev/null || true
tmux new-session -d -s "$TMX_SESSION" -c "$REPO" 2>&1 || {
  echo "❌ tmux session creation failed" >&2
  retry_state_py mark-launch-failed --loop-meta "$LOOP_META" --reason retry_tmux_failed --phase tmux_session_failed
  notify_retry_failure_once "retry_tmux_failed" "tmux 세션 생성 실패 — 주인님 확인 필요"
  exit 1
}

tmux send-keys -t "$TMX_SESSION" "omx team ${RETRY_WORKERS}:${WORKER_ROLE} \"\$(cat ${PROMPT_TMP})\"" Enter
sleep 5

# capture output and detect team with grace window
retry_state_py mark-launch-detecting --loop-meta "$LOOP_META"
team_name=""
retry_detection_source="unknown"
team_output=""
previous_team="$(python3 -c "import json;print(json.load(open('${LOOP_META}')).get('retryLaunchDetection',{}).get('previousTeam',''))" 2>/dev/null || true)"
candidate_json=""
for wait_s in 0 3 6 10; do
  [[ "$wait_s" -gt 0 ]] && sleep "$wait_s"
  team_output="$(tmux capture-pane -t "$TMX_SESSION" -p -J -S -240 2>/dev/null || echo "")"
  parsed="$(extract_team_name_from_output "$team_output")"
  team_name="${parsed%%|*}"
  retry_detection_source="${parsed##*|}"
  if [[ -n "$team_name" ]]; then
    break
  fi
  candidate_json="$(scan_team_candidate_from_state "$previous_team" || true)"
  if [[ -n "$candidate_json" ]]; then
    verdict="$(verify_team_candidate "$candidate_json" "$previous_team")"
    if [[ "${verdict%%|*}" == "ACCEPT" ]]; then
      team_name="$(python3 -c "import json;import sys;print(json.loads(sys.argv[1]).get('name',''))" "$candidate_json")"
      retry_detection_source="team_state_scored"
      python3 - <<PY
import json
p='${LOOP_META}'
m=json.load(open(p))
d=m.setdefault('retryLaunchDetection', {})
c=json.loads('''${candidate_json}''')
d['status']='candidate_found'
d['source']='team_state_scored'
d['candidateTeam']=c.get('name')
d['candidateScore']=c.get('score')
d['candidateReasons']=c.get('reasons', [])
json.dump(m, open(p,'w'), indent=2)
PY
      break
    else
      reject_reason="${verdict##*|}"
      python3 - <<PY
import json
p='${LOOP_META}'
m=json.load(open(p))
d=m.setdefault('retryLaunchDetection', {})
c=json.loads('''${candidate_json}''')
d['candidateTeam']=c.get('name')
d['candidateScore']=c.get('score')
d['candidateReasons']=c.get('reasons', [])
d['failureReason']='${reject_reason}'
json.dump(m, open(p,'w'), indent=2)
PY
    fi
  fi
done

if [[ -z "$team_name" ]]; then
  echo "❌ Could not extract team name from retry launch" >&2
  retry_hint="Team 기동 실패 — 주인님 확인 필요"
  failure_reason="retry_team_detection_no_candidate"
  if [[ -n "$candidate_json" ]]; then
    failure_reason="retry_team_detection_candidate_unverified"
  fi
  if echo "$team_output" | grep -qi 'leader_session_conflict'; then
    retry_hint="active team conflict 감지 — 기존 team shutdown 필요"
    failure_reason="retry_team_detection_conflict"
  fi
  retry_state_py mark-launch-failed --loop-meta "$LOOP_META" --reason "$failure_reason" --phase team_detection_failed --output-tail "${team_output: -1200}"
  notify_retry_failure_once "$failure_reason" "$retry_hint"
  exit 1
fi

echo "$team_name" > "${NEXT_ATTEMPT_DIR}/team-name.txt"

# verify candidate if it came from weak state evidence
if [[ "$retry_detection_source" == "team_state_scored" ]]; then
  if ! (cd "$REPO" && omx team status "$team_name" >/tmp/omx-retry-verify-${PIPELINE_ID}-${NEXT_ATTEMPT}.log 2>&1); then
    retry_state_py mark-launch-failed --loop-meta "$LOOP_META" --reason retry_team_detection_candidate_unverified --phase team_detection_failed --output-tail "$(tail -c 1200 /tmp/omx-retry-verify-${PIPELINE_ID}-${NEXT_ATTEMPT}.log 2>/dev/null || true)"
    notify_retry_failure_once "retry_team_detection_candidate_unverified" "candidate team을 찾았지만 status verification에 실패했습니다"
    exit 1
  fi
  retry_detection_source="team_status_verified"
fi

# update state
retry_state_py mark-recovered --loop-meta "$LOOP_META" --team-name "$team_name" --detection-source "$retry_detection_source"
notify_retry_recovered_once

# ── Step 7: Register new monitor cron ──
echo "📡 Step 7: Registering monitor cron..."
job_name="pipeline-monitor-${PIPELINE_ID}"

# remove old monitor
openclaw cron rm "${job_name}" 2>/dev/null || true

# parse interval
interval_ms=60000
case "$MONITOR_EVERY" in
  *m) interval_ms=$(( ${MONITOR_EVERY%m} * 60000 ));;
  *s) interval_ms=$(( ${MONITOR_EVERY%s} * 1000 ));;
  *)  interval_ms=60000;;
esac

monitor_cmd="bash ${SCRIPT_DIR}/omx-pipeline-monitor.sh --pipeline-id ${PIPELINE_ID} --repo ${REPO}"

openclaw cron add \
  --name "${job_name}" \
  --every "${MONITOR_EVERY}" \
  --session isolated \
  --no-deliver \
  --model "openai-codex/gpt-5.4" \
  --thinking minimal \
  --timeout-seconds 120 \
  --message "${monitor_cmd}" 2>/dev/null || {
    echo "⚠️ Monitor cron registration failed" >&2
  }

# ── Step 8: Notify ──
if [[ "$ALERTS" == "on" ]]; then
  bot_send "$PROGRESS_TOPIC" "🔄 *Pipeline 재시도 시작*
━━━━━━━━━━━━━━━━━━━━━━
📋 Pipeline: \`${PIPELINE_ID}\`
🔢 Attempt: ${NEXT_ATTEMPT}/${MAX_RETRIES}
👷 Workers: ${RETRY_WORKERS} × ${WORKER_ROLE}
🎯 Team: \`${team_name}\`

📝 실패 원인:
${FAIL_REASONS}

💡 보강 포인트:
${SUGGESTIONS}"
fi

echo ""
echo "════════════════════════════════════════"
echo "  Pipeline Retry Launched"
echo "════════════════════════════════════════"
echo "  Attempt   : ${NEXT_ATTEMPT}"
echo "  Team      : ${team_name}"
echo "  Workers   : ${RETRY_WORKERS} × ${WORKER_ROLE}"
echo "  Reason    : ${FAIL_REASONS}"
echo "════════════════════════════════════════"

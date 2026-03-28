#!/usr/bin/env bash
# omx-pipeline-supervisor-ping.sh
# Periodically ping main PiPi for supervisor review, but stop after 5 minutes.
set -euo pipefail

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
[[ -f "$CONFIG" && -f "$LOOP_META" ]] || exit 0

PING_JOB="pipeline-supervisor-ping-${PIPELINE_ID}"
PROGRESS_TOPIC="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('progressTopic','454'))" 2>/dev/null || echo 454)"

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

STATUS="$(python3 -c "import json;print(json.load(open('${LOOP_META}')).get('status','unknown'))" 2>/dev/null || echo unknown)"
SUPERVISOR_DECISION="$(python3 -c "import json;print(json.load(open('${LOOP_META}')).get('supervisorDecision',''))" 2>/dev/null || echo '')"

# already resolved -> stop pinging
if [[ -n "$SUPERVISOR_DECISION" || "$STATUS" =~ ^(completed|escalated|completed-awaiting-report|escalated-awaiting-report|reported|aborted|timeout|retrying)$ ]]; then
  openclaw cron rm "$PING_JOB" 2>/dev/null || true
  exit 0
fi

read -r ELAPSED_MIN PING_COUNT <<EOF
$(python3 - <<PY
import json
from datetime import datetime, timezone
p='${LOOP_META}'
with open(p) as f:
    m=json.load(f)
started=m.get('supervisorPingStartedAt') or datetime.now(timezone.utc).isoformat()
count=int(m.get('supervisorPingCount',0))
start=datetime.fromisoformat(started.replace('Z','+00:00'))
now=datetime.now(timezone.utc)
elapsed=int((now-start).total_seconds()//60)
print(elapsed, count)
PY
)
EOF

# first run initializes ping tracking
python3 - <<PY
import json
from datetime import datetime, timezone
p='${LOOP_META}'
with open(p) as f:
    m=json.load(f)
if not m.get('supervisorPingStartedAt'):
    m['supervisorPingStartedAt']=datetime.now(timezone.utc).isoformat()
m['supervisorPingCount']=int(m.get('supervisorPingCount',0))+1
with open(p,'w') as f:
    json.dump(m,f,indent=2)
PY

if [[ "$ELAPSED_MIN" -ge 5 ]]; then
  python3 - <<PY
import json
p='${LOOP_META}'
with open(p) as f:
    m=json.load(f)
m['status']='awaiting_supervisor_review_timeout'
with open(p,'w') as f:
    json.dump(m,f,indent=2)
PY
  bot_send "$PROGRESS_TOPIC" "⏰ *Supervisor review timeout*\nPipeline: \`${PIPELINE_ID}\`\n5분 동안 피피 supervisor 확인이 없어 ping을 중단합니다."
  openclaw cron rm "$PING_JOB" 2>/dev/null || true
  exit 0
fi

CMD="bash ${OMX_WORKSPACE_ROOT:-$HOME/.openclaw/workspace}/work/omx-pipeline.sh supervisor-review --pipeline ${PIPELINE_ID} --repo ${REPO} --decision auto"
MSG="🧭 *Supervisor review 필요*\nPipeline: \`${PIPELINE_ID}\`\nPing: $((PING_COUNT+1))/5\n\nRun: \`${CMD}\`"
bot_send "$PROGRESS_TOPIC" "$MSG"

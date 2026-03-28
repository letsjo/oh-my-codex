#!/bin/bash
# OMX Auto Review — Pipi calls this to spawn an isolated review agent
# Usage: bash work/omx-auto-review.sh --repo <path> --base <commit> [options]
#
# Wraps omx-review-agent.sh execution and:
#   1. Runs the review
#   2. Reads the JSON report
#   3. Sends result to alerts topic (454)
#   4. Returns verdict for Pipi to act on

set -euo pipefail

WORKSPACE_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REVIEW_SCRIPT="$WORKSPACE_ROOT/work/omx-review-agent.sh"

REPO=""
BASE_COMMIT=""
OBJECTIVE_FILE=""
VERIFY_CMD=""
TEAM_NAME=""
CHAT_ID="-1000000000000"
TOPIC_ID="454"
SILENT=false

while [ $# -gt 0 ]; do
  case "$1" in
    --repo) REPO="$2"; shift 2 ;;
    --base) BASE_COMMIT="$2"; shift 2 ;;
    --objective-file) OBJECTIVE_FILE="$2"; shift 2 ;;
    --verify-cmd) VERIFY_CMD="$2"; shift 2 ;;
    --team) TEAM_NAME="$2"; shift 2 ;;
    --silent) SILENT=true; shift ;;
    -h|--help) echo "usage: omx-auto-review.sh --repo <path> --base <commit> [--objective-file <path>] [--team <name>] [--silent]"; exit 0 ;;
    *) echo "unknown: $1" >&2; exit 1 ;;
  esac
done

if [ -z "$REPO" ] || [ -z "$BASE_COMMIT" ]; then
  echo "error: --repo and --base required" >&2
  exit 1
fi

# Build review command
CMD="bash $REVIEW_SCRIPT --repo $REPO --base $BASE_COMMIT"
[ -n "$OBJECTIVE_FILE" ] && CMD="$CMD --objective-file $OBJECTIVE_FILE"
[ -n "$VERIFY_CMD" ] && CMD="$CMD --verify-cmd '$VERIFY_CMD'"

REPORT_FILE="$REPO/.omx/state/review-report.json"
CMD="$CMD --report-file $REPORT_FILE"

echo "[auto-review] running review agent..."
eval "$CMD"
RC=$?

if [ $RC -ne 0 ]; then
  echo "[auto-review] review agent failed with rc=$RC"
  exit $RC
fi

# Read verdict
VERDICT="$(python3 -c "import json; print(json.load(open('$REPORT_FILE')).get('verdict','unknown'))" 2>/dev/null || echo "unknown")"
echo "[auto-review] verdict=$VERDICT"

# Send to alerts topic if not silent
if [ "$SILENT" = false ]; then
  LABEL="${TEAM_NAME:-review}"
  if [ "$VERDICT" = "pass" ]; then
    MSG="✅ OMX Review PASS — \`$LABEL\`"
    DETAIL="$(python3 -c "
import json
r=json.load(open('$REPORT_FILE'))
d=r.get('diff',{})
v=r.get('verification',{})
print(f\"files={d.get('filesChanged',0)} tests_added={d.get('testsAdded',0)} test_pass={v.get('testsPassed','?')}\")
" 2>/dev/null || echo "")"
    MSG="$MSG | $DETAIL"
  else
    MSG="❌ OMX Review FAIL — \`$LABEL\`"
    DETAIL="$(python3 -c "
import json
r=json.load(open('$REPORT_FILE'))
v=r.get('verification',{})
o=r.get('objective',{})
print(f\"verify_rc={v.get('exitCode','?')} objective={o.get('result','?')}\")
" 2>/dev/null || echo "")"
    MSG="$MSG | $DETAIL"
  fi

  BOT_TOKEN=$(python3 -c "import json;print(json.load(open('$HOME/.openclaw/openclaw.json')).get('channels',{}).get('telegram',{}).get('botToken',''))" 2>/dev/null || true)
  if [ -n "$BOT_TOKEN" ]; then
    curl -s "https://api.telegram.org/bot${BOT_TOKEN}/sendMessage" \
      -d "chat_id=$CHAT_ID" \
      -d "message_thread_id=$TOPIC_ID" \
      -d "text=$MSG" > /dev/null 2>&1 || true
    echo "[auto-review] alert sent to topic $TOPIC_ID"
  fi
fi

# Output verdict for caller
echo "$VERDICT"

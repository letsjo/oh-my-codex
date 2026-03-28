#!/bin/bash
set -euo pipefail

WORKSPACE_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OPENCLAW_CONFIG="${HOME}/.openclaw/openclaw.json"
REVIEW_DISPATCH="$WORKSPACE_ROOT/work/omx-review-cron.sh"
STATE_HELPER="$WORKSPACE_ROOT/work/omx-state-update.py"
OBJECTIVE_GUARD="$WORKSPACE_ROOT/work/omx-objective-guard.sh"
STATUS_PARSE_PY="$WORKSPACE_ROOT/work/omx-status-parse.py"

TEAM=""
REPO="$(pwd)"
MONITOR_JOB_NAME=""
JOB_NAME=""
CHAT_ID="-1000000000000"
TOPIC_ID="454"
GRACE_SECONDS="120"
COOLDOWN_SECONDS="300"
DRY_RUN=false
MAIN_WAKE=true

usage() {
  cat <<'EOF'
usage: omx-monitor-watchdog.sh --team <team-name> [options]

options:
  --team <name>            OMX team name (required)
  --repo <path>            Repo/cwd for monitor state (default: current dir)
  --monitor-job-name <n>   Monitor cron job name (default: omx-monitor-<team>)
  --job-name <n>           Watchdog cron job name (default: omx-watchdog-<team>)
  --chat-id <id>           Telegram chat id for Bot API sendMessage (default: -1000000000000)
  --topic-id <id>          Telegram forum topic id / message_thread_id (default: 454)
  --grace-seconds <n>      Extra stale grace after nextExpectedRunAt (default: 120)
  --cooldown-seconds <n>   Minimum seconds between repeated watchdog actions (default: 300)
  --dry-run                Print planned actions without side effects
  --no-main-wake           Disable main-session wake on watchdog alerts
  -h, --help               Show help
EOF
}

sanitize_name() {
  printf '%s' "$1" \
    | tr '[:upper:]' '[:lower:]' \
    | sed -E 's/[^a-z0-9._-]+/-/g; s/^-+//; s/-+$//; s/-{2,}/-/g'
}

epoch_ms() {
  python3 - <<'PY'
import time
print(int(time.time() * 1000))
PY
}

iso_from_ms() {
  python3 - "$1" <<'PY'
import datetime
import sys
ms = int(sys.argv[1])
dt = datetime.datetime.fromtimestamp(ms / 1000, tz=datetime.timezone.utc).astimezone()
print(dt.isoformat(timespec='seconds'))
PY
}

send_alert() {
  local text="$1"
  if [ "$DRY_RUN" = true ]; then
    echo "[dry-run] alert_text=$text"
    return 0
  fi
  if [ ! -f "$OPENCLAW_CONFIG" ]; then
    echo "openclaw config not found: $OPENCLAW_CONFIG" >&2
    return 1
  fi
  local bot_token
  bot_token="$(python3 -c "import json;print(json.load(open('$OPENCLAW_CONFIG')).get('channels',{}).get('telegram',{}).get('botToken',''))")"
  if [ -z "$bot_token" ]; then
    echo "telegram bot token missing in $OPENCLAW_CONFIG" >&2
    return 1
  fi
  curl -fsS "https://api.telegram.org/bot${bot_token}/sendMessage" \
    -d "chat_id=${CHAT_ID}" \
    -d "message_thread_id=${TOPIC_ID}" \
    --data-urlencode "text=${text}" \
    >/dev/null
}

send_main_wake() {
  local text="$1"
  if [ "$MAIN_WAKE" != true ]; then
    return 0
  fi
  if [ "$DRY_RUN" = true ]; then
    echo "[dry-run] main_wake_text=$text"
    return 0
  fi
  openclaw system event --text "$text" --mode now --json >/dev/null
}

state_merge_file() {
  local file="$1" writer="$2" reason="$3" patch_json="$4"
  shift 4 || true
  python3 "$STATE_HELPER" merge \
    --file "$file" \
    --writer "$writer" \
    --reason "$reason" \
    --patch-json "$patch_json" \
    --skip-transition-guard \
    "$@"
}

normalize_reason() {
  python3 "$STATUS_PARSE_PY" normalize-reason --reason "$1"
}

mark_cleanup_objectives_done() {
  [ -f "$OBJECTIVE_REVIEW_FILE" ] || return 0
  python3 - "$OBJECTIVE_REVIEW_FILE" <<'PY' | while IFS= read -r objective_id; do
import json
import pathlib
import re
import sys
path = pathlib.Path(sys.argv[1])
if not path.exists():
    raise SystemExit(0)
try:
    payload = json.loads(path.read_text())
except Exception:
    raise SystemExit(0)
regex = re.compile(r'(watchdog|cleanup path|review cron\s*/\s*watchdog cleanup|cleanup)', re.IGNORECASE)
for item in payload.get('items', []):
    if item.get('status') != 'done' and regex.search(str(item.get('text') or '')):
        print(item.get('id') or '')
PY
    [ -n "$objective_id" ] || continue
    if [ "$DRY_RUN" = true ]; then
      echo "[dry-run] would mark cleanup objective done: $objective_id"
    else
      bash "$OBJECTIVE_GUARD" mark --review-file "$OBJECTIVE_REVIEW_FILE" --id "$objective_id" --status done --evidence "watchdog cleanup observed at ${NOW_ISO}" >/dev/null || true
    fi
  done
}

while [ $# -gt 0 ]; do
  case "$1" in
    --team)
      TEAM="${2:-}"
      shift 2
      ;;
    --repo)
      REPO="${2:-}"
      shift 2
      ;;
    --monitor-job-name)
      MONITOR_JOB_NAME="${2:-}"
      shift 2
      ;;
    --job-name)
      JOB_NAME="${2:-}"
      shift 2
      ;;
    --chat-id)
      CHAT_ID="${2:-}"
      shift 2
      ;;
    --topic-id)
      TOPIC_ID="${2:-}"
      shift 2
      ;;
    --grace-seconds)
      GRACE_SECONDS="${2:-}"
      shift 2
      ;;
    --cooldown-seconds)
      COOLDOWN_SECONDS="${2:-}"
      shift 2
      ;;
    --dry-run)
      DRY_RUN=true
      shift
      ;;
    --no-main-wake)
      MAIN_WAKE=false
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "unknown argument: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

if [ -z "$TEAM" ]; then
  echo "--team is required" >&2
  usage >&2
  exit 1
fi

if [ -z "$MONITOR_JOB_NAME" ]; then
  MONITOR_JOB_NAME="omx-monitor-$(sanitize_name "$TEAM")"
fi
if [ -z "$JOB_NAME" ]; then
  JOB_NAME="omx-watchdog-$(sanitize_name "$TEAM")"
fi

STATE_FILE="$REPO/.omx/state/monitor/${MONITOR_JOB_NAME}.json"
HANDOFF_FILE="$REPO/.omx/state/monitor/${TEAM}-terminal-handoff.json"
REVIEW_RUN_FILE="$REPO/.omx/state/monitor/${TEAM}-review-run.json"
OBJECTIVE_REVIEW_FILE="$REPO/.omx/state/monitor/${TEAM}-objective-review.json"
REVIEW_JOB_NAME="omx-review-$(sanitize_name "$TEAM")"
NOW_MS="$(epoch_ms)"
NOW_ISO="$(iso_from_ms "$NOW_MS")"

RESULT_JSON="$(python3 - "$STATE_FILE" "$HANDOFF_FILE" "$REVIEW_RUN_FILE" "$NOW_MS" "$GRACE_SECONDS" "$COOLDOWN_SECONDS" <<'PY'
import json
import pathlib
import sys
state_file, handoff_file, review_run_file, now_ms_text, grace_seconds_text, cooldown_seconds_text = sys.argv[1:7]
now_ms = int(now_ms_text)
grace_ms = int(grace_seconds_text) * 1000
cooldown_ms = int(cooldown_seconds_text) * 1000
state_path = pathlib.Path(state_file)
if not state_path.exists():
    print(json.dumps({"status": "missing-state"}))
    raise SystemExit(0)
try:
    state = json.loads(state_path.read_text())
except Exception:
    print(json.dumps({"status": "bad-state"}))
    raise SystemExit(0)
terminal = bool(state.get("terminal"))
last_state = state.get("lastState")
next_expected = state.get("nextExpectedRunAtMs")
last_sent = state.get("lastSentAtMs")
interval_ms = None
cadence = state.get("cadence") if isinstance(state.get("cadence"), dict) else {}
raw_interval_ms = cadence.get("intervalMs")
if isinstance(raw_interval_ms, int) and raw_interval_ms > 0:
    interval_ms = raw_interval_ms
review_command = state.get("reviewCommand")
review_dispatch_job_id = state.get("reviewDispatchJobId")
watchdog_last_alert_at_ms = state.get("watchdogLastAlertAtMs")
watchdog_cooldown_active = False
if isinstance(watchdog_last_alert_at_ms, int) and watchdog_last_alert_at_ms > 0:
    watchdog_cooldown_active = now_ms - watchdog_last_alert_at_ms < cooldown_ms
review = {}
review_path = pathlib.Path(review_run_file)
if review_path.exists():
    try:
        review = json.loads(review_path.read_text())
    except Exception:
        review = {}
handoff = {}
handoff_path = pathlib.Path(handoff_file)
if handoff_path.exists():
    try:
        handoff = json.loads(handoff_path.read_text())
    except Exception:
        handoff = {}
handoff_sent_at_ms = handoff.get("sentAtMs")
review_status = review.get("status")
review_handoff_sent_at_ms = review.get("handoffSentAtMs")
review_running_for_handoff = review_status == "running" and review_handoff_sent_at_ms == handoff_sent_at_ms and handoff_sent_at_ms is not None
review_complete_for_handoff = review_status == "success" and review_handoff_sent_at_ms == handoff_sent_at_ms and handoff_sent_at_ms is not None
stale = False
stale_gap_ms = None
if isinstance(next_expected, int) and next_expected > 0 and not terminal:
    if now_ms > next_expected + grace_ms:
        stale = True
        stale_gap_ms = now_ms - next_expected
print(json.dumps({
    "status": "ok",
    "terminal": terminal,
    "lastState": last_state,
    "nextExpectedRunAtMs": next_expected,
    "lastSentAtMs": last_sent,
    "intervalMs": interval_ms,
    "stale": stale,
    "staleGapMs": stale_gap_ms,
    "reviewCommand": review_command,
    "reviewDispatchJobId": review_dispatch_job_id,
    "reviewRunStatus": review_status,
    "reviewRunFile": review_run_file,
    "handoffFile": handoff_file,
    "handoffSentAtMs": handoff_sent_at_ms,
    "reviewRunningForHandoff": review_running_for_handoff,
    "reviewCompleteForHandoff": review_complete_for_handoff,
    "watchdogLastAlertAtMs": watchdog_last_alert_at_ms,
    "watchdogCooldownActive": watchdog_cooldown_active,
    "mainWakeEnabled": bool(state.get("mainWakeEnabled")),
    "monitorJobId": state.get("jobId"),
    "stateFile": state_file,
    "leaderPaneMissing": bool(state.get("leaderPaneMissing")) if not terminal else False,
}))
PY
)"

RESULT_STATUS="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("status",""))' <<<"$RESULT_JSON")"
if [ "$RESULT_STATUS" = "missing-state" ]; then
  MSG="🐕 watchdog: state file missing for ${TEAM} — repo=${REPO}"
  send_alert "$MSG"
  send_main_wake "$MSG"
  exit 0
fi
if [ "$RESULT_STATUS" = "bad-state" ]; then
  MSG="🐕 watchdog: state file parse failed for ${TEAM} — repo=${REPO}"
  send_alert "$MSG"
  send_main_wake "$MSG"
  exit 0
fi

TERMINAL="$(python3 -c 'import json,sys; print("true" if json.load(sys.stdin).get("terminal") else "false")' <<<"$RESULT_JSON")"
STALE="$(python3 -c 'import json,sys; print("true" if json.load(sys.stdin).get("stale") else "false")' <<<"$RESULT_JSON")"
REVIEW_RUNNING_FOR_HANDOFF="$(python3 -c 'import json,sys; print("true" if json.load(sys.stdin).get("reviewRunningForHandoff") else "false")' <<<"$RESULT_JSON")"
REVIEW_COMPLETE_FOR_HANDOFF="$(python3 -c 'import json,sys; print("true" if json.load(sys.stdin).get("reviewCompleteForHandoff") else "false")' <<<"$RESULT_JSON")"
WATCHDOG_COOLDOWN_ACTIVE="$(python3 -c 'import json,sys; print("true" if json.load(sys.stdin).get("watchdogCooldownActive") else "false")' <<<"$RESULT_JSON")"
MONITOR_JOB_ID="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("monitorJobId") or "")' <<<"$RESULT_JSON")"
REVIEW_COMMAND="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("reviewCommand") or "")' <<<"$RESULT_JSON")"
HANDOFF_FILE_VALUE="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("handoffFile") or "")' <<<"$RESULT_JSON")"
STATE_FILE_VALUE="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("stateFile") or "")' <<<"$RESULT_JSON")"
LEADER_PANE_MISSING="$(python3 -c 'import json,sys; print("true" if json.load(sys.stdin).get("leaderPaneMissing") else "false")' <<<"$RESULT_JSON")"

# ── Independent recovery: leader pane missing but monitor stuck non-terminal ──
# This catches the case where monitor's escalation gate missed the condition
# (e.g., leader_pane_missing + in_progress > 0 before the gate fix).
# The watchdog forces terminal promotion and dispatches review independently.
if [ "$LEADER_PANE_MISSING" = true ] && [ "$TERMINAL" != true ] && [ "$WATCHDOG_COOLDOWN_ACTIVE" != true ]; then
  WATCHDOG_MANUAL_REVIEW_REASON="$(normalize_reason watchdog_leader_pane_missing_recovery)"
  MSG="🐕‍🦺 watchdog recovery: ${TEAM} leader pane 소실 감지 — monitor가 놓쳐서 watchdog이 직접 terminal 승격 + review dispatch 실행"
  send_alert "$MSG"
  send_main_wake "$MSG"
  # Write terminal handoff artifact that the monitor failed to create
  WATCHDOG_RECOVERY_STATE_PATCH="$(python3 - "$NOW_MS" "$NOW_ISO" "$WATCHDOG_MANUAL_REVIEW_REASON" <<'PY'
import json
import sys
now_ms, now_iso, manual_review_reason = sys.argv[1:4]
payload = {
    "terminal": True,
    "lastState": "blocked",
    "terminalReviewState": "manual-supervisor-review",
    "manualReviewRecommended": True,
    "manualReviewReason": manual_review_reason,
    "watchdogLastAlertKind": "leader-pane-missing-force-terminal",
    "watchdogLastAlertAtMs": int(now_ms),
    "watchdogLastAlertAt": now_iso,
}
print(json.dumps(payload, ensure_ascii=False))
PY
)"
  state_merge_file "$STATE_FILE_VALUE" omx-monitor-watchdog leader_pane_missing_recovery "$WATCHDOG_RECOVERY_STATE_PATCH" >/dev/null
  WATCHDOG_RECOVERY_HANDOFF_PATCH="$(python3 - "$NOW_MS" "$STATE_FILE_VALUE" "$TEAM" "$REPO" <<'PY'
import json
import sys
now_ms, state_file, team, repo = sys.argv[1:5]
payload = {
    "team": team,
    "repo": repo,
    "terminalState": "manual-supervisor-review",
    "sentAtMs": int(now_ms),
    "stateFile": state_file,
    "manualReviewRecommended": True,
    "source": "watchdog-leader-pane-missing-recovery",
}
print(json.dumps(payload, ensure_ascii=False))
PY
)"
  state_merge_file "$HANDOFF_FILE_VALUE" omx-monitor-watchdog leader_pane_missing_recovery "$WATCHDOG_RECOVERY_HANDOFF_PATCH" >/dev/null
  CMD=(bash "$REVIEW_DISPATCH" dispatch --team "$TEAM" --repo "$REPO" --handoff-file "$HANDOFF_FILE_VALUE" --state-file "$STATE_FILE_VALUE")
  if [ -n "$REVIEW_COMMAND" ]; then
    CMD+=(--review-command "$REVIEW_COMMAND")
  fi
  if [ "$DRY_RUN" = true ]; then
    printf '[dry-run] watchdog_leader_recovery=true review_dispatch='; printf '%q ' "${CMD[@]}"; printf '\n'
  else
    "${CMD[@]}"
  fi
  exit 0
fi

if [ "$TERMINAL" = true ] && [ "$REVIEW_COMPLETE_FOR_HANDOFF" = true ]; then
  mark_cleanup_objectives_done
  if [ "$DRY_RUN" = true ]; then
    echo "[dry-run] watchdog would remove itself because review completed for handoff"
  else
    RAW_CRON_LIST="$(openclaw cron list --all --json 2>/dev/null || true)"
    while IFS= read -r job_id; do
      [ -n "$job_id" ] || continue
      openclaw cron remove "$job_id" >/dev/null
    done < <(RAW_CRON_LIST_JSON="$RAW_CRON_LIST" python3 - "$JOB_NAME" <<'PY'
import json
import os
import sys
job_name = sys.argv[1]
try:
    data = json.loads(os.environ.get("RAW_CRON_LIST_JSON", ""))
except Exception:
    raise SystemExit(0)
for job in data.get("jobs", []):
    if job.get("name") == job_name:
        print(job.get("id", ""))
PY
)
  fi
  exit 0
fi

if [ "$TERMINAL" = true ] && [ "$REVIEW_RUNNING_FOR_HANDOFF" = true ]; then
  if [ "$DRY_RUN" = true ]; then
    echo "[dry-run] watchdog sees review already running for current handoff; keeping watchdog armed"
  fi
  exit 0
fi

if [ "$TERMINAL" = true ] && [ "$REVIEW_COMPLETE_FOR_HANDOFF" != true ] && [ "$WATCHDOG_COOLDOWN_ACTIVE" != true ]; then
  MSG="🐕 watchdog: ${TEAM} terminal인데 review 없음 — dedicated review dispatch 실행"
  send_alert "$MSG"
  send_main_wake "$MSG"
  CMD=(bash "$REVIEW_DISPATCH" dispatch --team "$TEAM" --repo "$REPO" --handoff-file "$HANDOFF_FILE_VALUE" --state-file "$STATE_FILE_VALUE")
  if [ -n "$REVIEW_COMMAND" ]; then
    CMD+=(--review-command "$REVIEW_COMMAND")
  fi
  if [ "$DRY_RUN" = true ]; then
    printf '[dry-run] review_dispatch='; printf '%q ' "${CMD[@]}"; printf '\n'
  else
    "${CMD[@]}"
  fi
  WATCHDOG_DISPATCH_PATCH="$(python3 - "$NOW_MS" "$NOW_ISO" <<'PY'
import json
import sys
now_ms, now_iso = sys.argv[1:3]
payload = {
    "watchdogLastAlertKind": "terminal-review-dispatch",
    "watchdogLastAlertAtMs": int(now_ms),
    "watchdogLastAlertAt": now_iso,
}
print(json.dumps(payload, ensure_ascii=False))
PY
)"
  state_merge_file "$STATE_FILE_VALUE" omx-monitor-watchdog terminal_review_dispatch "$WATCHDOG_DISPATCH_PATCH" >/dev/null
  exit 0
fi

if [ "$STALE" = true ] && [ "$WATCHDOG_COOLDOWN_ACTIVE" != true ]; then
  GAP_TEXT="$(python3 -c 'import json,sys; ms=json.load(sys.stdin).get("staleGapMs"); print("" if ms is None else f"{ms//1000}s")' <<<"$RESULT_JSON")"
  MSG="🐕 watchdog: ${TEAM} monitor stale (${GAP_TEXT} 초과) — monitor 강제 실행"
  send_alert "$MSG"
  send_main_wake "$MSG"
  if [ -n "$MONITOR_JOB_ID" ]; then
    if [ "$DRY_RUN" = true ]; then
      echo "[dry-run] would run cron job now: $MONITOR_JOB_ID"
    else
      openclaw cron run "$MONITOR_JOB_ID" >/dev/null || true
    fi
  fi
  WATCHDOG_STALE_PATCH="$(python3 - "$NOW_MS" "$NOW_ISO" <<'PY'
import json
import sys
now_ms, now_iso = sys.argv[1:3]
payload = {
    "watchdogLastAlertKind": "stale-monitor",
    "watchdogLastAlertAtMs": int(now_ms),
    "watchdogLastAlertAt": now_iso,
}
print(json.dumps(payload, ensure_ascii=False))
PY
)"
  state_merge_file "$STATE_FILE_VALUE" omx-monitor-watchdog stale_monitor_alert "$WATCHDOG_STALE_PATCH" >/dev/null
fi

#!/bin/bash
set -euo pipefail

WORKSPACE_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MONITOR_RUN="$WORKSPACE_ROOT/work/omx-monitor-run.sh"

ACTION="${1:-install}"
if [ $# -gt 0 ]; then
  shift
fi

TEAM=""
REPO="$(pwd)"
EVERY="3m"
JOB_NAME=""
CHAT_ID="-1000000000000"
TOPIC_ID="454"
REQUEST_SESSION_ID=""
REQUEST_SESSION_KEY=""
REQUEST_CHAT_ID=""
REQUEST_TOPIC_ID=""
MODEL="openai-codex/gpt-5.4"
THINKING="minimal"
TIMEOUT_SECONDS="120"
DRY_RUN=false
DISABLED=false
MAIN_WAKE=true

usage() {
  cat <<'EOF'
usage:
  omx-monitor-cron.sh install --team <team-name> [options]
  omx-monitor-cron.sh remove  --team <team-name> [options]

options:
  --team <name>          OMX team name (required)
  --repo <path>          Repo/cwd for `omx team status` (default: current dir)
  --every <duration>     Cron interval for install (default: 3m)
  --name <job-name>      Explicit cron job name (default: omx-monitor-<team>)
  --chat-id <id>         Telegram chat id for Bot API sendMessage (default: -1000000000000)
  --topic-id <id>        Telegram forum topic id / message_thread_id (default: 454)
  --request-session-id <id>  Requesting PiPi session id for review-complete handoff
  --request-session-key <k>  Requesting PiPi session key for review-complete handoff
  --request-chat-id <id>     Request-origin chat id for non-alert topic notifications
  --request-topic-id <id>    Request-origin forum topic id for non-alert topic notifications
  --model <model>        Cron agent model (default: openai-codex/gpt-5.4)
  --thinking <level>     Cron agent thinking level (default: minimal)
  --timeout-seconds <n>  Cron agent timeout (default: 120)
  --disabled             Create the cron disabled (install only)
  --dry-run              Print planned operations without changing cron jobs
  --no-main-wake         Do not emit main-session wake system events on terminal states
  -h, --help             Show help

behavior:
  - install removes same-name jobs first (avoid cron update enabled-reset bug)
  - created cron uses current-session agentTurn + no delivery
  - runtime reporting is delegated to work/omx-monitor-run.sh
  - terminal states wake the main session by default unless `--no-main-wake` is set
EOF
}

sanitize_name() {
  printf '%s' "$1" \
    | tr '[:upper:]' '[:lower:]' \
    | sed -E 's/[^a-z0-9._-]+/-/g; s/^-+//; s/-+$//; s/-{2,}/-/g'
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
    --every)
      EVERY="${2:-}"
      shift 2
      ;;
    --name)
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
    --request-session-id)
      REQUEST_SESSION_ID="${2:-}"
      shift 2
      ;;
    --request-session-key)
      REQUEST_SESSION_KEY="${2:-}"
      shift 2
      ;;
    --request-chat-id)
      REQUEST_CHAT_ID="${2:-}"
      shift 2
      ;;
    --request-topic-id)
      REQUEST_TOPIC_ID="${2:-}"
      shift 2
      ;;
    --model)
      MODEL="${2:-}"
      shift 2
      ;;
    --thinking)
      THINKING="${2:-}"
      shift 2
      ;;
    --timeout-seconds)
      TIMEOUT_SECONDS="${2:-}"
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
    --disabled)
      DISABLED=true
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

if [ ! -d "$REPO" ]; then
  echo "repo not found: $REPO" >&2
  exit 1
fi

if [ -z "$JOB_NAME" ]; then
  JOB_NAME="omx-monitor-$(sanitize_name "$TEAM")"
fi

find_job_ids() {
  local raw
  raw="$(openclaw cron list --all --json 2>/dev/null || true)"
  if [ -z "$raw" ]; then
    return 0
  fi
  RAW_JSON="$raw" python3 - "$JOB_NAME" <<'PY'
import json
import os
import sys
job_name = sys.argv[1]
try:
    data = json.loads(os.environ.get("RAW_JSON", ""))
except Exception:
    raise SystemExit(0)
for job in data.get("jobs", []):
    if job.get("name") == job_name:
        print(job.get("id", ""))
PY
}

remove_jobs() {
  while IFS= read -r job_id; do
    if [ -z "$job_id" ]; then
      continue
    fi
    if [ "$DRY_RUN" = true ]; then
      echo "[dry-run] would remove cron job: $job_id ($JOB_NAME)"
    else
      openclaw cron remove "$job_id" >/dev/null
      echo "removed cron job: $job_id ($JOB_NAME)"
    fi
  done < <(find_job_ids)
  return 0
}

case "$ACTION" in
  remove)
    remove_jobs
    exit 0
    ;;
  install)
    ;;
  *)
    echo "unsupported action: $ACTION" >&2
    usage >&2
    exit 1
    ;;
esac

remove_jobs

CMD=(bash "$MONITOR_RUN" --team "$TEAM" --repo "$REPO" --job-name "$JOB_NAME" --chat-id "$CHAT_ID" --topic-id "$TOPIC_ID")
if [ -n "$REQUEST_SESSION_ID" ]; then
  CMD+=(--request-session-id "$REQUEST_SESSION_ID")
fi
if [ -n "$REQUEST_SESSION_KEY" ]; then
  CMD+=(--request-session-key "$REQUEST_SESSION_KEY")
fi
if [ -n "$REQUEST_CHAT_ID" ]; then
  CMD+=(--request-chat-id "$REQUEST_CHAT_ID")
fi
if [ -n "$REQUEST_TOPIC_ID" ]; then
  CMD+=(--request-topic-id "$REQUEST_TOPIC_ID")
fi
if [ "$MAIN_WAKE" != true ]; then
  CMD+=(--no-main-wake)
fi
printf -v CMD_STR '%q ' "${CMD[@]}"
MESSAGE=$(cat <<EOF
Run this exact shell command on the host and do not rewrite the monitoring message manually:

${CMD_STR% }

The script already applies the local OMX monitor guard, sends Bot API delivery to the alert topic, and removes the cron on terminal states.
EOF
)

if [ "$DRY_RUN" = true ]; then
  echo "[dry-run] action=install"
  echo "[dry-run] name=$JOB_NAME"
  echo "[dry-run] every=$EVERY"
  echo "[dry-run] repo=$REPO"
  echo "[dry-run] model=$MODEL thinking=$THINKING timeout_seconds=$TIMEOUT_SECONDS disabled=$DISABLED main_wake=$MAIN_WAKE"
  echo
  echo "$MESSAGE"
  exit 0
fi

ADD_CMD=(openclaw cron add --json --name "$JOB_NAME" --every "$EVERY" --session current --light-context --no-deliver --model "$MODEL" --thinking "$THINKING" --timeout-seconds "$TIMEOUT_SECONDS" --message "$MESSAGE")
if [ "$DISABLED" = true ]; then
  ADD_CMD+=(--disabled)
fi

ADD_OUTPUT="$("${ADD_CMD[@]}")"
JOB_ID="$(ADD_OUTPUT_RAW="$ADD_OUTPUT" python3 - <<'PY'
import json
import os
obj = json.loads(os.environ.get("ADD_OUTPUT_RAW", "{}"))
job = obj.get("job") if isinstance(obj, dict) else None
if isinstance(job, dict) and job.get("id"):
    print(job.get("id"))
elif isinstance(obj, dict) and obj.get("id"):
    print(obj.get("id"))
elif isinstance(obj, dict) and obj.get("jobId"):
    print(obj.get("jobId"))
PY
)"
if [ -z "$JOB_ID" ]; then
  echo "failed to read created job id" >&2
  echo "$ADD_OUTPUT" >&2
  exit 1
fi

VERIFY_OUTPUT="$(openclaw cron list --all --json)"
VERIFY_OUTPUT_RAW="$VERIFY_OUTPUT" python3 - "$JOB_ID" <<'PY'
import json
import os
import sys
job_id = sys.argv[1]
data = json.loads(os.environ.get("VERIFY_OUTPUT_RAW", "{}"))
for job in data.get("jobs", []):
    if job.get("id") == job_id:
        print(json.dumps({
            "id": job.get("id"),
            "name": job.get("name"),
            "enabled": job.get("enabled"),
            "nextRunAtMs": job.get("state", {}).get("nextRunAtMs"),
        }, ensure_ascii=False))
        raise SystemExit(0)
raise SystemExit(1)
PY

echo "installed omx monitor cron: $JOB_ID ($JOB_NAME) main_wake=$MAIN_WAKE"

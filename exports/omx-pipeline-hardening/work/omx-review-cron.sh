#!/bin/bash
set -euo pipefail

WORKSPACE_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REVIEW_RUNNER="$WORKSPACE_ROOT/work/omx-terminal-review.sh"

ACTION="${1:-dispatch}"
if [ $# -gt 0 ]; then
  shift
fi

TEAM=""
REPO="$(pwd)"
HANDOFF_FILE=""
STATE_FILE=""
REVIEW_COMMAND=""
AT="+5s"
JOB_NAME=""
MODEL="openai-codex/gpt-5.4"
THINKING="minimal"
TIMEOUT_SECONDS="1800"
DRY_RUN=false

usage() {
  cat <<'EOF'
usage:
  omx-review-cron.sh dispatch --team <team> [options]
  omx-review-cron.sh remove   --team <team> [options]

options:
  --team <name>          OMX team name (required)
  --repo <path>          Repo/cwd for review runner (default: current dir)
  --handoff-file <path>  Terminal handoff json
  --state-file <path>    Monitor state json
  --review-command <cmd> Exact review command (optional; inferred from handoff/state)
  --at <when>            One-shot schedule for dispatch (default: +5s)
  --name <job-name>      Explicit cron job name (default: omx-review-<team>)
  --model <model>        Cron agent model (default: openai-codex/gpt-5.4)
  --thinking <level>     Cron agent thinking level (default: minimal)
  --timeout-seconds <n>  Cron agent timeout (default: 1800)
  --dry-run              Print planned action without changing cron jobs
  -h, --help             Show help
EOF
}

sanitize_name() {
  printf '%s' "$1" \
    | tr '[:upper:]' '[:lower:]' \
    | sed -E 's/[^a-z0-9._-]+/-/g; s/^-+//; s/-+$//; s/-{2,}/-/g'
}

json_field() {
  python3 - "$1" "$2" <<'PY'
import json
import pathlib
import sys
path = pathlib.Path(sys.argv[1])
key = sys.argv[2]
if not path.exists():
    raise SystemExit(0)
try:
    payload = json.loads(path.read_text())
except Exception:
    raise SystemExit(0)
value = payload.get(key)
if value is None:
    raise SystemExit(0)
print(value)
PY
}

epoch_ms() {
  python3 - <<'PY'
import time
print(int(time.time() * 1000))
PY
}

resolve_at_arg() {
  python3 - "$1" <<'PY'
import datetime
import re
import sys
text = sys.argv[1].strip()
match = re.fullmatch(r'\+(\d+)(s|m|h)', text)
if not match:
    print(text)
    raise SystemExit(0)
value = int(match.group(1))
unit = match.group(2)
seconds = value * {'s': 1, 'm': 60, 'h': 3600}[unit]
dt = datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(seconds=seconds)
print(dt.isoformat(timespec='seconds'))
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
    [ -n "$job_id" ] || continue
    if [ "$DRY_RUN" = true ]; then
      echo "[dry-run] would remove review cron: $job_id ($JOB_NAME)"
    else
      openclaw cron remove "$job_id" >/dev/null
      echo "removed review cron: $job_id ($JOB_NAME)"
    fi
  done < <(find_job_ids)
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
    --handoff-file)
      HANDOFF_FILE="${2:-}"
      shift 2
      ;;
    --state-file)
      STATE_FILE="${2:-}"
      shift 2
      ;;
    --review-command)
      REVIEW_COMMAND="${2:-}"
      shift 2
      ;;
    --at)
      AT="${2:-}"
      shift 2
      ;;
    --name)
      JOB_NAME="${2:-}"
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

if [ -z "$JOB_NAME" ]; then
  JOB_NAME="omx-review-$(sanitize_name "$TEAM")"
fi

if [ -n "$HANDOFF_FILE" ] && [ -z "$REVIEW_COMMAND" ]; then
  REVIEW_COMMAND="$(json_field "$HANDOFF_FILE" reviewCommand || true)"
fi
if [ -n "$STATE_FILE" ] && [ -z "$REVIEW_COMMAND" ]; then
  REVIEW_COMMAND="$(json_field "$STATE_FILE" reviewCommand || true)"
fi
if [ -z "$REVIEW_COMMAND" ]; then
  REVIEW_COMMAND="bash $REVIEW_RUNNER --team '$TEAM' --repo '$REPO'"
  if [ -n "$HANDOFF_FILE" ]; then
    REVIEW_COMMAND="$REVIEW_COMMAND --handoff-file '$HANDOFF_FILE'"
  fi
  if [ -n "$STATE_FILE" ]; then
    REVIEW_COMMAND="$REVIEW_COMMAND --state-file '$STATE_FILE'"
  fi
fi

case "$ACTION" in
  remove)
    remove_jobs
    exit 0
    ;;
  dispatch)
    ;;
  *)
    echo "unsupported action: $ACTION" >&2
    usage >&2
    exit 1
    ;;
esac

remove_jobs

printf -v REVIEW_CMD_STR '%s' "$REVIEW_COMMAND"
AT_VALUE="$(resolve_at_arg "$AT")"
MESSAGE=$(cat <<EOF
Run this exact shell command on the host and do not rewrite it manually:

${REVIEW_CMD_STR}

This review command is idempotent for the same terminal handoff. If the review run file already shows running/success for that handoff, exit quietly.
EOF
)

if [ "$DRY_RUN" = true ]; then
  echo "[dry-run] action=dispatch"
  echo "[dry-run] name=$JOB_NAME"
  echo "[dry-run] at=$AT resolved_at=$AT_VALUE"
  echo "[dry-run] repo=$REPO"
  echo "[dry-run] model=$MODEL thinking=$THINKING timeout_seconds=$TIMEOUT_SECONDS"
  echo
  echo "$MESSAGE"
  exit 0
fi

ADD_CMD=(openclaw cron add --json --name "$JOB_NAME" --at "$AT_VALUE" --delete-after-run --session current --light-context --no-deliver --model "$MODEL" --thinking "$THINKING" --timeout-seconds "$TIMEOUT_SECONDS" --message "$MESSAGE")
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
  echo "failed to read created review job id" >&2
  echo "$ADD_OUTPUT" >&2
  exit 1
fi

REQUESTED_AT_MS="$(epoch_ms)"
REQUESTED_AT_ISO="$(iso_from_ms "$REQUESTED_AT_MS")"
if [ -n "$STATE_FILE" ] && [ -f "$STATE_FILE" ]; then
  python3 - "$STATE_FILE" "$JOB_NAME" "$JOB_ID" "$REQUESTED_AT_MS" "$REQUESTED_AT_ISO" "$AT" <<'PY'
import json
import pathlib
import sys
state_file, job_name, job_id, requested_at_ms, requested_at_iso, at_text = sys.argv[1:7]
path = pathlib.Path(state_file)
current = {}
if path.exists():
    try:
        current = json.loads(path.read_text())
    except Exception:
        current = {}
current.update({
    "reviewDispatchJobName": job_name,
    "reviewDispatchJobId": job_id,
    "reviewDispatchRequestedAtMs": int(requested_at_ms),
    "reviewDispatchRequestedAt": requested_at_iso,
    "reviewDispatchAt": at_text,
})
path.write_text(json.dumps(current, ensure_ascii=False, indent=2) + "\n")
PY
fi

echo "dispatched omx review cron: $JOB_ID ($JOB_NAME)"

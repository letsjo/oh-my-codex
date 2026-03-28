#!/usr/bin/env bash
# omx-pipeline.sh — OMX Closed-Loop Pipeline v2
# Usage:
#   bash work/omx-pipeline.sh preflight [OPTIONS]
#   bash work/omx-pipeline.sh launch [OPTIONS]
#   bash work/omx-pipeline.sh status --pipeline <id>
#   bash work/omx-pipeline.sh abort  --pipeline <id>
#   bash work/omx-pipeline.sh supervisor-review --pipeline <id> --repo <path> [--decision pass|retry|escalate|auto]
#
# Options (launch):
#   --repo <path>              Target repo (required)
#   --objective-file <path>    Objective markdown file (required)
#   --workers <N>              Number of workers (default: 2)
#   --worker-role <role>       Worker role (default: executor)
#   --prompt <text>            Task prompt (or --prompt-file)
#   --prompt-file <path>       Task prompt from file
#   --max-retries <N>          Max retry attempts (default: 2)
#   --timeout-minutes <N>      Total pipeline timeout (default: 60)
#   --monitor-every <interval> Monitor cadence (default: 30s)
#   --report-topic <id>        Final report topic (default: 454 alarm)
#   --progress-topic <id>      Progress report topic (default: 454 alarm)
#   --alerts <on|off>          Enable/disable progress alerts (default: on)
#   --report-to <pipi|alarm>   Final report target (default: alarm)
#                              pipi = sessions_send to calling session
#                              alarm = Bot API to alarm topic
#   --review-model <model>     Review agent model (default: openai-codex/gpt-5.4)
#   --review-thinking <level>  Review thinking level (default: xhigh)
#   --supervisor-mode <mode>   auto|manual|hybrid (default: hybrid)
#   --reference-docs <paths>   Comma-separated reference doc paths for review
#   --branch <name>            Git branch to work on (auto-created if not exists)
#   --launch-profile <name>    default|validation-selftest (default: default)
#   --allow-validation-fanout  Allow workers>1 for validation-selftest launches
#   --dry-run                  Print config without launching
#   --allow-dirty-repo         Skip dirty repo check
#   --skip-preflight           Skip all preflight checks
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
WORKSPACE_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
STATE_HELPER="${SCRIPT_DIR}/omx-state-update.py"
REPORT_SCRIPT="${OMX_PIPELINE_REPORT_SCRIPT:-${SCRIPT_DIR}/omx-pipeline-report.sh}"
RETRY_SCRIPT="${OMX_PIPELINE_RETRY_SCRIPT:-${SCRIPT_DIR}/omx-pipeline-retry.sh}"

# ── defaults ──
ACTION="${1:-help}"
shift 2>/dev/null || true

REPO=""
OBJECTIVE_FILE=""
WORKERS=2
WORKER_ROLE="executor"
PROMPT=""
PROMPT_FILE=""
MAX_RETRIES=2
TIMEOUT_MINUTES=60
MONITOR_EVERY="30s"
REPORT_TOPIC="454"
PROGRESS_TOPIC="454"
ALERTS="on"
REPORT_TO="alarm"
REVIEW_MODEL="openai-codex/gpt-5.4"
REVIEW_THINKING="xhigh"
SUPERVISOR_MODE="hybrid"
REFERENCE_DOCS=""
BRANCH=""
LAUNCH_PROFILE="default"
ALLOW_VALIDATION_FANOUT=false
DRY_RUN=false
ALLOW_DIRTY_REPO=false
SKIP_PREFLIGHT=false
PIPELINE_ID=""
SUPERVISOR_DECISION="auto"

# ── parse args ──
while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo) REPO="$2"; shift 2;;
    --objective-file) OBJECTIVE_FILE="$2"; shift 2;;
    --workers) WORKERS="$2"; shift 2;;
    --worker-role) WORKER_ROLE="$2"; shift 2;;
    --prompt) PROMPT="$2"; shift 2;;
    --prompt-file) PROMPT_FILE="$2"; shift 2;;
    --max-retries) MAX_RETRIES="$2"; shift 2;;
    --timeout-minutes) TIMEOUT_MINUTES="$2"; shift 2;;
    --monitor-every) MONITOR_EVERY="$2"; shift 2;;
    --report-topic) REPORT_TOPIC="$2"; shift 2;;
    --progress-topic) PROGRESS_TOPIC="$2"; shift 2;;
    --alerts) ALERTS="$2"; shift 2;;
    --report-to) REPORT_TO="$2"; shift 2;;
    --review-model) REVIEW_MODEL="$2"; shift 2;;
    --review-thinking) REVIEW_THINKING="$2"; shift 2;;
    --supervisor-mode) SUPERVISOR_MODE="$2"; shift 2;;
    --reference-docs) REFERENCE_DOCS="$2"; shift 2;;
    --branch) BRANCH="$2"; shift 2;;
    --launch-profile) LAUNCH_PROFILE="$2"; shift 2;;
    --allow-validation-fanout) ALLOW_VALIDATION_FANOUT=true; shift;;
    --dry-run) DRY_RUN=true; shift;;
    --allow-dirty-repo) ALLOW_DIRTY_REPO=true; shift;;
    --skip-preflight) SKIP_PREFLIGHT=true; shift;;
    --pipeline) PIPELINE_ID="$2"; shift 2;;
    --decision) SUPERVISOR_DECISION="$2"; shift 2;;
    *) echo "Unknown option: $1" >&2; exit 1;;
  esac
done

# ── helpers ──
generate_pipeline_id() {
  local timestamp
  timestamp="$(date +%Y%m%d-%H%M%S)"
  local short_hash
  short_hash="$(head -c 4 /dev/urandom | xxd -p | head -c 6)"
  echo "pipeline-${timestamp}-${short_hash}"
}

get_pipeline_dir() {
  local pid="$1"
  echo "${REPO}/.omx/state/pipeline/${pid}"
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

state_get_field() {
  local file="$1" field="$2"
  python3 - "$file" "$field" <<'PY'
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

state_merge_file() {
  local file="$1" writer="$2" reason="$3" patch_json="$4"
  shift 4 || true
  python3 "$STATE_HELPER" merge \
    --file "$file" \
    --writer "$writer" \
    --reason "$reason" \
    --patch-json "$patch_json" \
    "$@"
}

state_transition_file() {
  local file="$1" writer="$2" reason="$3" to_status="$4"
  local patch_json='{}'
  if [[ $# -ge 5 ]]; then
    patch_json="$5"
  fi
  shift 5 || true
  python3 "$STATE_HELPER" transition \
    --file "$file" \
    --writer "$writer" \
    --reason "$reason" \
    --to-status "$to_status" \
    --status-owner "$writer" \
    --status-reason "$reason" \
    --patch-json "$patch_json" \
    "$@"
}

state_event_once_file() {
  local file="$1" writer="$2" reason="$3" event_key="$4" payload_json="${5:-{}}"
  shift 5 || true
  python3 "$STATE_HELPER" event-once \
    --file "$file" \
    --writer "$writer" \
    --reason "$reason" \
    --event-key "$event_key" \
    --event-payload-json "$payload_json" \
    "$@"
}

state_result_changed() {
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

extract_team_name_from_launch_output() {
  python3 - <<'PY'
import json, os, re, sys
text = os.environ.get('TEAM_OUTPUT_RAW', '')
text = text.replace('\r', '')
team = ''
source = 'none'
for raw in text.splitlines():
    line = raw.strip()
    if not line:
        continue
    m = re.search(r'Team started:\s*([A-Za-z0-9][A-Za-z0-9-]*)', line)
    if m:
        team = m.group(1)
        source = 'pane_team_started'
        break
for raw in text.splitlines():
    if team:
        break
    line = raw.strip()
    m = re.search(r'\bteam=([A-Za-z0-9][A-Za-z0-9-]*)\b', line)
    if m:
        team = m.group(1)
        source = 'pane_team_eq'
        break
for raw in text.splitlines():
    if team:
        break
    line = raw.strip()
    m = re.search(r'leader_check:\s*omx\s+team\s+status\s+([A-Za-z0-9][A-Za-z0-9-]*)', line)
    if m:
        team = m.group(1)
        source = 'pane_leader_check'
        break
print(json.dumps({'team': team, 'source': source}, ensure_ascii=False))
PY
}

run_preflight() {
  local show_success="${1:-false}"

  if [[ -z "$REPO" ]]; then echo "❌ --repo required" >&2; return 1; fi
  if [[ -z "$OBJECTIVE_FILE" ]]; then echo "❌ --objective-file required" >&2; return 1; fi
  if [[ -z "$PROMPT" && -z "$PROMPT_FILE" ]]; then echo "❌ --prompt or --prompt-file required" >&2; return 1; fi

  REPO="$(cd "$REPO" && pwd)"
  if [[ ! -d "$REPO/.git" && ! -f "$REPO/.git" ]]; then
    echo "❌ repo is not a git working tree: $REPO" >&2
    echo "   대응: 실제 레포 또는 scratch repo 경로를 --repo 로 넘기세요." >&2
    return 1
  fi
  if [[ ! -f "$OBJECTIVE_FILE" ]]; then
    echo "❌ objective file not found: $OBJECTIVE_FILE" >&2
    echo "   대응: --objective-file 경로를 다시 확인하세요." >&2
    return 1
  fi
  OBJECTIVE_FILE="$(cd "$(dirname "$OBJECTIVE_FILE")" && pwd)/$(basename "$OBJECTIVE_FILE")"

  local resolved_prompt_file=""
  if [[ -n "$PROMPT_FILE" ]]; then
    if [[ ! -f "$PROMPT_FILE" ]]; then
      echo "❌ prompt file not found: $PROMPT_FILE" >&2
      echo "   대응: --prompt-file 경로를 다시 확인하세요." >&2
      return 1
    fi
    resolved_prompt_file="$(cd "$(dirname "$PROMPT_FILE")" && pwd)/$(basename "$PROMPT_FILE")"
    PROMPT="$(cat "$PROMPT_FILE")"
    PROMPT_FILE="$resolved_prompt_file"
  fi

  if [[ -z "${TMUX:-}" ]]; then
    echo "❌ tmux session required for OMX pipeline launch" >&2
    echo "   대응: 먼저 tmux 세션을 만든 뒤 그 안에서 preflight/launch 하세요." >&2
    echo "   예: tmux new-session -s omx-pipeline -c '$REPO'" >&2
    return 1
  fi

  if [[ "$SKIP_PREFLIGHT" != "true" ]]; then
    if [[ "$ALLOW_DIRTY_REPO" != "true" ]]; then
      local dirty
      dirty="$(cd "$REPO" && git status --porcelain 2>/dev/null || true)"
      if [[ -n "$dirty" ]]; then
        echo "❌ Repo is dirty. Use --allow-dirty-repo to override." >&2
        echo "   대응: git status --porcelain 로 변경점을 확인하고 clean/scratch repo에서 다시 실행하세요." >&2
        return 1
      fi
    fi
    if ! (cd "$REPO" && git symbolic-ref HEAD >/dev/null 2>&1); then
      echo "❌ Detached HEAD in $REPO" >&2
      echo "   대응: 브랜치로 checkout 후 다시 시도하세요. 예: git switch dev" >&2
      return 1
    fi
  fi

  if [[ "$show_success" == "true" ]]; then
    echo "✅ OMX pipeline preflight passed"
    echo "   repo: $REPO"
    echo "   objective: $OBJECTIVE_FILE"
    if [[ -n "$PROMPT_FILE" ]]; then
      echo "   prompt-file: $PROMPT_FILE"
    else
      echo "   prompt: inline"
    fi
    echo "   monitor-every: $MONITOR_EVERY"
    echo "   supervisor-mode: $SUPERVISOR_MODE"
  fi
  return 0
}

# ── launch ──
do_launch() {
  run_preflight false

  # generate pipeline ID
  PIPELINE_ID="$(generate_pipeline_id)"
  local pipeline_dir
  pipeline_dir="$(get_pipeline_dir "$PIPELINE_ID")"
  mkdir -p "${pipeline_dir}/attempt-1"

  # record base commit
  local base_commit
  base_commit="$(cd "$REPO" && git rev-parse HEAD)"

  # derive objective policy hints
  local objective_class allow_noop_pass prompt_source
  read -r objective_class allow_noop_pass <<EOF
$(OBJECTIVE_FILE_ENV="$OBJECTIVE_FILE" python3 - <<'PY'
import os
from pathlib import Path
objective_path = Path(os.environ['OBJECTIVE_FILE_ENV'])
text = objective_path.read_text()
objective_class = 'implementation'
allow_noop = 'false'
for raw in text.splitlines():
    line = raw.strip()
    lower = line.lower()
    if lower.startswith(('- objective_class:', '- objective class:', 'objective_class:', 'objective class:', 'objectiveclass:')):
        objective_class = line.split(':', 1)[1].strip()
    if lower.startswith(('- allow_noop_pass:', '- allow noop pass:', 'allow_noop_pass:', 'allow noop pass:', 'allownooppass:')):
        allow_noop = line.split(':', 1)[1].strip().lower()
if 'selftest' in objective_path.name.lower() or 'validate the live omx pipeline wrapper path end-to-end' in text.lower():
    if objective_class == 'implementation':
        objective_class = 'validation-selftest'
    if allow_noop not in ('true', 'false'):
        allow_noop = 'true'
if allow_noop not in ('true', 'false'):
    allow_noop = 'false'
print(f"{objective_class} {allow_noop}")
PY
)
EOF

  prompt_source="inline"
  if [[ -n "$PROMPT_FILE" ]]; then
    prompt_source="prompt-file"
    if [[ "$PROMPT_FILE" == "$OBJECTIVE_FILE" ]]; then
      prompt_source="objective-file"
    fi
  fi

  case "$LAUNCH_PROFILE" in
    default|validation-selftest) ;;
    *) echo "❌ unsupported --launch-profile: $LAUNCH_PROFILE" >&2; exit 1 ;;
  esac

  if [[ "$LAUNCH_PROFILE" == "validation-selftest" ]]; then
    if [[ "$objective_class" != "validation-selftest" && "$objective_class" != "noop-safe" ]]; then
      echo "❌ validation-selftest launch-profile requires objectiveClass validation-selftest/noop-safe" >&2; exit 1
    fi
    if [[ "$allow_noop_pass" != "true" ]]; then
      echo "❌ validation-selftest launch-profile requires allowNoopPass=true" >&2; exit 1
    fi
    if [[ "$prompt_source" == "objective-file" ]]; then
      echo "❌ validation-selftest launch-profile forbids using objective file directly as launch prompt" >&2; exit 1
    fi
    if [[ "$WORKERS" -gt 1 && "$ALLOW_VALIDATION_FANOUT" != "true" ]]; then
      echo "❌ validation-selftest launch-profile defaults to workers=1; pass --allow-validation-fanout only if parallel fanout is intentional" >&2; exit 1
    fi
  fi

  # save config
  cat > "${pipeline_dir}/config.json" <<CONF
{
  "pipelineId": "${PIPELINE_ID}",
  "repo": "${REPO}",
  "objectiveFile": "${OBJECTIVE_FILE}",
  "objectiveClass": "${objective_class}",
  "allowNoopPass": ${allow_noop_pass},
  "workers": ${WORKERS},
  "workerRole": "${WORKER_ROLE}",
  "maxRetries": ${MAX_RETRIES},
  "timeoutMinutes": ${TIMEOUT_MINUTES},
  "monitorEvery": "${MONITOR_EVERY}",
  "reportTopic": "${REPORT_TOPIC}",
  "progressTopic": "${PROGRESS_TOPIC}",
  "alerts": "${ALERTS}",
  "reportTo": "${REPORT_TO}",
  "reviewModel": "${REVIEW_MODEL}",
  "reviewThinking": "${REVIEW_THINKING}",
  "supervisorMode": "${SUPERVISOR_MODE}",
  "referenceDocs": "${REFERENCE_DOCS}",
  "branch": "${BRANCH}",
  "launchProfile": "${LAUNCH_PROFILE}",
  "promptSource": "${prompt_source}",
  "baseCommit": "${base_commit}",
  "prompt": $(python3 -c "import json,sys;print(json.dumps(sys.argv[1]))" "$PROMPT"),
  "launchedAt": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "launchedAtLocal": "$(date +%Y-%m-%dT%H:%M:%S%z)"
}
CONF

  # init loop meta
  cat > "${pipeline_dir}/loop-meta.json" <<META
{
  "pipelineId": "${PIPELINE_ID}",
  "currentAttempt": 1,
  "maxRetries": ${MAX_RETRIES},
  "status": "launching",
  "statusOwner": "omx-pipeline",
  "statusReason": "launch_initialized",
  "attemptEpoch": 1,
  "reviewEpoch": 0,
  "supervisorEpoch": 0,
  "notificationState": {"events": {}},
  "verdictHistory": [],
  "startedAt": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "timeoutAt": "$(date -u -v+${TIMEOUT_MINUTES}M +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "+${TIMEOUT_MINUTES} minutes" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo "")"
}
META

  if [[ "$DRY_RUN" == "true" ]]; then
    echo "🔍 DRY RUN — pipeline config:"
    cat "${pipeline_dir}/config.json"
    echo ""
    echo "Pipeline ID: ${PIPELINE_ID}"
    echo "Pipeline dir: ${pipeline_dir}"
    return 0
  fi

  # save prompt to file for OMX
  local prompt_file="/tmp/omx-pipeline-prompt-${PIPELINE_ID}.txt"
  local team_output_file="/tmp/omx-pipeline-launch-output-${PIPELINE_ID}.txt"
  echo "$PROMPT" > "$prompt_file"

  # preflight: shut down existing active teams to avoid leader_session_conflict
  local existing_teams existing_team
  existing_teams="$(python3 - "$REPO" <<'PY'
import json, sys
from pathlib import Path
repo = Path(sys.argv[1])
seen = []
for p in sorted((repo / '.omx' / 'state' / 'pipeline').glob('pipeline-*/loop-meta.json')):
    try:
        data = json.loads(p.read_text())
    except Exception:
        continue
    team = data.get('currentTeam')
    if not team:
        continue
    if team not in seen:
        seen.append(team)
for team in seen:
    print(team)
PY
)"
  if [[ -n "$existing_teams" ]]; then
    while IFS= read -r existing_team; do
      [[ -z "$existing_team" ]] && continue
      echo "🧹 Preflight: shutting down existing team ${existing_team}"
      (cd "$REPO" && omx team shutdown "$existing_team" 2>/dev/null) || \
      (cd "$REPO" && omx team shutdown "$existing_team" --force 2>/dev/null) || true
    done <<< "$existing_teams"
    sleep 3
  fi

  # launch OMX team via tmux
  echo "🚀 Launching OMX team..."
  local tmx_session="omx-pipeline-${PIPELINE_ID}"
  tmux kill-session -t "$tmx_session" 2>/dev/null || true
  tmux new-session -d -s "$tmx_session" -c "$REPO" 2>&1 || {
    echo "❌ tmux session creation failed" >&2
    state_transition_file "${pipeline_dir}/loop-meta.json" omx-pipeline launch_tmux_failed failed '{"failReason":"tmux_failed"}' \
      --expect-status 'launching' \
      --noop-on-expect-mismatch \
      --noop-on-transition-reject >/dev/null || true
    exit 1
  }

  tmux send-keys -t "$tmx_session" "omx team ${WORKERS}:${WORKER_ROLE} \"\$(cat ${prompt_file})\"" Enter
  sleep 5

  # capture output and extract team name with layered fallback + short grace retry
  local team_output team_name detection_source state_team_name parsed_json capture_wait
  local test_fake_capture test_disable_state_fallback test_disable_recovery_helper
  test_fake_capture="${OMX_PIPELINE_TEST_FAKE_CAPTURE:-}"
  test_disable_state_fallback="${OMX_PIPELINE_TEST_DISABLE_DIRECT_STATE_FALLBACK:-0}"
  test_disable_recovery_helper="${OMX_PIPELINE_TEST_DISABLE_RECOVERY_HELPER:-0}"
  detection_source="unknown"
  team_name=""
  team_output=""
  for capture_wait in 0 1 2; do
    [[ "$capture_wait" -gt 0 ]] && sleep "$capture_wait"
    team_output="$(tmux capture-pane -t "$tmx_session" -p -J -S -260 2>/dev/null || echo "")"
    if [[ -n "$test_fake_capture" ]]; then
      team_output="$test_fake_capture"
    fi
    printf '%s\n' "$team_output" > "$team_output_file"
    parsed_json="$(TEAM_OUTPUT_RAW="$team_output" extract_team_name_from_launch_output)"
    team_name="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("team", ""))' "$parsed_json")"
    detection_source="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("source", "none"))' "$parsed_json")"
    if [[ -n "$team_name" ]]; then
      [[ "$capture_wait" -gt 0 && "$detection_source" == pane_* ]] && detection_source="${detection_source}_grace_retry"
      break
    fi
  done
  if [[ -z "$team_name" && "$test_disable_state_fallback" != "1" ]]; then
    state_team_name="$(cd "$REPO" && find .omx -type f \( -name 'team-state.json' -o -path '*/state.json' \) -print 2>/dev/null | while IFS= read -r p; do
      python3 - "$p" <<'PY'
import json,sys
p=sys.argv[1]
try:
    d=json.load(open(p))
    name=d.get('teamName') or d.get('team') or d.get('name') or ''
    if name:
        print(name)
except Exception:
    pass
PY
    done | tail -1)"
    if [[ -n "$state_team_name" ]]; then
      team_name="$state_team_name"
      detection_source="team_state_json"
    fi
  fi

  if [[ -z "$team_name" && "$test_disable_recovery_helper" != "1" ]]; then
    local recovery_json recovery_best recovery_source recovery_evidence
    if [[ -n "${OMX_PIPELINE_TEST_HELPER_DELAY_SEC:-}" ]]; then
      sleep "${OMX_PIPELINE_TEST_HELPER_DELAY_SEC}"
    fi
    recovery_json="$(bash "${SCRIPT_DIR}/omx-team-name-recovery.sh" --repo "$REPO" --pipeline-id "$PIPELINE_ID" --tmux-session "$tmx_session" --team-output-file "$team_output_file" 2>/dev/null || true)"
    recovery_best="$(python3 -c 'import json,sys
try:
 d=json.loads(sys.argv[1]); print((d.get("best") or {}).get("name", ""))
except Exception:
 print("")' "$recovery_json")"
    recovery_source="$(python3 -c 'import json,sys
try:
 d=json.loads(sys.argv[1]); print((d.get("best") or {}).get("source", ""))
except Exception:
 print("")' "$recovery_json")"
    recovery_evidence="$(python3 -c 'import json,sys
try:
 d=json.loads(sys.argv[1]); print((d.get("best") or {}).get("evidence", ""))
except Exception:
 print("")' "$recovery_json")"
    if [[ -n "$recovery_best" ]]; then
      team_name="$recovery_best"
      detection_source="recovery:${recovery_source}"
      echo "⚠️ team-name extraction failed on launch output; recovered via ${recovery_source}: ${team_name}" >&2
    fi
  fi

  if [[ -z "$team_name" ]]; then
    local should_auto_relaunch=false
    local relaunch_reason=""
    local omx_team_dir_count=0
    if [[ -d "$REPO/.omx/team" ]]; then
      omx_team_dir_count="$(find "$REPO/.omx/team" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')"
    fi
    if grep -Eqi 'leader_session_conflict|worktree_dirty|worktree_status_failed|preflight blocked' "$team_output_file" 2>/dev/null; then
      should_auto_relaunch=true
      relaunch_reason="launch_output_conflict_or_dirty_state"
    elif [[ "$omx_team_dir_count" -gt 0 && -s "$team_output_file" ]]; then
      should_auto_relaunch=true
      relaunch_reason="omx_team_dir_present_with_nonempty_launch_output"
    fi

    if [[ "$should_auto_relaunch" == "true" ]]; then
      echo "⚠️ team-name detection failed; attempting guarded cleanup + one relaunch" >&2
      bash "${SCRIPT_DIR}/omx-launch-recovery-cleanup.sh" --repo "$REPO" >/dev/null 2>&1 || true
      sleep 2

      local relaunch_session="omx-pipeline-${PIPELINE_ID}-relaunch1"
      tmux kill-session -t "$relaunch_session" 2>/dev/null || true
      tmux new-session -d -s "$relaunch_session" -c "$REPO" 2>&1 || true
      tmux send-keys -t "$relaunch_session" "omx team ${WORKERS}:${WORKER_ROLE} \"\$(cat ${prompt_file})\"" Enter
      sleep 6

      for capture_wait in 0 2 4 6; do
        [[ "$capture_wait" -gt 0 ]] && sleep "$capture_wait"
        team_output="$(tmux capture-pane -t "$relaunch_session" -p -J -S -260 2>/dev/null || echo "")"
        printf '%s\n' "$team_output" > "$team_output_file"
        parsed_json="$(TEAM_OUTPUT_RAW="$team_output" extract_team_name_from_launch_output)"
        team_name="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("team", ""))' "$parsed_json")"
        detection_source="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("source", "none"))' "$parsed_json")"
        if [[ -n "$team_name" ]]; then
          detection_source="${detection_source}_auto_relaunch"
          break
        fi
      done

      if [[ -z "$team_name" ]]; then
        recovery_json="$(bash "${SCRIPT_DIR}/omx-team-name-recovery.sh" --repo "$REPO" --pipeline-id "$PIPELINE_ID" --tmux-session "$relaunch_session" --team-output-file "$team_output_file" 2>/dev/null || true)"
        recovery_best="$(python3 -c 'import json,sys
try:
 d=json.loads(sys.argv[1]); print((d.get("best") or {}).get("name", ""))
except Exception:
 print("")' "$recovery_json")"
        recovery_source="$(python3 -c 'import json,sys
try:
 d=json.loads(sys.argv[1]); print((d.get("best") or {}).get("source", ""))
except Exception:
 print("")' "$recovery_json")"
        if [[ -n "$recovery_best" ]]; then
          team_name="$recovery_best"
          detection_source="recovery:${recovery_source}_auto_relaunch"
        fi
      fi

      state_merge_file "${pipeline_dir}/loop-meta.json" omx-pipeline launch_auto_recovery "{\"autoRecoveryAttempted\": true, \"autoRecoverySession\": \"${relaunch_session}\", \"autoRecoveryReason\": \"${relaunch_reason}\", \"autoRecoveryOriginalSession\": \"${tmx_session}\"}" >/dev/null || true
    fi
  fi

  if [[ -z "$team_name" ]]; then
    state_transition_file "${pipeline_dir}/loop-meta.json" omx-pipeline team_detection_failed failed "{\"failReason\": \"team_detection_failed\", \"launchDetectionSource\": \"none\", \"recoveryHint\": {\"tmuxSession\": \"${tmx_session}\", \"launchOutputFile\": \"${team_output_file}\", \"suggestedNextAction\": \"check tmux capture, .omx/team, git worktree list, then cleanup stale state before relaunch\"}}" \
      --expect-status 'launching' \
      --noop-on-expect-mismatch \
      --noop-on-transition-reject >/dev/null || true
    echo "❌ OMX team launched but team-name detection failed" >&2
    echo "   recovery hint: check ${team_output_file}, tmux session ${tmx_session}, .omx/team, and git worktree list" >&2
    exit 1
  fi

  echo "$team_name" > "${pipeline_dir}/attempt-1/team-name.txt"

  # update loop meta
  state_transition_file "${pipeline_dir}/loop-meta.json" omx-pipeline launch_team_detected monitoring "{\"currentTeam\": \"${team_name}\", \"launchDetectionSource\": \"${detection_source}\"}" \
    --expect-status 'launching' \
    --noop-on-expect-mismatch \
    --noop-on-transition-reject >/dev/null || true

  # register monitor cron
  echo "📡 Registering monitor cron (every ${MONITOR_EVERY})..."
  local monitor_cmd="bash ${SCRIPT_DIR}/omx-pipeline-monitor.sh --pipeline-id ${PIPELINE_ID} --repo ${REPO}"
  local job_name="pipeline-monitor-${PIPELINE_ID}"

  # remove existing if any
  openclaw cron rm "${job_name}" 2>/dev/null || true

  # parse interval to ms
  local interval_ms
  case "$MONITOR_EVERY" in
    *m) interval_ms=$(( ${MONITOR_EVERY%m} * 60000 ));;
    *s) interval_ms=$(( ${MONITOR_EVERY%s} * 1000 ));;
    *)  interval_ms=60000;;
  esac

  local cron_add_output cron_add_name cron_add_enabled cron_add_id cron_add_ok cron_check cron_verify_delay cron_list_output
  cron_add_output="$(openclaw cron add \
    --name "${job_name}" \
    --every "${MONITOR_EVERY}" \
    --session isolated \
    --no-deliver \
    --model "openai-codex/gpt-5.4" \
    --thinking minimal \
    --timeout-seconds 120 \
    --message "${monitor_cmd}" 2>/dev/null || true)"
  echo "$cron_add_output"

  cron_add_name="$(python3 -c 'import json,sys
try:
    d=json.loads(sys.stdin.read())
    print(d.get("name",""))
except Exception:
    print("")' <<< "$cron_add_output")"
  cron_add_enabled="$(python3 -c 'import json,sys
try:
    d=json.loads(sys.stdin.read())
    print("true" if d.get("enabled", False) else "false")
except Exception:
    print("false")' <<< "$cron_add_output")"
  cron_add_id="$(python3 -c 'import json,sys
try:
    d=json.loads(sys.stdin.read())
    print(d.get("id",""))
except Exception:
    print("")' <<< "$cron_add_output")"
  cron_add_ok=false
  if [[ -n "$cron_add_id" && "$cron_add_name" == "$job_name" && "$cron_add_enabled" == "true" ]]; then
    cron_add_ok=true
  else
    echo "⚠️ cron add verification via JSON was inconclusive" >&2
  fi

  # verify cron list with short grace retry (best-effort secondary confirmation)
  cron_check=0
  for cron_verify_delay in 0 1 2; do
    [[ "$cron_verify_delay" -gt 0 ]] && sleep "$cron_verify_delay"
    cron_list_output="$(openclaw cron list 2>/dev/null || true)"
    if grep -q "${job_name}" <<< "$cron_list_output"; then
      cron_check=1
      break
    fi
  done

  if [[ "$cron_add_ok" == "true" || "$cron_check" -gt 0 ]]; then
    echo "✅ Monitor cron registered: ${job_name}"
  else
    echo "⚠️ Monitor cron registration could not be confirmed automatically. Check manually." >&2
  fi

  # send launch notification
  if [[ "$ALERTS" == "on" ]]; then
    bot_send "$PROGRESS_TOPIC" "🚀 *OMX Pipeline 시작*
━━━━━━━━━━━━━━━━
📋 Pipeline: \`${PIPELINE_ID}\`
👷 Workers: ${WORKERS} × ${WORKER_ROLE}
🔄 Max retries: ${MAX_RETRIES}
⏱ Timeout: ${TIMEOUT_MINUTES}분
📡 모니터: ${MONITOR_EVERY} 주기
🎯 Team: \`${team_name}\`"
  fi

  echo ""
  echo "════════════════════════════════════════"
  echo "  OMX Pipeline Launched"
  echo "════════════════════════════════════════"
  echo "  Pipeline ID : ${PIPELINE_ID}"
  echo "  Team        : ${team_name}"
  echo "  Workers     : ${WORKERS} × ${WORKER_ROLE}"
  echo "  Monitor     : every ${MONITOR_EVERY}"
  echo "  Max retries : ${MAX_RETRIES}"
  echo "  Timeout     : ${TIMEOUT_MINUTES}m"
  echo "  Alerts      : ${ALERTS}"
  echo "  Report to   : ${REPORT_TO} (topic ${REPORT_TOPIC})"
  echo "  State dir   : ${pipeline_dir}"
  echo "════════════════════════════════════════"
}

# ── status ──
do_preflight() {
  run_preflight true
}

do_status() {
  if [[ -z "$PIPELINE_ID" ]]; then echo "❌ --pipeline required" >&2; exit 1; fi
  if [[ -z "$REPO" ]]; then
    # try to find from any pipeline dir
    echo "❌ --repo required for status" >&2; exit 1
  fi
  local pipeline_dir
  pipeline_dir="$(get_pipeline_dir "$PIPELINE_ID")"
  if [[ ! -f "${pipeline_dir}/loop-meta.json" ]]; then
    echo "❌ Pipeline not found: ${PIPELINE_ID}" >&2; exit 1
  fi
  echo "📊 Pipeline Status:"
  cat "${pipeline_dir}/loop-meta.json" | python3 -m json.tool
  echo ""
  echo "📋 Config:"
  cat "${pipeline_dir}/config.json" | python3 -m json.tool
}

# ── supervisor review ──
do_supervisor_review() {
  if [[ -z "$PIPELINE_ID" ]]; then echo "❌ --pipeline required" >&2; exit 1; fi
  if [[ -z "$REPO" ]]; then echo "❌ --repo required" >&2; exit 1; fi
  local pipeline_dir
  pipeline_dir="$(get_pipeline_dir "$PIPELINE_ID")"
  local config="${pipeline_dir}/config.json"
  local loop_meta="${pipeline_dir}/loop-meta.json"
  [[ -f "$config" && -f "$loop_meta" ]] || { echo "❌ Pipeline not found: ${PIPELINE_ID}" >&2; exit 1; }

  local current_status existing_decision current_supervisor_epoch
  current_status="$(python3 -c "import json; m=json.load(open('${loop_meta}')); print(m.get('status','unknown'))")"
  existing_decision="$(python3 -c "import json; m=json.load(open('${loop_meta}')); print(m.get('supervisorDecision',''))")"
  current_supervisor_epoch="$(python3 -c "import json; m=json.load(open('${loop_meta}')); print(int(m.get('supervisorEpoch',0) or 0))")"
  if [[ -n "$existing_decision" || "$current_status" =~ ^(completed|escalated|reported|retrying|aborted|timeout|completed-awaiting-report|escalated-awaiting-report)$ ]]; then
    echo "ℹ️ Supervisor review already resolved for ${PIPELINE_ID}: status=${current_status} decision=${existing_decision}"
    openclaw cron rm "pipeline-supervisor-runner-${PIPELINE_ID}" 2>/dev/null || true
    openclaw cron rm "pipeline-supervisor-ping-${PIPELINE_ID}" 2>/dev/null || true
    return 0
  fi

  local current_attempt attempt_dir handoff_json review_json
  current_attempt="$(python3 -c "import json;print(json.load(open('${loop_meta}')).get('currentAttempt',1))")"
  attempt_dir="${pipeline_dir}/attempt-${current_attempt}"
  handoff_json="${attempt_dir}/supervisor-handoff.json"
  review_json="${attempt_dir}/review-result.json"
  [[ -f "$handoff_json" ]] || { echo "❌ supervisor handoff missing: ${handoff_json}" >&2; exit 1; }
  [[ -f "$review_json" ]] || { echo "❌ review result missing: ${review_json}" >&2; exit 1; }

  local recommended review_verdict score fail_count commit_count final_decision supervisor_mode
  local test_exit lint_exit test_failed diff_stat warnings_count objective_pct changed_files_count quality_flags_json quality_flags_csv manual_required hard_fail noop_pass_applied objective_class allow_noop_pass
  recommended="$(python3 -c "import json;print(json.load(open('${handoff_json}')).get('recommendedAction','escalate'))")"
  review_verdict="$(python3 -c "import json;print(json.load(open('${review_json}')).get('verdict','fail'))")"
  score="$(python3 -c "import json;print(json.load(open('${review_json}')).get('score',0))")"
  fail_count="$(python3 -c "import json;print(len(json.load(open('${review_json}')).get('failReasons',[])))")"
  commit_count="$(python3 -c "import json;print(json.load(open('${review_json}')).get('commitCount',0))")"
  test_exit="$(python3 -c "import json;print(json.load(open('${review_json}')).get('testResults',{}).get('exitCode',1))")"
  lint_exit="$(python3 -c "import json;print(json.load(open('${review_json}')).get('lintResults',{}).get('exitCode',1))")"
  test_failed="$(python3 -c "import json;print(json.load(open('${review_json}')).get('testResults',{}).get('failed',0))")"
  diff_stat="$(python3 -c "import json;print(json.load(open('${review_json}')).get('diffStat',''))")"
  warnings_count="$(python3 -c "import json;print(len(json.load(open('${review_json}')).get('warnings',[])))")"
  objective_pct="$(python3 -c "import json;print(json.load(open('${review_json}')).get('objectiveCompletion',{}).get('completionPct',0))")"
  changed_files_count="$(python3 -c "import json;print(json.load(open('${review_json}')).get('changedFilesCount',0))")"
  quality_flags_json="$(python3 -c "import json;print(json.dumps(json.load(open('${review_json}')).get('qualityFlags',[])))")"
  quality_flags_csv="$(python3 -c "import json;print(','.join(json.load(open('${review_json}')).get('qualityFlags',[])))")"
  noop_pass_applied="$(python3 -c "import json;print('true' if json.load(open('${review_json}')).get('noopPassApplied', False) else 'false')")"
  objective_class="$(python3 -c "import json;print(json.load(open('${review_json}')).get('objectiveClass','implementation'))")"
  allow_noop_pass="$(python3 -c "import json;print('true' if json.load(open('${config}')).get('allowNoopPass', False) else 'false')")"
  supervisor_mode="$(python3 -c "import json;print(json.load(open('${config}')).get('supervisorMode','hybrid'))")"
  manual_required=false
  hard_fail=false

  echo "🧭 Supervisor review: pipeline=${PIPELINE_ID} attempt=${current_attempt} review=${review_verdict} score=${score} recommended=${recommended} failReasons=${fail_count} commits=${commit_count} testExit=${test_exit} lintExit=${lint_exit} testFailed=${test_failed} warnings=${warnings_count} objectivePct=${objective_pct} objectiveClass=${objective_class} noopPass=${noop_pass_applied}"

  final_decision="$SUPERVISOR_DECISION"
  if [[ "$final_decision" == "auto" ]]; then
    # hard fail gates
    if [[ "$test_exit" -ne 0 || "$lint_exit" -ne 0 || "$test_failed" -gt 0 ]]; then
      hard_fail=true
    fi
    if [[ "$noop_pass_applied" != "true" && ( "$commit_count" -le 0 || "$changed_files_count" -le 0 ) ]]; then
      hard_fail=true
    fi
    if [[ "$noop_pass_applied" != "true" && ( -z "$diff_stat" || "$diff_stat" == "(no diff stat)" ) ]]; then
      hard_fail=true
    fi

    # manual-required gates (hybrid/manual path)
    if [[ "$warnings_count" -ge 2 || "$objective_pct" -lt 80 || "$current_attempt" -ge 2 ]]; then
      manual_required=true
    fi
    if echo "$quality_flags_csv" | grep -qiE 'phase_guard_violation|attempt_scope_violation'; then
      hard_fail=true
    fi
    if echo "$quality_flags_csv" | grep -qiE 'debug_artifacts|objective_mismatch|broad_diff|weak_test_evidence'; then
      manual_required=true
    fi

    if [[ "$supervisor_mode" == "manual" ]]; then
      final_decision="manual"
    elif [[ "$hard_fail" == "true" ]]; then
      if [[ "$current_attempt" -ge "$(python3 -c "import json;print(json.load(open('${config}')).get('maxRetries',2))")" ]]; then
        final_decision="escalate"
      else
        final_decision="retry"
      fi
    elif [[ "$review_verdict" != "pass" ]]; then
      if [[ "$supervisor_mode" == "auto" ]]; then
        final_decision="escalate"
      else
        final_decision="manual"
      fi
    elif [[ "$supervisor_mode" == "hybrid" && "$manual_required" == "true" ]]; then
      final_decision="manual"
    else
      final_decision="pass"
    fi
  fi

  local supervisor_reviewed_at supervisor_reviewed_at_ms decision_basis_json patch_json transition_result decision_event_patch_json decision_event_key
  supervisor_reviewed_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  supervisor_reviewed_at_ms="$(python3 -c 'import time; print(int(time.time()*1000))')"
  decision_basis_json="$(REVIEW_VERDICT="$review_verdict" RECOMMENDED="$recommended" SCORE="$score" TEST_EXIT="$test_exit" LINT_EXIT="$lint_exit" TEST_FAILED="$test_failed" COMMIT_COUNT="$commit_count" WARNINGS_COUNT="$warnings_count" OBJECTIVE_PCT="$objective_pct" QUALITY_FLAGS_JSON="$quality_flags_json" DIFF_STAT="$diff_stat" SUPERVISOR_MODE_VALUE="$supervisor_mode" python3 - <<'PY'
import json, os
payload = {
    'reviewVerdict': os.environ['REVIEW_VERDICT'],
    'recommendedAction': os.environ['RECOMMENDED'],
    'score': int(os.environ['SCORE']),
    'testExit': int(os.environ['TEST_EXIT']),
    'lintExit': int(os.environ['LINT_EXIT']),
    'testFailed': int(os.environ['TEST_FAILED']),
    'commitCount': int(os.environ['COMMIT_COUNT']),
    'warningsCount': int(os.environ['WARNINGS_COUNT']),
    'objectiveCompletionPct': int(os.environ['OBJECTIVE_PCT']),
    'qualityFlags': json.loads(os.environ['QUALITY_FLAGS_JSON'] or '[]'),
    'diffStat': os.environ['DIFF_STAT'],
}
if os.environ.get('SUPERVISOR_MODE_VALUE'):
    payload['supervisorMode'] = os.environ['SUPERVISOR_MODE_VALUE']
print(json.dumps(payload, ensure_ascii=False))
PY
)"

  decision_event_key="supervisor_decision_${final_decision}_attempt_${current_attempt}_epoch_${current_supervisor_epoch}"
  decision_event_patch_json="$(SUPERVISOR_REVIEWED_AT="$supervisor_reviewed_at" SUPERVISOR_REVIEWED_AT_MS="$supervisor_reviewed_at_ms" CURRENT_ATTEMPT="$current_attempt" CURRENT_SUPERVISOR_EPOCH="$current_supervisor_epoch" FINAL_DECISION="$final_decision" DECISION_EVENT_KEY="$decision_event_key" python3 - <<'PY'
import json, os
payload = {
    'notificationState': {
        'events': {
            os.environ['DECISION_EVENT_KEY']: {
                'notifiedAt': os.environ['SUPERVISOR_REVIEWED_AT'],
                'notifiedAtMs': int(os.environ['SUPERVISOR_REVIEWED_AT_MS']),
                'attempt': int(os.environ['CURRENT_ATTEMPT']),
                'supervisorEpoch': int(os.environ['CURRENT_SUPERVISOR_EPOCH']),
                'decision': os.environ['FINAL_DECISION'],
                'decidedAt': os.environ['SUPERVISOR_REVIEWED_AT'],
                'decidedAtMs': int(os.environ['SUPERVISOR_REVIEWED_AT_MS']),
            }
        }
    }
}
print(json.dumps(payload, ensure_ascii=False))
PY
)"

  case "$final_decision" in
    pass)
      patch_json="$(SUPERVISOR_REVIEWED_AT="$supervisor_reviewed_at" SUPERVISOR_REVIEWED_AT_MS="$supervisor_reviewed_at_ms" CURRENT_SUPERVISOR_EPOCH="$current_supervisor_epoch" DECISION_BASIS_JSON="$decision_basis_json" python3 - <<'PY'
import json, os
patch = {
    'finalStatus': 'completed',
    'supervisorDecision': 'pass',
    'supervisorReviewedAt': os.environ['SUPERVISOR_REVIEWED_AT'],
    'supervisorDecisionAt': os.environ['SUPERVISOR_REVIEWED_AT'],
    'supervisorDecisionAtMs': int(os.environ['SUPERVISOR_REVIEWED_AT_MS']),
    'supervisorDecisionEpoch': int(os.environ['CURRENT_SUPERVISOR_EPOCH']),
    'supervisorDecisionBasis': json.loads(os.environ['DECISION_BASIS_JSON']),
}
print(json.dumps(patch, ensure_ascii=False))
PY
)"
      transition_result="$(state_transition_file "$loop_meta" omx-pipeline supervisor_pass completed-awaiting-report "$patch_json" \
        --expect-status 'awaiting_supervisor_review' \
        --expect-supervisor-epoch "$current_supervisor_epoch" \
        --noop-on-expect-mismatch \
        --noop-on-transition-reject)"
      if [[ "$(state_result_changed "$transition_result")" != "true" ]]; then
        echo "ℹ️ Supervisor pass became stale/no-op for ${PIPELINE_ID}; skipping duplicate side effects"
        return 0
      fi
      state_merge_file "$loop_meta" omx-pipeline supervisor_pass_recorded "$decision_event_patch_json" \
        --expect-status 'completed-awaiting-report' \
        --expect-supervisor-epoch "$current_supervisor_epoch" \
        --noop-on-expect-mismatch >/dev/null || true
      openclaw cron rm "pipeline-review-watchdog-${PIPELINE_ID}" 2>/dev/null || true
      openclaw cron rm "pipeline-supervisor-ping-${PIPELINE_ID}" 2>/dev/null || true
      openclaw cron rm "pipeline-supervisor-runner-${PIPELINE_ID}" 2>/dev/null || true
      bash "$REPORT_SCRIPT" --pipeline-id "$PIPELINE_ID" --repo "$REPO" --verdict pass
      ;;
    retry)
      patch_json="$(SUPERVISOR_REVIEWED_AT="$supervisor_reviewed_at" SUPERVISOR_REVIEWED_AT_MS="$supervisor_reviewed_at_ms" CURRENT_SUPERVISOR_EPOCH="$current_supervisor_epoch" DECISION_BASIS_JSON="$decision_basis_json" python3 - <<'PY'
import json, os
patch = {
    'supervisorDecision': 'retry',
    'supervisorReviewedAt': os.environ['SUPERVISOR_REVIEWED_AT'],
    'supervisorDecisionAt': os.environ['SUPERVISOR_REVIEWED_AT'],
    'supervisorDecisionAtMs': int(os.environ['SUPERVISOR_REVIEWED_AT_MS']),
    'supervisorDecisionEpoch': int(os.environ['CURRENT_SUPERVISOR_EPOCH']),
    'supervisorDecisionBasis': json.loads(os.environ['DECISION_BASIS_JSON']),
}
print(json.dumps(patch, ensure_ascii=False))
PY
)"
      transition_result="$(state_transition_file "$loop_meta" omx-pipeline supervisor_retry retrying "$patch_json" \
        --expect-status 'awaiting_supervisor_review' \
        --expect-supervisor-epoch "$current_supervisor_epoch" \
        --noop-on-expect-mismatch \
        --noop-on-transition-reject)"
      if [[ "$(state_result_changed "$transition_result")" != "true" ]]; then
        echo "ℹ️ Supervisor retry became stale/no-op for ${PIPELINE_ID}; skipping duplicate side effects"
        return 0
      fi
      state_merge_file "$loop_meta" omx-pipeline supervisor_retry_recorded "$decision_event_patch_json" \
        --expect-status 'retrying' \
        --expect-supervisor-epoch "$current_supervisor_epoch" \
        --noop-on-expect-mismatch >/dev/null || true
      openclaw cron rm "pipeline-review-watchdog-${PIPELINE_ID}" 2>/dev/null || true
      openclaw cron rm "pipeline-supervisor-ping-${PIPELINE_ID}" 2>/dev/null || true
      openclaw cron rm "pipeline-supervisor-runner-${PIPELINE_ID}" 2>/dev/null || true
      bash "$RETRY_SCRIPT" --pipeline-id "$PIPELINE_ID" --repo "$REPO"
      ;;
    escalate)
      patch_json="$(SUPERVISOR_REVIEWED_AT="$supervisor_reviewed_at" SUPERVISOR_REVIEWED_AT_MS="$supervisor_reviewed_at_ms" CURRENT_SUPERVISOR_EPOCH="$current_supervisor_epoch" DECISION_BASIS_JSON="$decision_basis_json" python3 - <<'PY'
import json, os
patch = {
    'finalStatus': 'escalated',
    'supervisorDecision': 'escalate',
    'supervisorReviewedAt': os.environ['SUPERVISOR_REVIEWED_AT'],
    'supervisorDecisionAt': os.environ['SUPERVISOR_REVIEWED_AT'],
    'supervisorDecisionAtMs': int(os.environ['SUPERVISOR_REVIEWED_AT_MS']),
    'supervisorDecisionEpoch': int(os.environ['CURRENT_SUPERVISOR_EPOCH']),
    'supervisorDecisionBasis': json.loads(os.environ['DECISION_BASIS_JSON']),
}
print(json.dumps(patch, ensure_ascii=False))
PY
)"
      transition_result="$(state_transition_file "$loop_meta" omx-pipeline supervisor_escalate escalated-awaiting-report "$patch_json" \
        --expect-status 'awaiting_supervisor_review' \
        --expect-supervisor-epoch "$current_supervisor_epoch" \
        --noop-on-expect-mismatch \
        --noop-on-transition-reject)"
      if [[ "$(state_result_changed "$transition_result")" != "true" ]]; then
        echo "ℹ️ Supervisor escalate became stale/no-op for ${PIPELINE_ID}; skipping duplicate side effects"
        return 0
      fi
      state_merge_file "$loop_meta" omx-pipeline supervisor_escalate_recorded "$decision_event_patch_json" \
        --expect-status 'escalated-awaiting-report' \
        --expect-supervisor-epoch "$current_supervisor_epoch" \
        --noop-on-expect-mismatch >/dev/null || true
      openclaw cron rm "pipeline-review-watchdog-${PIPELINE_ID}" 2>/dev/null || true
      openclaw cron rm "pipeline-supervisor-ping-${PIPELINE_ID}" 2>/dev/null || true
      openclaw cron rm "pipeline-supervisor-runner-${PIPELINE_ID}" 2>/dev/null || true
      bash "$REPORT_SCRIPT" --pipeline-id "$PIPELINE_ID" --repo "$REPO" --verdict escalate
      ;;
    manual)
      patch_json="$(SUPERVISOR_MODE_VALUE="$supervisor_mode" SUPERVISOR_REVIEWED_AT="$supervisor_reviewed_at" SUPERVISOR_REVIEWED_AT_MS="$supervisor_reviewed_at_ms" CURRENT_SUPERVISOR_EPOCH="$current_supervisor_epoch" DECISION_BASIS_JSON="$decision_basis_json" python3 - <<'PY'
import json, os
patch = {
    'supervisorDecision': '',
    'supervisorReviewedAt': '',
    'supervisorDecisionAt': os.environ['SUPERVISOR_REVIEWED_AT'],
    'supervisorDecisionAtMs': int(os.environ['SUPERVISOR_REVIEWED_AT_MS']),
    'supervisorDecisionEpoch': int(os.environ['CURRENT_SUPERVISOR_EPOCH']),
    'manualSupervisorNotifiedAt': '',
    'supervisorDecisionBasis': json.loads(os.environ['DECISION_BASIS_JSON']),
}
patch['supervisorDecisionBasis']['manualReviewRequired'] = True
patch['supervisorDecisionBasis']['supervisorMode'] = os.environ['SUPERVISOR_MODE_VALUE']
print(json.dumps(patch, ensure_ascii=False))
PY
)"
      transition_result="$(state_merge_file "$loop_meta" omx-pipeline supervisor_manual_required "$patch_json" \
        --expect-status 'awaiting_supervisor_review' \
        --expect-supervisor-epoch "$current_supervisor_epoch" \
        --noop-on-expect-mismatch)"
      if [[ "$(state_result_changed "$transition_result")" != "true" ]]; then
        echo "ℹ️ Supervisor manual-required became stale/no-op for ${PIPELINE_ID}; skipping duplicate side effects"
        return 0
      fi
      state_merge_file "$loop_meta" omx-pipeline supervisor_manual_recorded "$decision_event_patch_json" \
        --expect-status 'awaiting_supervisor_review' \
        --expect-supervisor-epoch "$current_supervisor_epoch" \
        --noop-on-expect-mismatch >/dev/null || true
      ;;
    *)
      echo "❌ invalid --decision: ${final_decision} (use pass|retry|escalate|manual|auto)" >&2
      exit 1
      ;;
  esac
}

# ── abort ──
do_abort() {
  if [[ -z "$PIPELINE_ID" ]]; then echo "❌ --pipeline required" >&2; exit 1; fi
  if [[ -z "$REPO" ]]; then echo "❌ --repo required" >&2; exit 1; fi
  local pipeline_dir loop_meta config abort_started_at current_attempt attempt_dir team_name progress_topic
  local graceful_ok=false force_ok=false launch_tmux_ok=false retry_tmux_ok=false
  pipeline_dir="$(get_pipeline_dir "$PIPELINE_ID")"
  loop_meta="${pipeline_dir}/loop-meta.json"
  config="${pipeline_dir}/config.json"
  abort_started_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

  [[ -f "$config" && -f "$loop_meta" ]] || { echo "❌ Pipeline not found: ${PIPELINE_ID}" >&2; exit 1; }

  progress_topic="$(python3 -c "import json;print(json.load(open('${config}')).get('progressTopic','454'))" 2>/dev/null || echo 454)"

  state_transition_file "$loop_meta" omx-pipeline abort_started aborting "{\"abortCleanup\": {\"startedAt\": \"${abort_started_at}\", \"cronCleanup\": \"started\", \"teamShutdown\": \"pending\", \"tmuxCleanup\": \"pending\"}}" \
    --expect-status 'launching,monitoring,blocked,reviewing,awaiting_supervisor_review,awaiting_supervisor_review_timeout,retrying,retry_launching,retry_launch_pending_detection,retry_launch_failed,failed,timeout,completed-awaiting-report,escalated-awaiting-report' \
    --noop-on-expect-mismatch \
    --noop-on-transition-reject >/dev/null || true

  # remove monitor/review/supervisor crons
  openclaw cron rm "pipeline-monitor-${PIPELINE_ID}" 2>/dev/null || true
  openclaw cron rm "pipeline-review-${PIPELINE_ID}" 2>/dev/null || true
  openclaw cron rm "pipeline-review-watchdog-${PIPELINE_ID}" 2>/dev/null || true
  openclaw cron rm "pipeline-supervisor-ping-${PIPELINE_ID}" 2>/dev/null || true
  openclaw cron rm "pipeline-supervisor-runner-${PIPELINE_ID}" 2>/dev/null || true

  state_merge_file "$loop_meta" omx-pipeline abort_cron_cleanup_done '{"abortCleanup":{"cronCleanup":"done"}}' >/dev/null || true

  current_attempt="$(python3 -c "import json;print(json.load(open('${loop_meta}')).get('currentAttempt',1))")"
  attempt_dir="${pipeline_dir}/attempt-${current_attempt}"
  team_name="$(python3 -c "import json;print(json.load(open('${loop_meta}')).get('currentTeam',''))" 2>/dev/null || true)"
  if [[ -z "$team_name" && -f "${attempt_dir}/team-name.txt" ]]; then
    team_name="$(cat "${attempt_dir}/team-name.txt")"
  fi

  if [[ -n "$team_name" ]]; then
    echo "🛑 Shutting down team: ${team_name}"
    if (cd "$REPO" && omx team shutdown "$team_name" 2>/dev/null); then
      graceful_ok=true
    elif (cd "$REPO" && omx team shutdown "$team_name" --force 2>/dev/null); then
      force_ok=true
    fi
  fi

  if [[ "$graceful_ok" == "true" ]]; then
    state_merge_file "$loop_meta" omx-pipeline abort_team_shutdown_graceful "{\"abortCleanup\": {\"teamShutdown\": \"graceful\", \"teamName\": $(python3 -c "import json;print(json.dumps('${team_name}'))")}}" >/dev/null || true
  elif [[ "$force_ok" == "true" ]]; then
    state_merge_file "$loop_meta" omx-pipeline abort_team_shutdown_force "{\"abortCleanup\": {\"teamShutdown\": \"force\", \"teamName\": $(python3 -c "import json;print(json.dumps('${team_name}'))")}}" >/dev/null || true
  else
    state_merge_file "$loop_meta" omx-pipeline abort_team_shutdown_unconfirmed "{\"abortCleanup\": {\"teamShutdown\": \"not-confirmed\", \"teamName\": $(python3 -c "import json;print(json.dumps('${team_name}'))")}}" >/dev/null || true
  fi

  if tmux kill-session -t "omx-pipeline-${PIPELINE_ID}" 2>/dev/null; then
    launch_tmux_ok=true
  fi
  for retry_idx in 2 3 4 5; do
    if tmux kill-session -t "omx-pipeline-retry-${PIPELINE_ID}-${retry_idx}" 2>/dev/null; then
      retry_tmux_ok=true
    fi
  done

  local launch_tmux_py retry_tmux_py
  launch_tmux_py="False"
  retry_tmux_py="False"
  [[ "$launch_tmux_ok" == "true" ]] && launch_tmux_py="True"
  [[ "$retry_tmux_ok" == "true" ]] && retry_tmux_py="True"

  state_transition_file "$loop_meta" omx-pipeline abort_complete aborted "{\"abortCleanup\": {\"tmuxCleanup\": {\"launchSessionKilled\": ${launch_tmux_py}, \"retrySessionKilled\": ${retry_tmux_py}}}, \"abortedAt\": \"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"}" \
    --expect-status 'aborting' \
    --noop-on-expect-mismatch \
    --noop-on-transition-reject >/dev/null || true

  echo "🛑 Pipeline aborted: ${PIPELINE_ID}"

  if [[ "${ALERTS:-on}" == "on" ]]; then
    bot_send "$progress_topic" "🛑 *Pipeline 중단됨*
Pipeline: \`${PIPELINE_ID}\`
상태: aborted
정리: cron cleanup 완료 / team shutdown $([ "$graceful_ok" == "true" ] && echo graceful || ([ "$force_ok" == "true" ] && echo force || echo not-confirmed))"
  fi
}

# ── main ──
case "$ACTION" in
  preflight) do_preflight;;
  launch) do_launch;;
  status) do_status;;
  supervisor-review) do_supervisor_review;;
  abort)  do_abort;;
  help|*)
    echo "Usage: omx-pipeline.sh <preflight|launch|status|abort> [OPTIONS]"
    echo ""
    echo "  preflight  Validate tmux/repo/objective/prompt before launch"
    echo "  launch     Start a new pipeline"
    echo "  status     Check pipeline status"
    echo "  abort      Stop pipeline and cleanup"
    echo ""
    echo "Run with --help after action for details."
    ;;
esac

#!/bin/bash
set -euo pipefail

WORKSPACE_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MONITOR_INSTALL="$WORKSPACE_ROOT/work/omx-monitor-cron.sh"
MONITOR_RUN="$WORKSPACE_ROOT/work/omx-monitor-run.sh"
WATCHDOG_INSTALL="$WORKSPACE_ROOT/work/omx-watchdog-cron.sh"
OBJECTIVE_GUARD="$WORKSPACE_ROOT/work/omx-objective-guard.sh"

REPO=""
EVERY="30s"
WATCHDOG_EVERY="2m"
CHAT_ID="-1000000000000"
TOPIC_ID="454"
REQUEST_SESSION_ID=""
REQUEST_SESSION_KEY=""
REQUEST_CHAT_ID=""
REQUEST_TOPIC_ID=""
AUTO_MONITOR=true
AUTO_WATCHDOG=true
STRICT_MONITOR=false
MAIN_WAKE=true
NAME_PREFIX="omx-monitor"
OBJECTIVE_FILE=""
SKIP_PREFLIGHT=false
ALLOW_REPO_LOCAL_HUD=false
ALLOW_DIRTY_OMX_STATE=false
ALLOW_DIRTY_REPO=false
ALLOW_WORKSPACE_ROOT=false
ALLOW_MISSING_OBJECTIVE=false

usage() {
  cat <<'EOF'
usage:
  omx-team-with-monitor.sh [options] -- <omx-team-args...>
  omx-team-with-monitor.sh [options] <workers:role> <prompt>

options:
  --repo <path>              Repo/cwd for omx team (default: current dir)
  --every <duration>         Monitor cron interval (default: 30s)
  --chat-id <id>             Telegram chat id for Bot API sendMessage (default: -1000000000000)
  --topic-id <id>            Telegram forum topic id / message_thread_id (default: 454)
  --request-session-id <id>  Requesting PiPi session id for review-complete handoff
  --request-session-key <k>  Requesting PiPi session key for review-complete handoff
  --request-chat-id <id>     Request-origin chat id for non-alert topic notifications
  --request-topic-id <id>    Request-origin forum topic id for non-alert topic notifications
  --name-prefix <name>       Monitor cron name prefix (default: omx-monitor)
  --watchdog-every <dur>     Companion watchdog cron interval (default: 2m)
  --objective-file <path>    Markdown/JSON objective checklist file for final completeness guard
  --no-monitor               Launch omx team without attaching monitor cron
  --no-watchdog              Launch omx team without attaching watchdog cron
  --strict-monitor           Exit non-zero if team launch succeeds but monitor attach fails
  --no-main-wake             Disable terminal-state `openclaw system event --mode now` bridge
  --skip-preflight           Skip repo-local HUD / .omx state preflight checks
  --allow-repo-local-hud     Allow standalone HUD panes whose cwd is inside the repo
  --allow-dirty-omx-state    Allow git-visible .omx / .omx/state files before launch
  --allow-dirty-repo         Allow dirty/untracked repo state before launch
  --allow-workspace-root     Allow launching directly from workspace root repo/cwd
  --allow-missing-objective  Allow launch without --objective-file
  -h, --help                 Show help

examples:
  bash work/omx-team-with-monitor.sh -- 3:executor "Refactor the targeted area..."
  OMX_TEAM_WORKER_CLI_MAP=claude,codex,codex bash work/omx-team-with-monitor.sh --repo /path/to/repo -- 3:executor "Split work..."
EOF
}

normpath() {
  python3 - "$1" <<'PY'
from pathlib import Path
import sys
print(Path(sys.argv[1]).resolve())
PY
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

duration_to_ms() {
  python3 - "$1" <<'PY'
import re
import sys
text = sys.argv[1].strip()
match = re.fullmatch(r'(\d+)(ms|s|m|h|d)', text)
if not match:
    raise SystemExit(1)
value = int(match.group(1))
unit = match.group(2)
scale = {
    'ms': 1,
    's': 1000,
    'm': 60_000,
    'h': 3_600_000,
    'd': 86_400_000,
}[unit]
print(value * scale)
PY
}

detect_verify_command_hint() {
  python3 - "$1" <<'PY'
import json
import pathlib
import sys
package_json = pathlib.Path(sys.argv[1])
if not package_json.exists():
    raise SystemExit(0)
try:
    data = json.loads(package_json.read_text())
except Exception:
    raise SystemExit(0)
scripts = data.get("scripts") or {}
if not isinstance(scripts, dict):
    raise SystemExit(0)
if "test:unit" in scripts and "test:e2e:smoke" in scripts:
    print("npm run test:unit && npm run test:e2e:smoke")
elif "validate:release" in scripts:
    print("npm run validate:release")
elif "test" in scripts:
    print("npm test")
PY
}

monitor_state_dir() {
  printf '%s/.omx/state/monitor\n' "$REPO"
}

monitor_state_file() {
  local job_name="$1"
  printf '%s/%s.json\n' "$(monitor_state_dir)" "$job_name"
}

write_monitor_launch_state() {
  local team_name="$1"
  local job_name="$2"
  local job_id="$3"
  local next_run_ms="$4"
  local next_run_iso="$5"
  local attached_at_ms="$6"
  local attached_at_iso="$7"
  local interval_ms="$8"
  local main_wake="$9"
  local launch_branch="${10}"
  local launch_head="${11}"
  local verify_command_hint="${12}"
  local objective_file="${13}"
  local request_session_id="${14}"
  local request_session_key="${15}"
  local request_chat_id="${16}"
  local request_topic_id="${17}"
  local state_dir
  local state_file
  state_dir="$(monitor_state_dir)"
  state_file="$(monitor_state_file "$job_name")"
  mkdir -p "$state_dir"
  OBJECTIVE_ITEMS_JSON_RAW="${OBJECTIVE_ITEMS_JSON_RAW:-}" python3 - "$state_file" "$team_name" "$REPO" "$job_name" "$job_id" "$EVERY" "$interval_ms" "$attached_at_ms" "$attached_at_iso" "$next_run_ms" "$next_run_iso" "$CHAT_ID" "$TOPIC_ID" "$main_wake" "$launch_branch" "$launch_head" "$verify_command_hint" "$objective_file" "$request_session_id" "$request_session_key" "$request_chat_id" "$request_topic_id" <<'PY'
import json
import os
import pathlib
import sys
(
    state_file,
    team_name,
    repo,
    job_name,
    job_id,
    every,
    interval_ms,
    attached_at_ms,
    attached_at_iso,
    next_run_ms,
    next_run_iso,
    chat_id,
    topic_id,
    main_wake,
    launch_branch,
    launch_head,
    verify_command_hint,
    objective_file,
    request_session_id,
    request_session_key,
    request_chat_id,
    request_topic_id,
) = sys.argv[1:23]
path = pathlib.Path(state_file)
objective_items = []
raw_objective_items = os.environ.get("OBJECTIVE_ITEMS_JSON_RAW", "").strip()
if raw_objective_items:
    try:
        parsed = json.loads(raw_objective_items)
    except Exception:
        parsed = {}
    if isinstance(parsed, dict):
        maybe_items = parsed.get("items")
        if isinstance(maybe_items, list):
            objective_items = maybe_items
payload = {
    "team": team_name,
    "repo": repo,
    "jobName": job_name,
    "jobId": job_id,
    "cadence": {
        "every": every,
        "intervalMs": int(interval_ms) if interval_ms else None,
    },
    "attachedAtMs": int(attached_at_ms),
    "attachedAt": attached_at_iso,
    "nextExpectedRunAtMs": int(next_run_ms) if next_run_ms else None,
    "nextExpectedRunAt": next_run_iso or None,
    "delivery": {
        "chatId": chat_id,
        "topicId": topic_id,
    },
    "mainWakeEnabled": main_wake == "true",
    "request": {
        "sessionId": request_session_id or None,
        "sessionKey": request_session_key or None,
        "chatId": request_chat_id or None,
        "topicId": request_topic_id or None,
    },
    "launchBranch": launch_branch or None,
    "launchHead": launch_head or None,
    "verifyCommandHint": verify_command_hint or None,
    "objectiveSourceFile": objective_file or None,
    "objectiveItems": objective_items,
    "objectiveCount": len(objective_items),
    "objectiveReviewFile": str(path.parent / f"{team_name}-objective-review.json") if objective_items else None,
    "lastObservedAtMs": None,
    "lastObservedAt": None,
    "lastSentAtMs": None,
    "lastSentAt": None,
    "lastState": None,
    "lastPhase": None,
    "lastCounts": None,
    "lastText": None,
    "lastCadenceGapMs": None,
    "terminal": False,
    "terminalHandoffFile": str(path.parent / f"{team_name}-terminal-handoff.json"),
    "mainWakeSentAtMs": None,
    "mainWakeSentAt": None,
    "mainWakeText": None,
    "watchdogEnabled": False,
    "watchdogEvery": None,
    "watchdogJobName": None,
    "watchdogJobId": None,
}
path.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + "\n")
print(path)
PY
}

lookup_monitor_job_json() {
  local job_name="$1"
  local raw
  raw="$(openclaw cron list --all --json 2>/dev/null || true)"
  if [ -z "$raw" ]; then
    return 1
  fi
  RAW_JSON="$raw" python3 - "$job_name" <<'PY'
import json
import os
import sys
job_name = sys.argv[1]
try:
    data = json.loads(os.environ.get("RAW_JSON", ""))
except Exception:
    raise SystemExit(1)
for job in data.get("jobs", []):
    if job.get("name") == job_name:
        print(json.dumps({
            "id": job.get("id"),
            "name": job.get("name"),
            "enabled": job.get("enabled"),
            "nextRunAtMs": job.get("state", {}).get("nextRunAtMs"),
        }, ensure_ascii=False))
        raise SystemExit(0)
raise SystemExit(1)
PY
}

path_is_under() {
  local child="$1"
  local parent="$2"
  if [ -z "$child" ] || [ -z "$parent" ]; then
    return 1
  fi
  child="$(normpath "$child")"
  parent="$(normpath "$parent")"
  case "$child" in
    "$parent"|"$parent"/*) return 0 ;;
    *) return 1 ;;
  esac
}

current_tmux_window() {
  if [ -z "${TMUX:-}" ]; then
    return 0
  fi
  tmux display-message -p -t "${TMUX_PANE:-}" '#{session_name}:#{window_index}' 2>/dev/null || true
}

collect_repo_local_hud_panes() {
  local repo_root="$1"
  local window_target
  window_target="$(current_tmux_window)"
  if [ -z "$repo_root" ] || [ -z "$window_target" ]; then
    return 0
  fi

  tmux list-panes -t "$window_target" -F '#{pane_id}|#{pane_current_path}|#{pane_start_command}|#{pane_current_command}' 2>/dev/null |
    while IFS='|' read -r pane_id pane_path pane_start pane_current; do
      [ -n "$pane_id" ] || continue
      local combined="$pane_start $pane_current"
      if [[ "$combined" == *"hud --watch"* ]] && path_is_under "$pane_path" "$repo_root"; then
        printf '%s|%s|%s\n' "$pane_id" "$pane_path" "$combined"
      fi
    done
}

collect_omx_state_git_status() {
  local repo="$1"
  if ! git -C "$repo" rev-parse --show-toplevel >/dev/null 2>&1; then
    return 0
  fi
  git -C "$repo" status --porcelain --untracked-files=all -- .omx .omx/state 2>/dev/null || true
}

collect_repo_git_status() {
  local repo="$1"
  if ! git -C "$repo" rev-parse --show-toplevel >/dev/null 2>&1; then
    return 0
  fi
  git -C "$repo" status --porcelain --untracked-files=all 2>/dev/null || true
}

print_preflight_block() {
  local title="$1"
  shift
  echo "[omx-team-with-monitor] preflight blocked: $title" >&2
  while [ $# -gt 0 ]; do
    echo "  $1" >&2
    shift
  done
}

run_preflight_checks() {
  local repo="$1"
  local repo_root="$2"
  local hud_lines=""
  local omx_state_status=""
  local repo_status=""
  local launch_branch=""
  local launch_upstream=""

  if [ "$SKIP_PREFLIGHT" = true ]; then
    echo "[omx-team-with-monitor] preflight skipped by option"
    return 0
  fi

  if [ "$ALLOW_WORKSPACE_ROOT" != true ] && [ "$(normpath "$repo_root")" = "$WORKSPACE_ROOT" ]; then
    print_preflight_block "workspace root launch is blocked by default" \
      "Running OMX directly from the shared workspace root is high-risk because unrelated dirty/untracked files bleed into the launch context." \
      "Fix: point --repo at a clean project repo/worktree instead." \
      "Override once: --allow-workspace-root"
    return 1
  fi

  if [ "$ALLOW_REPO_LOCAL_HUD" != true ]; then
    hud_lines="$(collect_repo_local_hud_panes "$repo_root")"
    if [ -n "$hud_lines" ]; then
      print_preflight_block "repo-local standalone HUD detected in current tmux window" \
        "A standalone HUD whose cwd is inside the repo can create .omx/state and make worktree-mode launch fail." \
        "Fix: close that HUD pane or relaunch it from /tmp, then retry." \
        "Override once: --allow-repo-local-hud"
      while IFS='|' read -r pane_id pane_path pane_cmd; do
        [ -n "$pane_id" ] || continue
        echo "  pane=$pane_id cwd=$pane_path" >&2
        echo "  cmd=$pane_cmd" >&2
      done <<< "$hud_lines"
      return 1
    fi
  fi

  if [ "$ALLOW_DIRTY_OMX_STATE" != true ]; then
    omx_state_status="$(collect_omx_state_git_status "$repo")"
    if [ -n "$omx_state_status" ]; then
      print_preflight_block "repo has git-visible .omx state files" \
        "This often leads to leader_workspace_dirty_for_worktrees before team launch." \
        "Fix: remove/clean repo-local .omx state, or launch standalone HUD from /tmp instead of the repo cwd." \
        "Override once: --allow-dirty-omx-state"
      echo "$omx_state_status" >&2
      return 1
    fi
  fi

  if git -C "$repo" rev-parse --show-toplevel >/dev/null 2>&1; then
    if [ "$ALLOW_DIRTY_REPO" != true ]; then
      repo_status="$(collect_repo_git_status "$repo")"
      if [ -n "$repo_status" ]; then
        print_preflight_block "target repo must be clean before OMX launch" \
          "Dirty or unrelated untracked files make worktree-based team runs harder to reason about and recover." \
          "Fix: commit/stash/clean the repo first, then retry." \
          "Override once: --allow-dirty-repo"
        echo "$repo_status" >&2
        return 1
      fi
    fi

    launch_branch="$(git -C "$repo" rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
    if [ "$launch_branch" = "HEAD" ]; then
      print_preflight_block "detached HEAD launch is blocked" \
        "OMX retry/review flow is much safer on a named branch so commit/push decisions remain explicit." \
        "Fix: checkout a branch first, then retry."
      return 1
    fi

    launch_upstream="$(git -C "$repo" rev-parse --abbrev-ref --symbolic-full-name @{u} 2>/dev/null || true)"
    if [ -z "$launch_upstream" ]; then
      echo "[omx-team-with-monitor] preflight warning: branch '$launch_branch' has no upstream yet; push/ship decisions will need extra care." >&2
    fi
  fi

  if [ -z "$OBJECTIVE_FILE" ] && [ "$ALLOW_MISSING_OBJECTIVE" != true ]; then
    print_preflight_block "objective file is required by default" \
      "Practical OMX runs should carry an explicit objective checklist so final review can prove completeness." \
      "Fix: pass --objective-file <path> with Goal/Done-when bullets." \
      "Override once: --allow-missing-objective"
    return 1
  fi

  return 0
}

print_failure_hints() {
  local repo="$1"
  local repo_root="$2"
  local log_file="$3"
  local saw_hint=false

  if grep -q 'leader_workspace_dirty_for_worktrees' "$log_file"; then
    saw_hint=true
    echo "[omx-team-with-monitor] hint: omx team failed because leader workspace must be clean for worktree mode." >&2
    local omx_state_status
    omx_state_status="$(collect_omx_state_git_status "$repo")"
    if [ -n "$omx_state_status" ]; then
      echo "[omx-team-with-monitor] hint: repo already has git-visible .omx state:" >&2
      echo "$omx_state_status" >&2
    fi
    local hud_lines
    hud_lines="$(collect_repo_local_hud_panes "$repo_root")"
    if [ -n "$hud_lines" ]; then
      echo "[omx-team-with-monitor] hint: repo-local standalone HUD detected in this tmux window." >&2
      while IFS='|' read -r pane_id pane_path pane_cmd; do
        [ -n "$pane_id" ] || continue
        echo "  pane=$pane_id cwd=$pane_path" >&2
        echo "  cmd=$pane_cmd" >&2
      done <<< "$hud_lines"
      echo "[omx-team-with-monitor] hint: relaunch standalone HUD from /tmp, not from inside the repo." >&2
    fi
  fi

  if grep -q 'worker_notify_failed' "$log_file"; then
    saw_hint=true
    echo "[omx-team-with-monitor] hint: worker_notify_failed on Codex can be a trust-prompt symptom on fresh worker worktrees." >&2
    echo "[omx-team-with-monitor] hint: run bash work/check-omx-team-mode-guard.sh" >&2
    echo "[omx-team-with-monitor] hint: or verify end-to-end with bash work/omx-detached-tmux-smoke.sh trust" >&2
  fi

  if [ "$saw_hint" = false ]; then
    return 0
  fi
}

while [ $# -gt 0 ]; do
  case "$1" in
    --repo)
      REPO="${2:-}"
      shift 2
      ;;
    --every)
      EVERY="${2:-}"
      shift 2
      ;;
    --watchdog-every)
      WATCHDOG_EVERY="${2:-}"
      shift 2
      ;;
    --objective-file)
      OBJECTIVE_FILE="${2:-}"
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
    --name-prefix)
      NAME_PREFIX="${2:-}"
      shift 2
      ;;
    --no-monitor)
      AUTO_MONITOR=false
      shift
      ;;
    --no-watchdog)
      AUTO_WATCHDOG=false
      shift
      ;;
    --strict-monitor)
      STRICT_MONITOR=true
      shift
      ;;
    --no-main-wake)
      MAIN_WAKE=false
      shift
      ;;
    --skip-preflight)
      SKIP_PREFLIGHT=true
      shift
      ;;
    --allow-repo-local-hud)
      ALLOW_REPO_LOCAL_HUD=true
      shift
      ;;
    --allow-dirty-omx-state)
      ALLOW_DIRTY_OMX_STATE=true
      shift
      ;;
    --allow-dirty-repo)
      ALLOW_DIRTY_REPO=true
      shift
      ;;
    --allow-workspace-root)
      ALLOW_WORKSPACE_ROOT=true
      shift
      ;;
    --allow-missing-objective)
      ALLOW_MISSING_OBJECTIVE=true
      shift
      ;;
    --)
      shift
      break
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      break
      ;;
  esac
done

if [ $# -lt 1 ]; then
  usage >&2
  exit 1
fi

if [ -z "$REPO" ]; then
  REPO="$(pwd)"
fi
REPO="$(normpath "$REPO")"
if [ -n "$OBJECTIVE_FILE" ]; then
  OBJECTIVE_FILE="$(normpath "$OBJECTIVE_FILE")"
fi

if [ ! -d "$REPO" ]; then
  echo "repo not found: $REPO" >&2
  exit 1
fi
if [ -n "$OBJECTIVE_FILE" ] && [ ! -f "$OBJECTIVE_FILE" ]; then
  echo "objective file not found: $OBJECTIVE_FILE" >&2
  exit 1
fi

if [ ! -x "$MONITOR_INSTALL" ]; then
  echo "monitor installer not executable: $MONITOR_INSTALL" >&2
  exit 1
fi

if [ ! -x "$MONITOR_RUN" ]; then
  echo "monitor runner not executable: $MONITOR_RUN" >&2
  exit 1
fi

if [ ! -x "$WATCHDOG_INSTALL" ]; then
  echo "watchdog installer not executable: $WATCHDOG_INSTALL" >&2
  exit 1
fi

if [ ! -x "$OBJECTIVE_GUARD" ]; then
  echo "objective guard not executable: $OBJECTIVE_GUARD" >&2
  exit 1
fi

TEAM_ARGS=("$@")
START_EPOCH="$(date +%s)"
LOG_FILE="$(mktemp /tmp/omx-team-launch.XXXXXX.log)"
cleanup() {
  rm -f "$LOG_FILE"
}
trap cleanup EXIT

REPO_ROOT="$REPO"
if git -C "$REPO" rev-parse --show-toplevel >/dev/null 2>&1; then
  REPO_ROOT="$(normpath "$(git -C "$REPO" rev-parse --show-toplevel)")"
fi

run_preflight_checks "$REPO" "$REPO_ROOT"

cd "$REPO"
LAUNCH_BRANCH=""
LAUNCH_HEAD=""
VERIFY_COMMAND_HINT=""
OBJECTIVE_ITEMS_JSON_RAW=""
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  LAUNCH_BRANCH="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
  LAUNCH_HEAD="$(git rev-parse HEAD 2>/dev/null || true)"
fi
VERIFY_COMMAND_HINT="$(detect_verify_command_hint "$REPO/package.json" 2>/dev/null || true)"
LAUNCH_UPSTREAM=""
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  LAUNCH_UPSTREAM="$(git rev-parse --abbrev-ref --symbolic-full-name @{u} 2>/dev/null || true)"
fi
if [ -n "$OBJECTIVE_FILE" ]; then
  OBJECTIVE_ITEMS_JSON_RAW="$(bash "$OBJECTIVE_GUARD" extract --file "$OBJECTIVE_FILE")"
fi
echo "[omx-team-with-monitor] repo=$REPO"
echo "[omx-team-with-monitor] repo_root=$REPO_ROOT"
echo "[omx-team-with-monitor] launch_branch=${LAUNCH_BRANCH:-none} upstream=${LAUNCH_UPSTREAM:-none}"
echo "[omx-team-with-monitor] auto_monitor=$AUTO_MONITOR every=$EVERY auto_watchdog=$AUTO_WATCHDOG watchdog_every=$WATCHDOG_EVERY topic=$TOPIC_ID objective_file=${OBJECTIVE_FILE:-none}"
echo "[omx-team-with-monitor] request_session_id=${REQUEST_SESSION_ID:-none} request_session_key=${REQUEST_SESSION_KEY:-none} request_chat_id=${REQUEST_CHAT_ID:-none} request_topic_id=${REQUEST_TOPIC_ID:-none}"
echo "[omx-team-with-monitor] preflight skip=$SKIP_PREFLIGHT allow_repo_local_hud=$ALLOW_REPO_LOCAL_HUD allow_dirty_omx_state=$ALLOW_DIRTY_OMX_STATE allow_dirty_repo=$ALLOW_DIRTY_REPO allow_workspace_root=$ALLOW_WORKSPACE_ROOT allow_missing_objective=$ALLOW_MISSING_OBJECTIVE"
printf '[omx-team-with-monitor] command='; printf '%q ' omx team "${TEAM_ARGS[@]}"; printf '\n'

set +e
omx team "${TEAM_ARGS[@]}" 2>&1 | tee "$LOG_FILE"
OMX_RC=${PIPESTATUS[0]}
set -e

if [ "$OMX_RC" -ne 0 ]; then
  echo "[omx-team-with-monitor] omx team exited with rc=$OMX_RC; monitor not attached" >&2
  print_failure_hints "$REPO" "$REPO_ROOT" "$LOG_FILE"
  exit "$OMX_RC"
fi

if [ "$AUTO_MONITOR" != true ]; then
  echo "[omx-team-with-monitor] monitor skipped by option"
  exit 0
fi

TEAM_NAME="$(python3 - "$LOG_FILE" "$REPO" "$START_EPOCH" <<'PY'
from __future__ import annotations
import pathlib
import re
import sys

log_path = pathlib.Path(sys.argv[1])
repo = pathlib.Path(sys.argv[2])
start_epoch = int(sys.argv[3])
text = log_path.read_text(errors='replace') if log_path.exists() else ''
patterns = [
    re.compile(r'^Team started:\s*([a-z0-9][a-z0-9-]{0,29})\s*$', re.MULTILINE),
    re.compile(r'leader_check:\s*omx team status\s+([a-z0-9][a-z0-9-]{0,29})'),
]
for pattern in patterns:
    match = pattern.search(text)
    if match:
        print(match.group(1))
        raise SystemExit(0)

teams_root = repo / '.omx' / 'state' / 'team'
if teams_root.is_dir():
    candidates = []
    for child in teams_root.iterdir():
        if not child.is_dir():
            continue
        try:
            mtime = int(child.stat().st_mtime)
        except Exception:
            continue
        if mtime >= start_epoch - 2:
            candidates.append((mtime, child.name))
    if candidates:
        candidates.sort(reverse=True)
        print(candidates[0][1])
PY
)"

if [ -z "$TEAM_NAME" ]; then
  MSG="[omx-team-with-monitor] WARNING: team launch succeeded but team name could not be detected; monitor not attached"
  echo "$MSG" >&2
  if [ "$STRICT_MONITOR" = true ]; then
    exit 1
  fi
  exit 0
fi

SANITIZED_PREFIX="$(printf '%s' "$NAME_PREFIX" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9._-]+/-/g; s/^-+//; s/-+$//; s/-{2,}/-/g')"
JOB_NAME="${SANITIZED_PREFIX}-${TEAM_NAME}"

echo "[omx-team-with-monitor] detected_team=$TEAM_NAME"
echo "[omx-team-with-monitor] attaching monitor job=$JOB_NAME"

set +e
MONITOR_INSTALL_CMD=(bash "$MONITOR_INSTALL" install \
  --team "$TEAM_NAME" \
  --repo "$REPO" \
  --name "$JOB_NAME" \
  --every "$EVERY" \
  --chat-id "$CHAT_ID" \
  --topic-id "$TOPIC_ID")
if [ -n "$REQUEST_SESSION_ID" ]; then
  MONITOR_INSTALL_CMD+=(--request-session-id "$REQUEST_SESSION_ID")
fi
if [ -n "$REQUEST_SESSION_KEY" ]; then
  MONITOR_INSTALL_CMD+=(--request-session-key "$REQUEST_SESSION_KEY")
fi
if [ -n "$REQUEST_CHAT_ID" ]; then
  MONITOR_INSTALL_CMD+=(--request-chat-id "$REQUEST_CHAT_ID")
fi
if [ -n "$REQUEST_TOPIC_ID" ]; then
  MONITOR_INSTALL_CMD+=(--request-topic-id "$REQUEST_TOPIC_ID")
fi
if [ "$MAIN_WAKE" != true ]; then
  MONITOR_INSTALL_CMD+=(--no-main-wake)
fi
"${MONITOR_INSTALL_CMD[@]}"
MONITOR_RC=$?
set -e

if [ "$MONITOR_RC" -ne 0 ]; then
  MSG="[omx-team-with-monitor] WARNING: team launched but monitor attach failed for $TEAM_NAME (rc=$MONITOR_RC)"
  echo "$MSG" >&2
  if [ "$STRICT_MONITOR" = true ]; then
    exit "$MONITOR_RC"
  fi
  exit 0
fi

MONITOR_JOB_JSON="$(lookup_monitor_job_json "$JOB_NAME" 2>/dev/null || true)"
MONITOR_JOB_ID=""
MONITOR_NEXT_RUN_AT_MS=""
MONITOR_NEXT_RUN_AT_ISO=""
MONITOR_INTERVAL_MS=""
MONITOR_ATTACHED_AT_MS="$(epoch_ms)"
MONITOR_ATTACHED_AT_ISO="$(iso_from_ms "$MONITOR_ATTACHED_AT_MS")"
if MONITOR_INTERVAL_MS="$(duration_to_ms "$EVERY" 2>/dev/null)"; then
  :
else
  MONITOR_INTERVAL_MS=""
fi
if [ -n "$MONITOR_JOB_JSON" ]; then
  MONITOR_JOB_ID="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("id", ""))' <<<"$MONITOR_JOB_JSON")"
  MONITOR_NEXT_RUN_AT_MS="$(python3 -c 'import json,sys; v=json.load(sys.stdin).get("nextRunAtMs"); print("" if v is None else v)' <<<"$MONITOR_JOB_JSON")"
  if [ -n "$MONITOR_NEXT_RUN_AT_MS" ]; then
    MONITOR_NEXT_RUN_AT_ISO="$(iso_from_ms "$MONITOR_NEXT_RUN_AT_MS")"
  fi
fi
MONITOR_STATE_FILE="$(write_monitor_launch_state "$TEAM_NAME" "$JOB_NAME" "$MONITOR_JOB_ID" "$MONITOR_NEXT_RUN_AT_MS" "$MONITOR_NEXT_RUN_AT_ISO" "$MONITOR_ATTACHED_AT_MS" "$MONITOR_ATTACHED_AT_ISO" "$MONITOR_INTERVAL_MS" "$MAIN_WAKE" "$LAUNCH_BRANCH" "$LAUNCH_HEAD" "$VERIFY_COMMAND_HINT" "$OBJECTIVE_FILE" "$REQUEST_SESSION_ID" "$REQUEST_SESSION_KEY" "$REQUEST_CHAT_ID" "$REQUEST_TOPIC_ID")"

echo "[omx-team-with-monitor] monitor attached for team=$TEAM_NAME"
if [ -n "$MONITOR_JOB_ID" ]; then
  echo "[omx-team-with-monitor] monitor job_id=$MONITOR_JOB_ID"
fi
if [ -n "$MONITOR_NEXT_RUN_AT_ISO" ]; then
  echo "[omx-team-with-monitor] next_expected_check=$MONITOR_NEXT_RUN_AT_ISO"
fi
echo "[omx-team-with-monitor] monitor_state_file=$MONITOR_STATE_FILE"
echo "[omx-team-with-monitor] main_session_wake=$MAIN_WAKE"

echo "[omx-team-with-monitor] prime monitor run"
PRIME_CMD=(bash "$MONITOR_RUN" \
  --team "$TEAM_NAME" \
  --repo "$REPO" \
  --job-name "$JOB_NAME" \
  --chat-id "$CHAT_ID" \
  --topic-id "$TOPIC_ID")
if [ -n "$REQUEST_SESSION_ID" ]; then
  PRIME_CMD+=(--request-session-id "$REQUEST_SESSION_ID")
fi
if [ -n "$REQUEST_SESSION_KEY" ]; then
  PRIME_CMD+=(--request-session-key "$REQUEST_SESSION_KEY")
fi
if [ -n "$REQUEST_CHAT_ID" ]; then
  PRIME_CMD+=(--request-chat-id "$REQUEST_CHAT_ID")
fi
if [ -n "$REQUEST_TOPIC_ID" ]; then
  PRIME_CMD+=(--request-topic-id "$REQUEST_TOPIC_ID")
fi
if [ "$MAIN_WAKE" != true ]; then
  PRIME_CMD+=(--no-main-wake)
fi
set +e
"${PRIME_CMD[@]}"
PRIME_RC=$?
set -e
if [ "$PRIME_RC" -ne 0 ]; then
  echo "[omx-team-with-monitor] WARNING: prime monitor run failed for $TEAM_NAME (rc=$PRIME_RC)" >&2
  if [ "$STRICT_MONITOR" = true ]; then
    exit "$PRIME_RC"
  fi
fi

if [ "$AUTO_WATCHDOG" = true ]; then
  WATCHDOG_JOB_NAME="omx-watchdog-$TEAM_NAME"
  echo "[omx-team-with-monitor] attaching watchdog job=$WATCHDOG_JOB_NAME"
  set +e
  WATCHDOG_INSTALL_CMD=(bash "$WATCHDOG_INSTALL" install \
    --team "$TEAM_NAME" \
    --repo "$REPO" \
    --name "$WATCHDOG_JOB_NAME" \
    --monitor-name "$JOB_NAME" \
    --every "$WATCHDOG_EVERY" \
    --chat-id "$CHAT_ID" \
    --topic-id "$TOPIC_ID")
  if [ "$MAIN_WAKE" != true ]; then
    WATCHDOG_INSTALL_CMD+=(--no-main-wake)
  fi
  "${WATCHDOG_INSTALL_CMD[@]}"
  WATCHDOG_RC=$?
  set -e
  if [ "$WATCHDOG_RC" -ne 0 ]; then
    echo "[omx-team-with-monitor] WARNING: watchdog attach failed for $TEAM_NAME (rc=$WATCHDOG_RC)" >&2
    if [ "$STRICT_MONITOR" = true ]; then
      exit "$WATCHDOG_RC"
    fi
  else
    WATCHDOG_JOB_JSON="$(openclaw cron list --all --json 2>/dev/null | python3 - "$WATCHDOG_JOB_NAME" <<'PY'
import json, sys
job_name = sys.argv[1]
try:
    data = json.load(sys.stdin)
except Exception:
    raise SystemExit(1)
for job in data.get('jobs', []):
    if job.get('name') == job_name:
        print(json.dumps({'id': job.get('id'), 'nextRunAtMs': job.get('state', {}).get('nextRunAtMs')}, ensure_ascii=False))
        raise SystemExit(0)
raise SystemExit(1)
PY
2>/dev/null || true)"
    WATCHDOG_JOB_ID=""
    if [ -n "$WATCHDOG_JOB_JSON" ]; then
      WATCHDOG_JOB_ID="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("id", ""))' <<<"$WATCHDOG_JOB_JSON")"
    fi
    python3 - "$MONITOR_STATE_FILE" "$WATCHDOG_JOB_NAME" "$WATCHDOG_JOB_ID" "$WATCHDOG_EVERY" <<'PY'
import json, pathlib, sys
state_file, job_name, job_id, every = sys.argv[1:5]
path = pathlib.Path(state_file)
current = {}
if path.exists():
    try:
        current = json.loads(path.read_text())
    except Exception:
        current = {}
current.update({
    'watchdogEnabled': True,
    'watchdogEvery': every,
    'watchdogJobName': job_name,
    'watchdogJobId': job_id or None,
})
path.write_text(json.dumps(current, ensure_ascii=False, indent=2) + '\n')
PY
    echo "[omx-team-with-monitor] watchdog attached for team=$TEAM_NAME"
    if [ -n "$WATCHDOG_JOB_ID" ]; then
      echo "[omx-team-with-monitor] watchdog job_id=$WATCHDOG_JOB_ID"
    fi
  fi
fi

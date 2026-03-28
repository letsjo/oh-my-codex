#!/bin/bash
set -euo pipefail

WORKSPACE_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
AGENT_REPORT="$WORKSPACE_ROOT/work/agent-status-report.sh"
REVIEW_DISPATCH="$WORKSPACE_ROOT/work/omx-review-cron.sh"
STATE_HELPER="$WORKSPACE_ROOT/work/omx-state-update.py"
STATUS_PARSE_PY="$WORKSPACE_ROOT/work/omx-status-parse.py"
OPENCLAW_CONFIG="${HOME}/.openclaw/openclaw.json"

TEAM=""
REPO="$(pwd)"
JOB_NAME=""
CHAT_ID="-1000000000000"
TOPIC_ID="454"

REQUEST_CHAT_ID=""
REQUEST_TOPIC_ID=""
DRY_RUN=false
MAIN_WAKE=true
AUTO_REVIEW=true

usage() {
  cat <<'EOF'
usage: omx-monitor-run.sh --team <team-name> [options]

options:
  --repo <path>       Repo/cwd where `omx team status` should run (default: current dir)
  --job-name <name>   Cron job name used for self-removal on terminal states
  --chat-id <id>      Telegram chat id for Bot API sendMessage (default: -1000000000000)
  --topic-id <id>     Telegram forum topic id / message_thread_id (default: 454)

  --request-chat-id <id>     Request-origin chat id for non-alert topic notifications
  --request-topic-id <id>    Request-origin forum topic id for non-alert topic notifications
  --dry-run           Do not send Telegram message or remove cron; print computed result only
  --no-main-wake      Do not emit `openclaw system event --mode now` on terminal states
  --no-auto-review    Do not dispatch dedicated review cron on terminal states
  -h, --help          Show help

notes:
  - This script is designed to be executed by an isolated cron agent.
  - It normalizes wording through work/agent-status-report.sh.
  - Terminal states: completed-awaiting-review / failed / blocked(missing-team, leader-pane-missing, leader-pane-shell-idle, or deferred leader-nudge manual review).
  - It persists monitor metadata under `.omx/state/monitor/` to make cadence gaps and terminal handoff visible.
  - On terminal states it can also wake the main session with `openclaw system event --mode now`.
  - By default it also dispatches a dedicated isolated review cron for terminal handoffs.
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

main_wake_already_sent() {
  python3 - "$1" <<'PY'
import json
import pathlib
import sys
path = pathlib.Path(sys.argv[1])
if not path.exists():
    print("false")
    raise SystemExit(0)
try:
    payload = json.loads(path.read_text())
except Exception:
    print("false")
    raise SystemExit(0)
print("true" if payload.get("mainWakeSentAtMs") else "false")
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
    --skip-transition-guard \
    "$@"
}

build_review_command() {
  python3 - "$1" "$2" "$3" "$4" <<'PY'
import json
import pathlib
import shlex
import sys
team, repo, state_file, handoff_file = sys.argv[1:5]
state_path = pathlib.Path(state_file)
state = {}
if state_path.exists():
    try:
        state = json.loads(state_path.read_text())
    except Exception:
        state = {}
cmd = [
    "bash",
    "${OMX_WORKSPACE_ROOT:-$HOME/.openclaw/workspace}/work/omx-terminal-review.sh",
    "--team",
    team,
    "--repo",
    repo,
    "--handoff-file",
    handoff_file,
    "--state-file",
    state_file,
]
launch_head = state.get("launchHead")
if launch_head:
    cmd.extend(["--range", f"{launch_head}..HEAD"])
verify_cmd = state.get("verifyCommandHint")
if verify_cmd:
    cmd.extend(["--verify-cmd", verify_cmd])
print(" ".join(shlex.quote(part) for part in cmd))
PY
}

build_main_wake_text() {
  STATUS_JSON_RAW="$1" python3 - "$2" "$3" <<'PY'
import json
import os
import sys
status = json.loads(os.environ.get("STATUS_JSON_RAW", "{}"))
handoff_file = sys.argv[1]
review_command = sys.argv[2]
state = status.get("state") or "unknown"
terminal_review_state = status.get("terminalReviewState") or state
manual_review_reason = status.get("manualReviewReason") or ""
team = status.get("team") or "unknown-team"
counts = status.get("counts") or {}
parts = [
    f"OMX terminal alert: team {team} is {state}.",
]
if terminal_review_state == "manual-supervisor-review":
    reason_text = {
        "worker_dead": "One or more workers died while work remained; use the force-shutdown review path now.",
        "leader_pane_missing": "Leader pane disappeared while work remained; use the force-shutdown review path now.",
        "leader_pane_unresolved": "Leader pane stayed unresolved while deferred missing-pane nudges accumulated; use the force-shutdown review path now.",
        "leader_shell_idle": "Leader pane fell back to an idle shell while work remained; use the force-shutdown review path now.",
        "repeated_deferred_leader_nudge": "Repeated deferred leader nudges were detected while work remained; use the force-shutdown review path now.",
    }.get(manual_review_reason, "A manual supervisor review is required; use the force-shutdown review path now.")
    parts.append(reason_text)
parts.extend([
    "Run this exact review command now before routine heartbeat checks:",
    review_command,
])
completed = counts.get("completed")
failed = counts.get("failed")
if completed is not None or failed is not None:
    parts.append(f"Counts: completed={completed or 0}, failed={failed or 0}.")
parts.append(f"Handoff file: {handoff_file}")
print(" ".join(parts))
PY
}

dispatch_review_job() {
  local review_command="$1"
  local cmd
  cmd=(bash "$REVIEW_DISPATCH" dispatch --team "$TEAM" --repo "$REPO" --handoff-file "$TERMINAL_HANDOFF_FILE" --state-file "$MONITOR_STATE_FILE" --review-command "$review_command")
  if [ "$DRY_RUN" = true ]; then
    printf '[dry-run] review_dispatch='; printf '%q ' "${cmd[@]}"; printf '\n'
    return 0
  fi
  "${cmd[@]}"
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
    --request-session-id)
      # deprecated: ignored for backward compatibility
      shift 2
      ;;
    --request-session-key)
      # deprecated: ignored for backward compatibility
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
    --dry-run)
      DRY_RUN=true
      shift
      ;;
    --no-main-wake)
      MAIN_WAKE=false
      shift
      ;;
    --no-auto-review)
      AUTO_REVIEW=false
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
  JOB_NAME="omx-monitor-$(sanitize_name "$TEAM")"
fi

if [ ! -d "$REPO" ]; then
  echo "repo not found: $REPO" >&2
  exit 1
fi

MONITOR_STATE_DIR="$REPO/.omx/state/monitor"
MONITOR_STATE_FILE="$MONITOR_STATE_DIR/${JOB_NAME}.json"
TERMINAL_HANDOFF_FILE="$MONITOR_STATE_DIR/${TEAM}-terminal-handoff.json"
mkdir -p "$MONITOR_STATE_DIR"

OBSERVED_AT_MS="$(epoch_ms)"
OBSERVED_AT_ISO="$(iso_from_ms "$OBSERVED_AT_MS")"

STATUS_OUTPUT=""
STATUS_RC=0
set +e
STATUS_OUTPUT="$(cd "$REPO" && omx team status "$TEAM" --json 2>&1)"
STATUS_RC=$?
set -e

STATUS_JSON="$(STATUS_OUTPUT_RAW="$STATUS_OUTPUT" python3 - "$TEAM" "$REPO" "$STATUS_RC" "$AGENT_REPORT" "$STATUS_PARSE_PY" "$MONITOR_STATE_FILE" "$TERMINAL_HANDOFF_FILE" "$OBSERVED_AT_MS" "$OBSERVED_AT_ISO" <<'PY'
from __future__ import annotations
import datetime
import json
import os
import pathlib
import subprocess
import sys
from typing import Any, Iterable, Optional

(
    team,
    repo,
    rc_text,
    report_script,
    status_parse_py,
    state_file,
    terminal_handoff_file,
    observed_at_ms_text,
    observed_at_iso,
) = sys.argv[1:10]
raw = os.environ.get("STATUS_OUTPUT_RAW", "")
rc = int(rc_text)
observed_at_ms = int(observed_at_ms_text)
state_path = pathlib.Path(state_file)
previous_state: dict[str, Any] = {}
if state_path.exists():
    try:
        previous_state = json.loads(state_path.read_text())
    except Exception:
        previous_state = {}


def shorten(text: str, limit: int = 240) -> str:
    text = " ".join((text or "").split())
    if len(text) <= limit:
        return text
    return text[: limit - 1] + "…"


def walk(obj: Any) -> Iterable[Any]:
    yield obj
    if isinstance(obj, dict):
        for value in obj.values():
            yield from walk(value)
    elif isinstance(obj, list):
        for value in obj:
            yield from walk(value)


def find_first(obj: Any, keys: set[str]):
    lowered = {k.lower() for k in keys}
    for node in walk(obj):
        if isinstance(node, dict):
            for key, value in node.items():
                if str(key).lower() in lowered:
                    return value
    return None


def find_int(obj: Any, keys: set[str], default: int = 0) -> int:
    value = find_first(obj, keys)
    if value is None:
        return default
    if isinstance(value, bool):
        return int(value)
    if isinstance(value, (int, float)):
        return int(value)
    text = str(value).strip()
    digits = "".join(ch for ch in text if ch.isdigit() or ch == "-")
    if digits in {"", "-"}:
        return default
    try:
        return int(digits)
    except Exception:
        return default


def parse_shared_status(raw_text: str, status_rc: int) -> dict[str, Any]:
    try:
        proc = subprocess.run(
            [sys.executable, status_parse_py, "parse-team-status", "--status-rc", str(status_rc)],
            input=raw_text,
            capture_output=True,
            text=True,
            check=False,
        )
    except Exception:
        return {"status": "parse_error", "reason_codes": ["parse_error"]}
    if proc.returncode != 0:
        return {"status": "parse_error", "reason_codes": ["parse_error"], "stderr": proc.stderr.strip()}
    try:
        return json.loads(proc.stdout or "{}")
    except Exception:
        return {"status": "parse_error", "reason_codes": ["parse_error"], "stdout": proc.stdout.strip()}


def iso_from_ms(ms: Optional[int]) -> Optional[str]:
    if ms is None:
        return None
    dt = datetime.datetime.fromtimestamp(ms / 1000, tz=datetime.timezone.utc).astimezone()
    return dt.isoformat(timespec="seconds")


def human_duration(ms: Optional[int]) -> Optional[str]:
    if ms is None:
        return None
    seconds = max(ms // 1000, 0)
    if seconds < 60:
        return f"{seconds}s"
    minutes, rem_seconds = divmod(seconds, 60)
    if minutes < 60:
        if rem_seconds == 0:
            return f"{minutes}m"
        return f"{minutes}m{rem_seconds}s"
    hours, rem_minutes = divmod(minutes, 60)
    if rem_minutes == 0:
        return f"{hours}h"
    return f"{hours}h{rem_minutes}m"


def parse_iso_to_ms(text: Optional[str]) -> Optional[int]:
    if not text:
        return None
    raw_text = str(text).strip()
    if not raw_text:
        return None
    if raw_text.endswith("Z"):
        raw_text = raw_text[:-1] + "+00:00"
    try:
        dt = datetime.datetime.fromisoformat(raw_text)
    except Exception:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=datetime.timezone.utc)
    return int(dt.timestamp() * 1000)


def load_deferred_leader_nudges(repo_root: str, team_name: str, observed_ms: int, attached_ms: Optional[int]) -> dict[str, Any]:
    log_dir = pathlib.Path(repo_root) / ".omx" / "logs"
    result = {
        "count": 0,
        "missingCount": 0,
        "lastAtMs": None,
        "lastAt": None,
        "commands": [],
        "reasons": [],
    }
    if not log_dir.exists():
        return result

    window_ms = 20 * 60_000
    lower_bound_ms = observed_ms - window_ms
    if attached_ms is not None:
        lower_bound_ms = max(lower_bound_ms, attached_ms)

    commands_seen: set[str] = set()
    reasons_seen: set[str] = set()
    for log_path in sorted(log_dir.glob("tmux-hook-*.jsonl"))[-2:]:
        try:
            lines = log_path.read_text(errors="replace").splitlines()
        except Exception:
            continue
        for line in lines:
            line = line.strip()
            if not line:
                continue
            try:
                payload = json.loads(line)
            except Exception:
                continue
            if payload.get("type") != "leader_notification_deferred":
                continue
            if payload.get("team") != team_name:
                continue
            if payload.get("source_type") not in {None, "leader_nudge"}:
                continue
            reason = str(payload.get("reason") or "")
            skip_reason = str(payload.get("injection_skip_reason") or "")
            shell_deferred = "leader_pane_shell_no_injection" in reason or "pane_running_shell" in skip_reason
            missing_deferred = "leader_pane_missing" in reason or "missing_pane_target" in skip_reason
            if not shell_deferred and not missing_deferred:
                continue
            ts_ms = parse_iso_to_ms(payload.get("timestamp"))
            if ts_ms is not None and ts_ms < lower_bound_ms:
                continue
            if shell_deferred:
                result["count"] += 1
            if missing_deferred:
                result["missingCount"] += 1
            if ts_ms is not None and (result["lastAtMs"] is None or ts_ms > result["lastAtMs"]):
                result["lastAtMs"] = ts_ms
            current_command = str(payload.get("pane_current_command") or "").strip()
            if current_command:
                commands_seen.add(current_command)
            if reason:
                reasons_seen.add(reason)

    result["lastAt"] = iso_from_ms(result["lastAtMs"])
    result["commands"] = sorted(commands_seen)
    result["reasons"] = sorted(reasons_seen)
    return result


def tmux_pane_exists(pane_id: Optional[str]) -> bool:
    if not pane_id:
        return False
    try:
        proc = subprocess.run(
            ["tmux", "list-panes", "-a", "-F", "#{pane_id}"],
            capture_output=True,
            text=True,
            check=False,
        )
    except Exception:
        return False
    if proc.returncode != 0:
        return False
    panes = {line.strip() for line in proc.stdout.splitlines() if line.strip()}
    return str(pane_id).strip() in panes


def tmux_pane_current_command(pane_id: Optional[str]) -> Optional[str]:
    if not pane_id:
        return None
    try:
        proc = subprocess.run(
            ["tmux", "display-message", "-p", "-t", str(pane_id), "#{pane_current_command}"],
            capture_output=True,
            text=True,
            check=False,
        )
    except Exception:
        return None
    if proc.returncode != 0:
        return None
    value = proc.stdout.strip()
    return value or None


def resolve_worker_status_record(team_name: str, repo_path: str, worker_name: str) -> dict[str, Optional[str]]:
    """Resolve worker status/reason from likely team_state_root candidates."""
    candidates: list[pathlib.Path] = []
    env_root = os.environ.get("OMX_TEAM_STATE_ROOT")
    if env_root:
        candidates.append(pathlib.Path(env_root))
    repo_path_obj = pathlib.Path(repo_path)
    candidates.extend([
        repo_path_obj / ".omx" / "state",
        repo_path_obj / ".omx",
        pathlib.Path.home() / ".omx" / "state",
        pathlib.Path.home() / ".omx",
    ])
    seen: set[str] = set()
    for base in candidates:
        base_key = str(base)
        if base_key in seen:
            continue
        seen.add(base_key)
        status_path = base / "team" / team_name / "workers" / worker_name / "status.json"
        try:
            if status_path.is_file():
                sdata = json.loads(status_path.read_text())
                state = sdata.get("state")
                reason = sdata.get("reason")
                return {
                    "state": state.strip() if isinstance(state, str) and state.strip() else "unknown",
                    "reason": reason.strip() if isinstance(reason, str) and reason.strip() else None,
                }
        except Exception:
            continue
    return {"state": "unknown", "reason": None}


def tmux_window_target_from_pane(pane_id: Optional[str]) -> Optional[str]:
    if not pane_id:
        return None
    try:
        proc = subprocess.run(
            ["tmux", "display-message", "-p", "-t", str(pane_id), "#{session_name}:#{window_index}"],
            capture_output=True,
            text=True,
            timeout=3,
            check=False,
        )
    except Exception:
        return None
    if proc.returncode != 0:
        return None
    value = proc.stdout.strip()
    return value or None


def capture_worker_pane_summary(pane_target: Optional[str]) -> Optional[str]:
    if not pane_target:
        return None
    try:
        cap = subprocess.run(
            ["tmux", "capture-pane", "-t", str(pane_target), "-p", "-S", "-30"],
            capture_output=True,
            text=True,
            timeout=3,
            check=False,
        )
    except Exception:
        return None
    if cap.returncode != 0:
        return None
    raw_lines = [line.rstrip() for line in cap.stdout.splitlines()]
    lines = [line.strip() for line in raw_lines if line.strip()]
    if not lines:
        return None
    noise_prefixes = (
        "› ",
        "gpt-",
        "Press enter",
        "Press Enter",
        "Cheaper,",
        "faster,",
        "less ",
        "capable.",
    )
    preferred_keywords = (
        "Working",
        "Updated Plan",
        "task 상태",
        "worker 상태 파일",
        "현재는 다음 지시 대기",
        "Ran ",
        "validate ok",
        "Implement",
        "Proceeding",
        "Report progress",
        "completed",
        "idle",
    )
    for line in reversed(lines):
        if line.startswith(noise_prefixes):
            continue
        if any(keyword in line for keyword in preferred_keywords):
            return line
    for line in reversed(lines):
        if line.startswith(noise_prefixes):
            continue
        if line in {"...", "…"}:
            continue
        return line
    return lines[-1]


def infer_worker_status(status: str, pane: Optional[str]) -> str:
    if status != "unknown":
        return status
    text = (pane or "").lower()
    if not text:
        return status
    if "현재는 다음 지시 대기" in (pane or "") or "idle" in text:
        return "idle"
    if "completed" in text or "task 상태: completed" in (pane or ""):
        return "completed"
    if "working" in text or "implement" in text or text.startswith("ran "):
        return "working"
    if "blocked" in text or "error" in text:
        return "blocked"
    return status


def collect_worker_info(team_name: str, repo_path: str, leader_pane: Optional[str], worker_panes: dict[str, str]) -> list[dict[str, Any]]:
    """Collect per-worker progress from worktrees, status files, and tmux panes."""
    workers = []
    omx_root = os.path.join(repo_path, ".omx", "team", team_name, "worktrees")
    window_target = tmux_window_target_from_pane(leader_pane)
    for i in range(1, 9):
        wname = f"worker-{i}"
        wt_path = os.path.join(omx_root, wname)
        if not os.path.isdir(wt_path):
            continue
        info: dict[str, Any] = {"name": wname, "commit": None, "files": [], "status": "unknown", "statusReason": None, "pane": None}
        # Git info from worktree
        try:
            log = subprocess.run(["git", "-C", wt_path, "log", "--oneline", "-1"],
                                 capture_output=True, text=True, timeout=5)
            if log.returncode == 0 and log.stdout.strip():
                info["commit"] = log.stdout.strip()
            diff = subprocess.run(["git", "-C", wt_path, "diff", "--name-only", "HEAD~1"],
                                  capture_output=True, text=True, timeout=5)
            if diff.returncode == 0:
                info["files"] = [f for f in diff.stdout.strip().splitlines() if f]
        except Exception:
            pass
        status_record = resolve_worker_status_record(team_name, repo_path, wname)
        info["status"] = status_record.get("state") or "unknown"
        info["statusReason"] = status_record.get("reason")
        pane_target = worker_panes.get(wname) or (f"{window_target}.{i}" if window_target else None)
        info["pane"] = capture_worker_pane_summary(pane_target)
        info["status"] = infer_worker_status(info["status"], info["pane"])
        workers.append(info)
    return workers


def format_worker_lines(workers: list[dict[str, Any]]) -> str:
    """Format worker info into compact lines for the alert message."""
    if not workers:
        return ""
    lines = []
    for w in workers:
        name = w["name"]
        status = w.get("status", "?")
        commit = w.get("commit", "")
        files = w.get("files", [])
        if files:
            basenames = [os.path.basename(f) or f for f in files[:2]]
            extra = f" +{len(files) - 2}" if len(files) > 2 else ""
            file_summary = f"{len(files)} files ({', '.join(basenames)}{extra})"
        else:
            file_summary = "no changes yet"
        pane = w.get("pane", "")
        status_reason = w.get("statusReason")
        # Truncate pane to 72 chars
        if pane and len(pane) > 72:
            pane = pane[:69] + "..."
        if status_reason and len(status_reason) > 96:
            status_reason = status_reason[:93] + "..."
        line = f"  {name}: [{status}] {file_summary}"
        if commit:
            line += f" | {commit[:64]}"
        if status_reason and status in {"blocked", "failed"}:
            line += f"\n    ├ reason: {status_reason}"
        show_pane = bool(pane)
        if show_pane and status in {"blocked", "failed"} and status_reason:
            pane_text = str(pane)
            show_pane = any(token in pane_text for token in ["Working", "idle", "completed", "Updated Plan", "Ran "])
        if show_pane:
            line += f"\n    └ {pane}"
        lines.append(line)
    return "\n".join(lines)


def build_text(state: str, headline: str, details: str, next_step: str, risk: Optional[str] = None) -> str:
    # Collect worker info for enriched reporting
    worker_info = collect_worker_info(team, repo, leader_pane_id, worker_pane_ids)
    worker_block = format_worker_lines(worker_info)

    # Build structured message
    emoji_map = {
        "progressing": "🔄",
        "completed-awaiting-review": "✅",
        "blocked": "🟠",
        "failed": "🔴",
    }
    emoji = emoji_map.get(state, "📋")

    # Build concise summary line
    total = pending + in_progress + completed + failed
    summary = f"done {completed}/{total}"
    if in_progress > 0:
        summary += f", {in_progress} 작업 중"
    if failed > 0:
        summary += f", {failed} 실패"
    if pending > 0:
        summary += f", {pending} 대기"

    parts = [
        f"{emoji} **{headline}** — {summary}",
    ]
    if worker_block:
        parts.append("")
        parts.append("👷 Workers:")
        parts.append(worker_block)
    if risk:
        parts.append("")
        parts.append(f"⚡ risk: {risk}")
    parts.append("")
    parts.append(f"→ {next_step}")

    return "\n".join(parts)


state = "progressing"
terminal = False
headline = f"OMX team `{team}` 진행 체크"
details = f"repo={repo} observed_at={observed_at_iso}"
next_step = "다음 체크에서 live status / diff / 테스트 상태를 다시 확인"
risk = None
raw_status = ""
phase = ""
pending = 0
in_progress = 0
completed = 0
failed = 0
dead_workers = 0
non_reporting_workers = 0
leader_stall = False
leader_stall_count = 0
leader_stall_signature = None
terminal_review_state = None
leader_pane_id = None
worker_pane_ids: dict[str, str] = {}
leader_pane_missing = False
leader_pane_unresolved = False
leader_pane_command = None
leader_pane_shell_idle = False
deferred_leader_nudge_count = 0
deferred_leader_missing_nudge_count = 0
deferred_leader_nudge_last_at_ms = None
deferred_leader_nudge_last_at = None
deferred_leader_nudge_commands: list[str] = []
deferred_leader_nudge_reasons: list[str] = []
manual_review_recommended = False
manual_review_reason = None

cadence = previous_state.get("cadence") if isinstance(previous_state.get("cadence"), dict) else {}
interval_ms = cadence.get("intervalMs")
if not isinstance(interval_ms, int) or interval_ms <= 0:
    interval_ms = None
next_expected_run_at_ms = previous_state.get("nextExpectedRunAtMs")
if not isinstance(next_expected_run_at_ms, int) or next_expected_run_at_ms <= 0:
    next_expected_run_at_ms = None
last_sent_at_ms = previous_state.get("lastSentAtMs")
if not isinstance(last_sent_at_ms, int) or last_sent_at_ms <= 0:
    last_sent_at_ms = None
attached_at_ms = previous_state.get("attachedAtMs")
if not isinstance(attached_at_ms, int) or attached_at_ms <= 0:
    attached_at_ms = None
previous_leader_stall_signature = previous_state.get("leaderStallSignature")
if previous_leader_stall_signature is not None and not isinstance(previous_leader_stall_signature, str):
    previous_leader_stall_signature = None
previous_leader_stall_count = previous_state.get("leaderStallCount")
if not isinstance(previous_leader_stall_count, int) or previous_leader_stall_count < 0:
    previous_leader_stall_count = 0

cadence_gap_ms: Optional[int] = None
if last_sent_at_ms is not None and interval_ms is not None:
    gap_ms = observed_at_ms - last_sent_at_ms
    stale_threshold_ms = max(int(interval_ms * 1.5), interval_ms + 60_000)
    if gap_ms > stale_threshold_ms:
        cadence_gap_ms = gap_ms

if rc != 0:
    # team status not found — check if team actually completed via git merge commits
    launch_head = previous_state.get("launchHead") or ""
    git_completed = False
    git_merge_count = 0
    git_worktrees_cleaned = False
    try:
        merge_log = subprocess.run(
            ["git", "-C", repo, "log", "--oneline", "--merges", "-20"],
            capture_output=True, text=True, timeout=10,
        )
        if merge_log.returncode == 0:
            team_words = team.replace("-", " ").lower()
            for line in merge_log.stdout.strip().splitlines():
                low = line.lower()
                if (team_words in low
                    or "merge commit" in low
                    or "omx(team): merge" in low
                    or "omx(team): auto-checkpoint" in low):
                    git_merge_count += 1
        wt_result = subprocess.run(
            ["git", "-C", repo, "worktree", "list", "--porcelain"],
            capture_output=True, text=True, timeout=10,
        )
        if wt_result.returncode == 0:
            git_worktrees_cleaned = team not in wt_result.stdout
        # If we have merge commits and worktrees are cleaned up, team completed
        if git_merge_count > 0 and git_worktrees_cleaned:
            git_completed = True
    except Exception:
        pass

    if git_completed:
        state = "completed-awaiting-review"
        terminal = True
        headline = f"OMX team `{team}` 완료 감지 (team state 정리됨, merge commit {git_merge_count}건)"
        details = f"omx team status=not-found but git shows {git_merge_count} merge commit(s), worktrees cleaned up"
        next_step = "diff/test 검수 후 최종 완료 판정"
        risk = "낮음"
    else:
        state = "blocked"
        terminal = False
        headline = f"OMX team `{team}` 상태 확인 명령 실패"
        details = shorten(raw or f"omx team status exit={rc}")
        next_step = "다음 체크까지 유지하지 말고 즉시 team name / tmux pane / repo path를 재확인"
        risk = "중간"
else:
    try:
        payload = json.loads(raw)
    except Exception:
        state = "blocked"
        terminal = False
        headline = f"OMX team `{team}` status JSON 파싱 실패"
        details = shorten(raw)
        next_step = "다음 체크까지 유지하지 말고 status 출력 형식과 monitor runner를 확인"
        risk = "중간"
    else:
        normalized = parse_shared_status(raw, rc)
        normalized_status = str(normalized.get("status") or "").strip().lower()
        raw_status = str(normalized.get("raw_status") or "").strip().lower()
        phase = str(normalized.get("phase") or "").strip()
        pending = int(normalized.get("pending") or 0)
        in_progress = int(normalized.get("in_progress") or 0)
        completed = int(normalized.get("completed") or 0)
        failed = int(normalized.get("failed") or 0)
        dead_workers = int(normalized.get("dead_workers") or 0)
        non_reporting_workers = int(normalized.get("non_reporting_workers") or 0)
        leader_pane_id = str(normalized.get("leader_pane_id") or "").strip() or None
        worker_pane_ids = {
            str(k): str(v).strip()
            for k, v in (normalized.get("worker_pane_ids") or {}).items()
            if str(v).strip()
        }
        if normalized_status == "parse_error":
            state = "blocked"
            terminal = False
            headline = f"OMX team `{team}` status JSON 파싱 실패"
            details = shorten(raw)
            next_step = "다음 체크까지 유지하지 말고 status 출력 형식과 monitor runner를 확인"
            risk = "중간"
        else:
            leader_pane_missing = bool(leader_pane_id) and not tmux_pane_exists(leader_pane_id)
            leader_pane_unresolved = bool(normalized.get("leader_pane_unresolved"))
            leader_pane_command = None if leader_pane_missing else tmux_pane_current_command(leader_pane_id)
            leader_pane_shell_idle = bool(leader_pane_command) and leader_pane_command in {"bash", "zsh", "sh", "fish"}
            leader_stall_candidate = (
                pending > 0
                and in_progress == 0
                and completed > 0
                and failed == 0
                and dead_workers == 0
                and non_reporting_workers == 0
            )
            if leader_stall_candidate:
                leader_stall_signature = f"{raw_status}|{phase}|{pending}|{completed}|{failed}|{dead_workers}|{non_reporting_workers}"
                if previous_leader_stall_signature == leader_stall_signature:
                    leader_stall_count = previous_leader_stall_count + 1
                else:
                    leader_stall_count = 1
            else:
                leader_stall_signature = None
                leader_stall_count = 0
            leader_stall = leader_stall_candidate and leader_stall_count >= 2

            deferred_nudge = load_deferred_leader_nudges(repo, team, observed_at_ms, attached_at_ms)
            deferred_leader_nudge_count = int(deferred_nudge.get("count") or 0)
            deferred_leader_missing_nudge_count = int(deferred_nudge.get("missingCount") or 0)
            deferred_leader_nudge_last_at_ms = deferred_nudge.get("lastAtMs")
            deferred_leader_nudge_last_at = deferred_nudge.get("lastAt")
            deferred_leader_nudge_commands = list(deferred_nudge.get("commands") or [])
            deferred_leader_nudge_reasons = list(deferred_nudge.get("reasons") or [])
            manual_review_recommended = False
            missing_leader_deferred = leader_pane_unresolved and (
                deferred_leader_missing_nudge_count >= 2
                or (deferred_leader_missing_nudge_count >= 1 and completed > 0)
            )
            worker_dead_blocked = dead_workers > 0 and (pending > 0 or in_progress > 0)
            if worker_dead_blocked:
                manual_review_recommended = True
                manual_review_reason = "worker_dead"
                terminal_review_state = "manual-supervisor-review"
            elif leader_pane_missing and (pending > 0 or in_progress > 0):
                manual_review_recommended = True
                manual_review_reason = "leader_pane_missing"
                terminal_review_state = "manual-supervisor-review"
            elif missing_leader_deferred:
                manual_review_recommended = True
                manual_review_reason = "leader_pane_unresolved"
                terminal_review_state = "manual-supervisor-review"
            elif leader_stall_candidate and leader_pane_shell_idle:
                manual_review_recommended = True
                manual_review_reason = "leader_shell_idle"
                terminal_review_state = "manual-supervisor-review"
            elif leader_stall_candidate and deferred_leader_nudge_count >= 3:
                manual_review_recommended = True
                manual_review_reason = "repeated_deferred_leader_nudge"
                terminal_review_state = "manual-supervisor-review"

            # Compact details — only include abnormal/actionable info
            detail_parts = []
            if cadence_gap_ms is not None:
                detail_parts.append(f"monitor_gap={human_duration(cadence_gap_ms)}")
            if leader_pane_missing:
                detail_parts.append("leader_pane_missing=true")
            if leader_pane_unresolved:
                detail_parts.append("leader_pane_unresolved=true")
            if leader_pane_shell_idle:
                detail_parts.append("leader_pane_shell_idle=true")
            if deferred_leader_nudge_count > 0:
                detail_parts.append(f"deferred_leader_nudge={deferred_leader_nudge_count}")
            if deferred_leader_missing_nudge_count > 0:
                detail_parts.append(f"deferred_leader_missing={deferred_leader_missing_nudge_count}")
            if dead_workers > 0:
                detail_parts.append(f"workers_dead={dead_workers}")
            if non_reporting_workers > 0:
                detail_parts.append(f"non_reporting={non_reporting_workers}")
            details = " | ".join(detail_parts) if detail_parts else ""

            if raw_status in {"missing", "not_found", "notfound", "absent"}:
                # Check if team actually completed (status gone but merge commits exist)
                _git_completed_inner = False
                _git_merge_count_inner = 0
                try:
                    _merge_log = subprocess.run(
                        ["git", "-C", repo, "log", "--oneline", "--merges", "-20"],
                        capture_output=True, text=True, timeout=10,
                    )
                    if _merge_log.returncode == 0:
                        _team_words = team.replace("-", " ").lower()
                        for _line in _merge_log.stdout.strip().splitlines():
                            _low = _line.lower()
                            if (_team_words in _low
                                or "merge commit" in _low
                                or "omx(team): merge" in _low
                                or "omx(team): auto-checkpoint" in _low):
                                _git_merge_count_inner += 1
                    _wt = subprocess.run(
                        ["git", "-C", repo, "worktree", "list", "--porcelain"],
                        capture_output=True, text=True, timeout=10,
                    )
                    _wt_clean = _wt.returncode == 0 and team not in _wt.stdout
                    if _git_merge_count_inner > 0 and _wt_clean:
                        _git_completed_inner = True
                except Exception:
                    pass

                if _git_completed_inner:
                    state = "completed-awaiting-review"
                    terminal = True
                    headline = f"`{team}` 완료 (team state 정리됨, merge {_git_merge_count_inner}건)"
                    next_step = "자동 review 시작됨 → diff/test 검수"
                else:
                    state = "blocked"
                    terminal = True
                    headline = f"`{team}` 팀을 찾지 못함"
                    next_step = "shutdown 여부/최종 검수 상태 확인 필요"
                    risk = "중간"
            elif failed > 0:
                state = "failed"
                terminal = True
                headline = f"`{team}` 실패 감지"
                next_step = "leader/worker 로그 확인 후 후속 조치"
                risk = "높음"
            elif pending == 0 and in_progress == 0 and completed > 0:
                state = "completed-awaiting-review"
                terminal = True
                headline = f"`{team}` 완료!"
                next_step = "자동 review 시작됨 → shutdown → diff → 테스트 → 검수"
            elif manual_review_recommended:
                state = "blocked"
                terminal = True
                if manual_review_reason == "worker_dead":
                    headline = f"`{team}` worker 사망 감지"
                    next_step = "force-shutdown review로 전환 필요"
                elif manual_review_reason == "leader_pane_missing":
                    headline = f"`{team}` leader pane 소실"
                    next_step = "force-shutdown review로 전환 필요"
                elif manual_review_reason == "leader_pane_unresolved":
                    headline = f"`{team}` leader pane 미확정 상태 지속"
                    next_step = "force-shutdown review로 전환 필요"
                elif manual_review_reason == "leader_shell_idle":
                    headline = f"`{team}` leader idle 상태"
                    next_step = "force-shutdown review로 전환 필요"
                elif manual_review_reason == "repeated_deferred_leader_nudge":
                    headline = f"`{team}` leader nudge 반복 실패"
                    next_step = "force-shutdown review로 전환 필요"
                else:
                    headline = f"`{team}` 수동 supervisor 검토 필요"
                    next_step = "force-shutdown review로 전환 필요"
                risk = "높음"
            elif non_reporting_workers > 0 and pending > 0 and in_progress == 0:
                state = "blocked"
                terminal = False
                headline = f"`{team}` worker non-reporting"
                next_step = "worker pane/leader 로그를 우선 확인하고 다음 체크에서 회복 여부 재판정"
                risk = "높음"
            elif leader_stall:
                state = "blocked"
                terminal = False
                headline = f"`{team}` leader stall 의심"
                next_step = "leader 개입 또는 shutdown 전환 판단 필요"
                risk = "중간"
            else:
                state = "progressing"
                terminal = False
                headline = f"`{team}` 진행 중"
                next_step = "다음 체크에서 재확인"
                if cadence_gap_ms is not None or non_reporting_workers > 0:
                    risk = "중간"

text = build_text(state, headline, details, next_step, risk=risk)
print(json.dumps({
    "team": team,
    "repo": repo,
    "state": state,
    "terminal": terminal,
    "text": text,
    "rawStatus": raw_status,
    "phase": phase,
    "counts": {
        "pending": pending,
        "in_progress": in_progress,
        "completed": completed,
        "failed": failed,
    },
    "workers": {
        "dead": dead_workers,
        "nonReporting": non_reporting_workers,
    },
    "leaderStall": leader_stall,
    "leaderStallCount": leader_stall_count,
    "leaderStallSignature": leader_stall_signature,
    "leaderPaneId": leader_pane_id,
    "leaderPaneMissing": leader_pane_missing,
    "leaderPaneUnresolved": leader_pane_unresolved,
    "leaderPaneCommand": leader_pane_command,
    "leaderPaneShellIdle": leader_pane_shell_idle,
    "deferredLeaderNudgeCount": deferred_leader_nudge_count,
    "deferredLeaderMissingNudgeCount": deferred_leader_missing_nudge_count,
    "deferredLeaderNudgeLastAtMs": deferred_leader_nudge_last_at_ms,
    "deferredLeaderNudgeLastAt": deferred_leader_nudge_last_at,
    "deferredLeaderNudgeCommands": deferred_leader_nudge_commands,
    "deferredLeaderNudgeReasons": deferred_leader_nudge_reasons,
    "manualReviewRecommended": manual_review_recommended,
    "manualReviewReason": manual_review_reason,
    "terminalReviewState": terminal_review_state or state,
    "observedAtMs": observed_at_ms,
    "observedAt": observed_at_iso,
    "nextExpectedRunAtMs": next_expected_run_at_ms,
    "nextExpectedRunAt": iso_from_ms(next_expected_run_at_ms),
    "lastSentAtMs": last_sent_at_ms,
    "lastSentAt": iso_from_ms(last_sent_at_ms),
    "cadenceGapMs": cadence_gap_ms,
    "cadenceGap": human_duration(cadence_gap_ms),
    "stateFile": str(state_path),
    "terminalHandoffFile": terminal_handoff_file,
}, ensure_ascii=False))
PY
)"

STATE="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["state"])' <<<"$STATUS_JSON")"
TERMINAL="$(python3 -c 'import json,sys; print("true" if json.load(sys.stdin)["terminal"] else "false")' <<<"$STATUS_JSON")"
TERMINAL_REVIEW_STATE="$(python3 -c 'import json,sys; payload=json.load(sys.stdin); print(payload.get("terminalReviewState") or payload.get("state") or "")' <<<"$STATUS_JSON")"
if [ -z "$TERMINAL_REVIEW_STATE" ]; then
  TERMINAL_REVIEW_STATE="$STATE"
fi
TEXT="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["text"])' <<<"$STATUS_JSON")"

if [ "$DRY_RUN" = true ]; then
  echo "[dry-run] team=$TEAM job=$JOB_NAME state=$STATE terminal=$TERMINAL terminal_review_state=$TERMINAL_REVIEW_STATE main_wake=$MAIN_WAKE auto_review=$AUTO_REVIEW"
  echo "[dry-run] state_file=$MONITOR_STATE_FILE"
  echo "[dry-run] terminal_handoff_file=$TERMINAL_HANDOFF_FILE"
  if [ "$TERMINAL" = true ]; then
    REVIEW_COMMAND="$(build_review_command "$TEAM" "$REPO" "$MONITOR_STATE_FILE" "$TERMINAL_HANDOFF_FILE")"
    echo "[dry-run] review_command=$REVIEW_COMMAND"
    if [ "$AUTO_REVIEW" = true ]; then
      dispatch_review_job "$REVIEW_COMMAND"
    fi
    if [ "$MAIN_WAKE" = true ]; then
      echo "[dry-run] main_wake_text=$(build_main_wake_text "$STATUS_JSON" "$TERMINAL_HANDOFF_FILE" "$REVIEW_COMMAND")"
    fi
  fi
  echo "$TEXT"
  exit 0
fi

if [ ! -f "$OPENCLAW_CONFIG" ]; then
  echo "openclaw config not found: $OPENCLAW_CONFIG" >&2
  exit 1
fi

BOT_TOKEN="$(python3 -c "import json;print(json.load(open('$OPENCLAW_CONFIG')).get('channels',{}).get('telegram',{}).get('botToken',''))")"
if [ -z "$BOT_TOKEN" ]; then
  echo "telegram bot token missing in $OPENCLAW_CONFIG" >&2
  exit 1
fi

curl -fsS "https://api.telegram.org/bot${BOT_TOKEN}/sendMessage" \
  -d "chat_id=${CHAT_ID}" \
  -d "message_thread_id=${TOPIC_ID}" \
  --data-urlencode "text=${TEXT}" \
  >/dev/null

SENT_AT_MS="$(epoch_ms)"
SENT_AT_ISO="$(iso_from_ms "$SENT_AT_MS")"

MONITOR_STATE_PATCH_JSON="$(STATUS_JSON_RAW="$STATUS_JSON" python3 - "$MONITOR_STATE_FILE" "$SENT_AT_MS" "$SENT_AT_ISO" "$REQUEST_CHAT_ID" "$REQUEST_TOPIC_ID" <<'PY'
import datetime
import json
import pathlib
import os
import sys

state_file, sent_at_ms_text, sent_at_iso, request_chat_id, request_topic_id = sys.argv[1:6]
sent_at_ms = int(sent_at_ms_text)
path = pathlib.Path(state_file)
current = {}
if path.exists():
    try:
        current = json.loads(path.read_text())
    except Exception:
        current = {}
status = json.loads(os.environ.get("STATUS_JSON_RAW", "{}"))
request = current.get("request") if isinstance(current.get("request"), dict) else {}
request_chat_id = request_chat_id or request.get("chatId") or None
request_topic_id = request_topic_id or request.get("topicId") or None
interval_ms = None
cadence = current.get("cadence") if isinstance(current.get("cadence"), dict) else {}
raw_interval_ms = cadence.get("intervalMs")
if isinstance(raw_interval_ms, int) and raw_interval_ms > 0:
    interval_ms = raw_interval_ms
next_expected_ms = sent_at_ms + interval_ms if interval_ms is not None else None
next_expected_iso = None
if next_expected_ms is not None:
    next_expected_iso = datetime.datetime.fromtimestamp(next_expected_ms / 1000, tz=datetime.timezone.utc).astimezone().isoformat(timespec="seconds")
patch = {
    "lastObservedAtMs": status.get("observedAtMs"),
    "lastObservedAt": status.get("observedAt"),
    "lastSentAtMs": sent_at_ms,
    "lastSentAt": sent_at_iso,
    "lastState": status.get("state"),
    "lastPhase": status.get("phase"),
    "lastCounts": status.get("counts"),
    "lastWorkers": status.get("workers"),
    "lastText": status.get("text"),
    "lastCadenceGapMs": status.get("cadenceGapMs"),
    "leaderStall": bool(status.get("leaderStall")),
    "leaderStallCount": status.get("leaderStallCount"),
    "leaderStallSignature": status.get("leaderStallSignature"),
    "deferredLeaderNudgeCount": status.get("deferredLeaderNudgeCount"),
    "deferredLeaderNudgeLastAtMs": status.get("deferredLeaderNudgeLastAtMs"),
    "deferredLeaderNudgeLastAt": status.get("deferredLeaderNudgeLastAt"),
    "deferredLeaderNudgeCommands": status.get("deferredLeaderNudgeCommands"),
    "manualReviewRecommended": bool(status.get("manualReviewRecommended")),
    "manualReviewReason": status.get("manualReviewReason"),
    "terminalReviewState": status.get("terminalReviewState"),
    "terminal": bool(status.get("terminal")),
    "nextExpectedRunAtMs": next_expected_ms,
    "nextExpectedRunAt": next_expected_iso,
    "request": {
        "chatId": request_chat_id,
        "topicId": request_topic_id,
    },
}
print(json.dumps(patch, ensure_ascii=False))
PY
)"
state_merge_file "$MONITOR_STATE_FILE" omx-monitor-run send_status_update "$MONITOR_STATE_PATCH_JSON" >/dev/null

echo "$TEXT"

echo "[omx-monitor-run] state_file=$MONITOR_STATE_FILE"

if [ "$TERMINAL" = true ]; then
  TERMINAL_HANDOFF_PATCH_JSON="$(STATUS_JSON_RAW="$STATUS_JSON" python3 - "$MONITOR_STATE_FILE" "$SENT_AT_MS" "$SENT_AT_ISO" <<'PY'
import json
import os
import sys

state_file, sent_at_ms_text, sent_at_iso = sys.argv[1:4]
sent_at_ms = int(sent_at_ms_text)
status = json.loads(os.environ.get("STATUS_JSON_RAW", "{}"))
terminal_review_state = status.get("terminalReviewState") or status.get("state")
next_action = "shutdown -> diff -> tests -> verdict"
if terminal_review_state == "manual-supervisor-review":
    next_action = "force-shutdown -> diff -> tests -> verdict"
payload = {
    "team": status.get("team"),
    "repo": status.get("repo"),
    "terminalState": terminal_review_state,
    "phase": status.get("phase"),
    "counts": status.get("counts"),
    "text": status.get("text"),
    "observedAtMs": status.get("observedAtMs"),
    "observedAt": status.get("observedAt"),
    "sentAtMs": sent_at_ms,
    "sentAt": sent_at_iso,
    "stateFile": state_file,
    "reviewRequired": True,
    "manualReviewRecommended": bool(status.get("manualReviewRecommended")),
    "manualReviewReason": status.get("manualReviewReason"),
    "nextAction": next_action,
}
print(json.dumps(payload, ensure_ascii=False))
PY
)"
  state_merge_file "$TERMINAL_HANDOFF_FILE" omx-monitor-run terminal_handoff_written "$TERMINAL_HANDOFF_PATCH_JSON" >/dev/null
  REVIEW_COMMAND="$(build_review_command "$TEAM" "$REPO" "$MONITOR_STATE_FILE" "$TERMINAL_HANDOFF_FILE")"
  REVIEW_COMMAND_PATCH_JSON="$(python3 - "$REVIEW_COMMAND" <<'PY'
import json
import sys
review_command = sys.argv[1]
payload = {
    "reviewCommand": review_command,
    "reviewScript": "${OMX_WORKSPACE_ROOT:-$HOME/.openclaw/workspace}/work/omx-terminal-review.sh",
}
print(json.dumps(payload, ensure_ascii=False))
PY
)"
  state_merge_file "$TERMINAL_HANDOFF_FILE" omx-monitor-run review_command_attached "$REVIEW_COMMAND_PATCH_JSON" >/dev/null
  state_merge_file "$MONITOR_STATE_FILE" omx-monitor-run review_command_attached "$REVIEW_COMMAND_PATCH_JSON" >/dev/null
  echo "[omx-monitor-run] terminal_handoff_file=$TERMINAL_HANDOFF_FILE"
  echo "[omx-monitor-run] review_command=$REVIEW_COMMAND"

  # Direct terminal notification to alert topic (independent of main wake)
  TERMINAL_EMOJI="✅"
  TERMINAL_LABEL="완료"
  if [ "$STATE" = "failed" ]; then
    TERMINAL_EMOJI="🔴"
    TERMINAL_LABEL="실패"
  elif [ "$STATE" = "blocked" ]; then
    TERMINAL_EMOJI="🟠"
    TERMINAL_LABEL="개입 필요"
  fi
  TERMINAL_COUNTS="$(STATUS_JSON_RAW="$STATUS_JSON" python3 - <<'PY'
import json
import os
status = json.loads(os.environ.get('STATUS_JSON_RAW', '{}'))
counts = status.get('counts') or {}
completed = int(counts.get('completed') or 0)
failed = int(counts.get('failed') or 0)
total = 0
for value in counts.values():
    try:
        total += int(value or 0)
    except Exception:
        pass
print(f"done {completed}/{total}, failed {failed}")
PY
)"
  TERMINAL_NOTIFY="${TERMINAL_EMOJI} OMX \`${TEAM}\` ${TERMINAL_LABEL} — ${TERMINAL_COUNTS}. Auto-review 시작됨."
  # Send to alert topic
  curl -fsS "https://api.telegram.org/bot${BOT_TOKEN}/sendMessage" \
    -d "chat_id=${CHAT_ID}" \
    -d "message_thread_id=${TOPIC_ID}" \
    --data-urlencode "text=${TERMINAL_NOTIFY}" \
    >/dev/null 2>&1 || true
  # Also send to the request-origin topic when provided (not hardcoded to dev topic)
  if [ -n "$REQUEST_CHAT_ID" ] && [ -n "$REQUEST_TOPIC_ID" ]; then
    if [ "$REQUEST_CHAT_ID" != "$CHAT_ID" ] || [ "$REQUEST_TOPIC_ID" != "$TOPIC_ID" ]; then
      curl -fsS "https://api.telegram.org/bot${BOT_TOKEN}/sendMessage" \
        -d "chat_id=${REQUEST_CHAT_ID}" \
        -d "message_thread_id=${REQUEST_TOPIC_ID}" \
        --data-urlencode "text=${TERMINAL_NOTIFY}" \
        >/dev/null 2>&1 || true
      echo "[omx-monitor-run] terminal_direct_notify=sent (alert+request-topic)"
    else
      echo "[omx-monitor-run] terminal_direct_notify=sent (alert-only; request topic matches alert topic)"
    fi
  else
    echo "[omx-monitor-run] terminal_direct_notify=sent (alert-only; no request topic)"
  fi

  if [ "$AUTO_REVIEW" = true ]; then
    dispatch_review_job "$REVIEW_COMMAND"
    echo "[omx-monitor-run] dedicated_review=dispatched"
  fi

  if [ "$MAIN_WAKE" = true ]; then
    MAIN_WAKE_ALREADY_SENT="$(main_wake_already_sent "$MONITOR_STATE_FILE")"
    if [ "$MAIN_WAKE_ALREADY_SENT" != true ]; then
      MAIN_WAKE_TEXT="$(build_main_wake_text "$STATUS_JSON" "$TERMINAL_HANDOFF_FILE" "$REVIEW_COMMAND")"
      set +e
      OPENCLAW_WAKE_OUTPUT="$(openclaw system event --text "$MAIN_WAKE_TEXT" --mode now --json 2>&1)"
      OPENCLAW_WAKE_RC=$?
      set -e
      if [ "$OPENCLAW_WAKE_RC" -eq 0 ]; then
        MAIN_WAKE_SENT_AT_MS="$(epoch_ms)"
        MAIN_WAKE_SENT_AT_ISO="$(iso_from_ms "$MAIN_WAKE_SENT_AT_MS")"
        MAIN_WAKE_PATCH_JSON="$(python3 - "$MAIN_WAKE_SENT_AT_MS" "$MAIN_WAKE_SENT_AT_ISO" "$MAIN_WAKE_TEXT" <<'PY'
import json
import sys
sent_at_ms_text, sent_at_iso, wake_text = sys.argv[1:4]
sent_at_ms = int(sent_at_ms_text)
payload = {
    "mainWakeSentAtMs": sent_at_ms,
    "mainWakeSentAt": sent_at_iso,
    "mainWakeText": wake_text,
}
print(json.dumps(payload, ensure_ascii=False))
PY
)"
        state_merge_file "$MONITOR_STATE_FILE" omx-monitor-run main_wake_sent "$MAIN_WAKE_PATCH_JSON" >/dev/null
        echo "[omx-monitor-run] main_session_wake=sent"
      else
        echo "[omx-monitor-run] WARNING: main session wake failed (rc=$OPENCLAW_WAKE_RC)" >&2
        echo "$OPENCLAW_WAKE_OUTPUT" >&2
      fi
    else
      echo "[omx-monitor-run] main_session_wake=already-sent"
    fi
  fi

  RAW_CRON_LIST="$(openclaw cron list --all --json 2>/dev/null || true)"
  if [ -n "$RAW_CRON_LIST" ]; then
    while IFS= read -r job_id; do
      if [ -n "$job_id" ]; then
        openclaw cron remove "$job_id" >/dev/null
      fi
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
fi

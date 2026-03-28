#!/bin/bash
set -euo pipefail

OPENCLAW_CONFIG="${HOME}/.openclaw/openclaw.json"
OBJECTIVE_GUARD="${OMX_WORKSPACE_ROOT:-$HOME/.openclaw/workspace}/work/omx-objective-guard.sh"
SHIP_DECISION_GUARD="${OMX_WORKSPACE_ROOT:-$HOME/.openclaw/workspace}/work/omx-ship-decision-guard.sh"
STATE_HELPER="${OMX_WORKSPACE_ROOT:-$HOME/.openclaw/workspace}/work/omx-state-update.py"

TEAM=""
REPO="$(pwd)"
HANDOFF_FILE=""
STATE_FILE=""
RANGE=""
VERIFY_CMD=""
MANUAL_REVIEW_RECOMMENDED=""
CLEAN_TERMINAL_HANDOFF=false
NO_SHUTDOWN=false
FORCE_SHUTDOWN=false
DRY_RUN=false
REPORT=true
CHAT_ID="-1000000000000"
TOPIC_ID="454"
REQUEST_CHAT_ID=""
REQUEST_TOPIC_ID=""

usage() {
  cat <<'EOF'
usage: omx-terminal-review.sh [options]

options:
  --team <name>         OMX team name (required unless present in handoff file)
  --repo <path>         Repo/cwd for git review and optional verification (default: current dir)
  --handoff-file <path> Terminal handoff json written by omx-monitor-run.sh
  --state-file <path>   Monitor state json (optional; inferred from handoff when present)
  --range <git-range>   Explicit review range (default: inferred from launchHead / main merge-base / HEAD~5)
  --verify-cmd <cmd>    Verification command to run inside repo after review scaffold
  --chat-id <id>        Telegram chat id for review lifecycle messages (default: -1000000000000)
  --topic-id <id>       Telegram forum topic id / message_thread_id (default: 454)
  --no-report           Do not send start/finish alert topic messages
  --no-shutdown         Skip `omx team shutdown <team>` best-effort step
  --force-shutdown      Use `omx team shutdown <team> --force` for abort/review handoff
  --dry-run             Print planned actions without executing shutdown or verification
  -h, --help            Show help
EOF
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
if isinstance(value, bool):
    print("true" if value else "false")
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
    --skip-transition-guard \
    "$@"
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
  if [ "$REPORT" != true ]; then
    return 0
  fi
  if [ "$DRY_RUN" = true ]; then
    echo "[dry-run] review_alert=$text"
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

send_request_topic_message() {
  local text="$1"
  if [ -z "$REQUEST_CHAT_ID" ] || [ -z "$REQUEST_TOPIC_ID" ]; then
    return 1
  fi
  if [ "$DRY_RUN" = true ]; then
    echo "[dry-run] requester_topic_message chat_id=$REQUEST_CHAT_ID topic_id=$REQUEST_TOPIC_ID text=$text"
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
    -d "chat_id=${REQUEST_CHAT_ID}" \
    -d "message_thread_id=${REQUEST_TOPIC_ID}" \
    --data-urlencode "text=${text}" \
    >/dev/null
}


load_request_routing() {
  if [ -z "$STATE_FILE" ] || [ ! -f "$STATE_FILE" ]; then
    return 0
  fi
  local routing
  routing="$(python3 - "$STATE_FILE" <<'PY'
import json
import pathlib
import sys
path = pathlib.Path(sys.argv[1])
try:
    payload = json.loads(path.read_text())
except Exception:
    payload = {}
request = payload.get('request') if isinstance(payload.get('request'), dict) else {}
for value in [
    request.get('chatId') or '',
    request.get('topicId') or '',
]:
    print(value)
PY
)"
  REQUEST_CHAT_ID="$(printf '%s\n' "$routing" | sed -n '1p')"
  REQUEST_TOPIC_ID="$(printf '%s\n' "$routing" | sed -n '2p')"
}

build_requester_handoff_text() {
  local review_status="$1"
  TEAM_NAME="$TEAM" REVIEW_STATUS="$review_status" REVIEW_RUN_PATH="$REVIEW_RUN_FILE" STATE_PATH="$STATE_FILE" python3 - <<'PY'
import json
import os
import pathlib

team = os.environ.get('TEAM_NAME', '')
review_status = os.environ.get('REVIEW_STATUS', '')
review_run_file = os.environ.get('REVIEW_RUN_PATH', '')
state_file = os.environ.get('STATE_PATH', '')
review = {}
state = {}
for path_str, target in [(review_run_file, 'review'), (state_file, 'state')]:
    p = pathlib.Path(path_str) if path_str else None
    if not p or not p.exists():
        continue
    try:
        data = json.loads(p.read_text())
    except Exception:
        data = {}
    if target == 'review':
        review = data
    else:
        state = data

final_ready = review.get('finalReady')
objective_ready = review.get('objectiveFinalReady')
ship_ready = review.get('shipDecisionReady')
terminal_state = review.get('terminalState') or state.get('terminalReviewState') or state.get('lastState')
counts = state.get('lastCounts') if isinstance(state.get('lastCounts'), dict) else {}
completed = counts.get('completed')
failed = counts.get('failed')

terminal_state_labels = {
    'completed-awaiting-review': '검토 인계',
    'manual-supervisor-review': '수동 검토 필요',
    'failed': '실패',
    'blocked': '막힘',
}

def render_terminal_state(value: object) -> str:
    text = str(value or '').strip()
    if not text:
        return ''
    return terminal_state_labels.get(text, text.replace('-', ' '))

if review_status != 'success':
    headline = f'🔴 OMX 자동 검토 실패 — {team}'
    status_line = '상태=막힘'
    next_action = '결과를 확인하고 수정/재시도를 정하면 됩니다.'
elif final_ready is True:
    headline = f'✅ OMX 자동 검토 완료 — {team}'
    status_line = '상태=완료'
    next_action = '최종 요약만 정리하면 됩니다.'
elif objective_ready is not True:
    headline = f'📋 OMX 자동 검토 완료 — {team}'
    status_line = '상태=추가 확인 필요'
    next_action = '남은 체크를 정리하면 됩니다.'
elif ship_ready is not True:
    headline = f'📋 OMX 자동 검토 완료 — {team}'
    status_line = '상태=배포 결정 필요'
    next_action = '커밋/푸시 결정을 정리하면 됩니다.'
else:
    headline = f'📋 OMX 자동 검토 완료 — {team}'
    status_line = '상태=마감 대기'
    next_action = '남은 마감 단계만 확인하면 됩니다.'

parts = [headline, status_line]
if terminal_state:
    parts.append(f'종료={render_terminal_state(terminal_state)}')
if completed is not None or failed is not None:
    parts.append(f'집계=완료 {completed or 0} / 실패 {failed or 0}')
parts.append(f'다음={next_action}')
print(' | '.join(parts))
PY
}

send_requester_handoff() {
  local review_status="$1"
  if [ -z "$REQUEST_CHAT_ID" ] || [ -z "$REQUEST_TOPIC_ID" ]; then
    echo "[omx-terminal-review] requester_handoff=skipped (no request topic routing)"
    return 0
  fi
  local handoff_text
  handoff_text="$(build_requester_handoff_text "$review_status")"
  if [ -z "$handoff_text" ]; then
    echo "[omx-terminal-review] WARNING: requester handoff text empty" >&2
    return 1
  fi
  if [ "$DRY_RUN" = true ]; then
    echo "[dry-run] requester_handoff_chat_id=${REQUEST_CHAT_ID} topic_id=${REQUEST_TOPIC_ID}"
    echo "[dry-run] requester_handoff_text=$handoff_text"
    return 0
  fi
  set +e
  send_request_topic_message "$handoff_text"
  local rc=$?
  set -e
  if [ "$rc" -eq 0 ]; then
    echo "[omx-terminal-review] requester_handoff=sent via=topic chat_id=${REQUEST_CHAT_ID} topic_id=${REQUEST_TOPIC_ID}"
  else
    echo "[omx-terminal-review] WARNING: requester handoff failed (rc=$rc)" >&2
  fi
  return $rc
}

resolve_range() {
  local repo="$1"
  local state_file="$2"
  local launch_head=""
  if [ -n "$state_file" ] && [ -f "$state_file" ]; then
    launch_head="$(json_field "$state_file" launchHead || true)"
    if [ -n "$launch_head" ]; then
      printf '%s..HEAD\n' "$launch_head"
      return 0
    fi
  fi

  if git -C "$repo" rev-parse --verify refs/heads/main >/dev/null 2>&1; then
    local base
    base="$(git -C "$repo" merge-base HEAD main 2>/dev/null || true)"
    if [ -n "$base" ]; then
      printf '%s..HEAD\n' "$base"
      return 0
    fi
  fi

  if git -C "$repo" rev-parse --verify refs/heads/master >/dev/null 2>&1; then
    local base
    base="$(git -C "$repo" merge-base HEAD master 2>/dev/null || true)"
    if [ -n "$base" ]; then
      printf '%s..HEAD\n' "$base"
      return 0
    fi
  fi

  if git -C "$repo" rev-parse --verify HEAD~5 >/dev/null 2>&1; then
    printf 'HEAD~5..HEAD\n'
    return 0
  fi

  printf 'HEAD\n'
}

write_review_run_file() {
  local path="$1"
  local status="$2"
  local started_ms="$3"
  local started_iso="$4"
  local completed_ms="$5"
  local completed_iso="$6"
  local team="$7"
  local repo="$8"
  local range="$9"
  local verify_cmd="${10}"
  local handoff_file="${11}"
  local handoff_sent_at_ms="${12}"
  local terminal_state="${13}"
  local patch_json
  patch_json="$(python3 - "$status" "$started_ms" "$started_iso" "$completed_ms" "$completed_iso" "$team" "$repo" "$range" "$verify_cmd" "$handoff_file" "$handoff_sent_at_ms" "$terminal_state" <<'PY'
import json
import sys
(
    status,
    started_ms,
    started_iso,
    completed_ms,
    completed_iso,
    team,
    repo,
    review_range,
    verify_cmd,
    handoff_file,
    handoff_sent_at_ms,
    terminal_state,
) = sys.argv[1:13]
payload = {
    "team": team,
    "repo": repo,
    "status": status,
    "startedAtMs": int(started_ms),
    "startedAt": started_iso,
    "completedAtMs": int(completed_ms) if completed_ms else None,
    "completedAt": completed_iso or None,
    "reviewRange": review_range,
    "verifyCommand": verify_cmd or None,
    "handoffFile": handoff_file or None,
    "handoffSentAtMs": int(handoff_sent_at_ms) if handoff_sent_at_ms else None,
    "terminalState": terminal_state or None,
}
print(json.dumps(payload, ensure_ascii=False))
PY
)"
  state_merge_file "$path" omx-terminal-review review_run_update "$patch_json" >/dev/null
}

refresh_objective_guard() {
  if [ -z "$STATE_FILE" ] || [ ! -f "$STATE_FILE" ]; then
    OBJECTIVE_SUMMARY_JSON='{}'
    OBJECTIVE_REQUIRED=false
    OBJECTIVE_FINAL_READY=true
    return 0
  fi
  local objective_count
  objective_count="$(python3 -c 'import json,sys; data=json.load(open(sys.argv[1])); print(data.get("objectiveCount") or 0)' "$STATE_FILE" 2>/dev/null || true)"
  if [ -z "$objective_count" ] || [ "$objective_count" = "0" ]; then
    OBJECTIVE_SUMMARY_JSON='{}'
    OBJECTIVE_REQUIRED=false
    OBJECTIVE_FINAL_READY=true
    return 0
  fi
  bash "$OBJECTIVE_GUARD" init --review-file "$OBJECTIVE_REVIEW_FILE" --state-file "$STATE_FILE" >/dev/null
  OBJECTIVE_SUMMARY_JSON="$(bash "$OBJECTIVE_GUARD" summary --review-file "$OBJECTIVE_REVIEW_FILE")"
  OBJECTIVE_REQUIRED="$(python3 -c 'import json,sys; print("true" if json.load(sys.stdin).get("required") else "false")' <<<"$OBJECTIVE_SUMMARY_JSON")"
  OBJECTIVE_FINAL_READY="$(python3 -c 'import json,sys; print("true" if json.load(sys.stdin).get("finalReady") else "false")' <<<"$OBJECTIVE_SUMMARY_JSON")"
}

refresh_ship_decision_guard() {
  bash "$SHIP_DECISION_GUARD" init --review-file "$SHIP_DECISION_REVIEW_FILE" >/dev/null
  SHIP_DECISION_SUMMARY_JSON="$(bash "$SHIP_DECISION_GUARD" summary --review-file "$SHIP_DECISION_REVIEW_FILE")"
  SHIP_DECISION_READY="$(python3 -c 'import json,sys; print("true" if json.load(sys.stdin).get("ready") else "false")' <<<"$SHIP_DECISION_SUMMARY_JSON")"
}

recompute_final_ready() {
  if [ "$OBJECTIVE_FINAL_READY" = true ] && [ "$SHIP_DECISION_READY" = true ]; then
    FINAL_READY=true
  else
    FINAL_READY=false
  fi
}

merge_review_run_guard_meta() {
  [ -f "$REVIEW_RUN_FILE" ] || return 0
  local patch_json
  patch_json="$(OBJECTIVE_SUMMARY_JSON_RAW="$OBJECTIVE_SUMMARY_JSON" SHIP_DECISION_SUMMARY_JSON_RAW="$SHIP_DECISION_SUMMARY_JSON" SCOPE_FACTS_JSON_RAW="$SCOPE_FACTS_JSON" python3 - "$OBJECTIVE_REVIEW_FILE" "$SHIP_DECISION_REVIEW_FILE" <<'PY'
import json
import os
import pathlib
import sys
objective_review_file, ship_decision_review_file = sys.argv[1:3]
objective_summary_raw = os.environ.get("OBJECTIVE_SUMMARY_JSON_RAW", "").strip()
ship_summary_raw = os.environ.get("SHIP_DECISION_SUMMARY_JSON_RAW", "").strip()
scope_facts_raw = os.environ.get("SCOPE_FACTS_JSON_RAW", "").strip()
objective_summary = {}
ship_summary = {}
scope_facts = {}
if objective_summary_raw:
    try:
        objective_summary = json.loads(objective_summary_raw)
    except Exception:
        objective_summary = {}
if ship_summary_raw:
    try:
        ship_summary = json.loads(ship_summary_raw)
    except Exception:
        ship_summary = {}
if scope_facts_raw:
    try:
        scope_facts = json.loads(scope_facts_raw)
    except Exception:
        scope_facts = {}
final_ready = bool(objective_summary.get("finalReady", True)) and bool(ship_summary.get("ready", False))
payload = {
    "objectiveReviewFile": objective_review_file if pathlib.Path(objective_review_file).exists() else None,
    "objectiveGuard": objective_summary or None,
    "objectiveFinalReady": objective_summary.get("finalReady") if objective_summary else None,
    "shipDecisionReviewFile": ship_decision_review_file if pathlib.Path(ship_decision_review_file).exists() else None,
    "shipDecisionGuard": ship_summary or None,
    "shipDecisionReady": ship_summary.get("ready") if ship_summary else None,
    "scopeFacts": scope_facts or None,
    "finalReady": final_ready,
}
print(json.dumps(payload, ensure_ascii=False))
PY
)"
  state_merge_file "$REVIEW_RUN_FILE" omx-terminal-review review_guard_meta_update "$patch_json" >/dev/null
}

objective_ids_matching_regex() {
  local review_file="$1"
  local pattern="$2"
  python3 - "$review_file" "$pattern" <<'PY'
import json
import pathlib
import re
import sys
review_file = pathlib.Path(sys.argv[1])
pattern = sys.argv[2]
if not review_file.exists():
    raise SystemExit(0)
try:
    payload = json.loads(review_file.read_text())
except Exception:
    raise SystemExit(0)
regex = re.compile(pattern, re.IGNORECASE)
for item in payload.get("items", []):
    text = str(item.get("text") or "")
    status = str(item.get("status") or "")
    if status != "done" and regex.search(text):
        print(item.get("id") or "")
PY
}

mark_objectives_done_matching() {
  local pattern="$1"
  local evidence="$2"
  [ -f "$OBJECTIVE_REVIEW_FILE" ] || return 0
  while IFS= read -r objective_id; do
    [ -n "$objective_id" ] || continue
    bash "$OBJECTIVE_GUARD" mark --review-file "$OBJECTIVE_REVIEW_FILE" --id "$objective_id" --status done --evidence "$evidence" >/dev/null || true
  done < <(objective_ids_matching_regex "$OBJECTIVE_REVIEW_FILE" "$pattern")
}

objective_pending_only_cleanup() {
  [ -f "$OBJECTIVE_REVIEW_FILE" ] || { echo false; return 0; }
  python3 - "$OBJECTIVE_REVIEW_FILE" <<'PY'
import json
import pathlib
import re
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
pending = [str(item.get("text") or "") for item in payload.get("items", []) if item.get("status") == "pending"]
if not pending:
    print("false")
    raise SystemExit(0)
cleanup_re = re.compile(r'(watchdog|cleanup path|review cron\s*/\s*watchdog cleanup|cleanup)', re.IGNORECASE)
print("true" if all(cleanup_re.search(text) for text in pending) else "false")
PY
}

objective_ids_matching_rule() {
  local review_file="$1"
  local rule="$2"
  python3 - "$review_file" "$rule" <<'PY'
import json
import pathlib
import re
import sys

review_file = pathlib.Path(sys.argv[1])
rule = sys.argv[2]
if not review_file.exists():
    raise SystemExit(0)
try:
    payload = json.loads(review_file.read_text())
except Exception:
    raise SystemExit(0)

PASS_PATTERNS = (r"\bpass(?:es|ed)?\b", r"\bsucceed(?:s|ed)?\b", r"\bok\b")

def has_any(text, patterns):
    return any(re.search(pattern, text, re.IGNORECASE) for pattern in patterns)

def matches(rule_name, text):
    if rule_name == "unit_test_pass":
        return has_any(text, PASS_PATTERNS) and (
            has_any(text, (r"npm\s+run\s+test:unit", r"\btest:unit\b"))
            or (has_any(text, (r"\bunit\b",)) and has_any(text, (r"\btest(?:s)?\b",)))
        )
    if rule_name == "e2e_smoke_pass":
        return has_any(text, PASS_PATTERNS) and (
            has_any(text, (r"npm\s+run\s+test:e2e:smoke", r"\btest:e2e:smoke\b"))
            or (has_any(text, (r"\be2e\b",)) and has_any(text, (r"\bsmoke\b",)))
        )
    if rule_name == "clean_terminal_handoff":
        mentions_handoff = has_any(text, (r"\bterminal handoff\b", r"\bcompleted-awaiting-review\b", r"\bphase complete\b"))
        mentions_clean = has_any(text, (r"\bclean(?:ly)?\b", r"\bcompleted-awaiting-review\b", r"\bphase complete\b"))
        mentions_manual = has_any(text, (r"\bmanual\b", r"\bforce[- ]shutdown\b"))
        return mentions_handoff and mentions_clean and not mentions_manual
    if rule_name == "ship_recommendation_artifact":
        mentions_recommendation = has_any(text, (r"\brecommend(?:ation)?\b",))
        mentions_commit_push = has_any(text, (r"\bcommit\s*/\s*push\b",)) or (
            has_any(text, (r"\bcommit\b",)) and has_any(text, (r"\bpush\b",))
        )
        mentions_artifact = has_any(text, (r"\bartifact\b", r"\bgenerat(?:e|ed|es|ion)\b", r"\bcreated?\b", r"\bwritten\b", r"\bexists?\b"))
        mentions_ship_context = has_any(text, (r"\bship\b", r"\breview\b", r"\bdecision\b"))
        return mentions_recommendation and mentions_commit_push and (mentions_artifact or mentions_ship_context)
    return False

for item in payload.get("items", []):
    text = str(item.get("text") or "")
    status = str(item.get("status") or "")
    if status != "done" and matches(rule, text):
        print(item.get("id") or "")
PY
}

mark_objectives_done_matching_rule() {
  local rule="$1"
  local evidence="$2"
  [ -f "$OBJECTIVE_REVIEW_FILE" ] || return 0
  while IFS= read -r objective_id; do
    [ -n "$objective_id" ] || continue
    bash "$OBJECTIVE_GUARD" mark --review-file "$OBJECTIVE_REVIEW_FILE" --id "$objective_id" --status done --evidence "$evidence" >/dev/null || true
  done < <(objective_ids_matching_rule "$OBJECTIVE_REVIEW_FILE" "$rule")
}

ship_recommendation_artifact_ready() {
  [ -f "$SHIP_DECISION_REVIEW_FILE" ] || { echo false; return 0; }
  python3 - "$SHIP_DECISION_REVIEW_FILE" <<'PY'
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

def has_prefill(node):
    return isinstance(node, dict) and bool(node.get("lastUpdatedAt"))

ready = has_prefill(payload.get("commitRecommendation")) and has_prefill(payload.get("pushRecommendation"))
print("true" if ready else "false")
PY
}

refresh_scope_facts() {
  SCOPE_FACTS_JSON="$(python3 - "$OBJECTIVE_REVIEW_FILE" "$REPO" "$RANGE" <<'PY'
from __future__ import annotations
import json
import pathlib
import re
import subprocess
import sys

review_file = pathlib.Path(sys.argv[1])
repo = sys.argv[2]
review_range = sys.argv[3]

items = []
if review_file.exists():
    try:
        payload = json.loads(review_file.read_text())
    except Exception:
        payload = {}
    items = [str(item.get("text") or "") for item in payload.get("items", []) if str(item.get("text") or "").strip()]

def has_any(text: str, patterns: tuple[str, ...]) -> bool:
    return any(re.search(pattern, text, re.IGNORECASE) for pattern in patterns)

def is_operational(text: str) -> bool:
    return has_any(text, (
        r"\bterminal handoff\b",
        r"\bcompleted-awaiting-review\b",
        r"\bmanual-supervisor-review\b",
        r"\bmonitor\b",
        r"\bwatchdog\b",
        r"\bcron\b",
        r"\breview(?:-run)?\b",
        r"\bship\b.*\brecommend",
        r"\brecommend(?:ation)?\b",
        r"\bcommit\b",
        r"\bpush\b",
        r"\bcleanup\b",
        r"\bshutdown\b",
    ))

def is_test_like(text: str) -> bool:
    return has_any(text, (
        r"\btest(?:s)?\b",
        r"\bsmoke\b",
        r"\be2e\b",
        r"\bunit\b",
        r"\bcoverage\b",
        r"\bspec\b",
        r"\bfixture(?:s)?\b",
        r"\bassert(?:ion|ions)?\b",
        r"\bregression\b",
        r"\bqa\b",
    ))

core_items = [text for text in items if not is_operational(text)]
if not core_items:
    core_items = [text for text in items if is_test_like(text)]
test_only_intent = bool(core_items) and all(is_test_like(text) for text in core_items)

proc = subprocess.run(
    ["git", "diff", "--name-only", review_range, "--"],
    cwd=repo,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    text=True,
)
changed_files = [line.strip() for line in proc.stdout.splitlines() if line.strip()] if proc.returncode == 0 else []

def is_non_test_file(path_text: str) -> bool:
    lower = path_text.lower()
    if re.search(r"(^|/)(tests?|__tests__|specs?|fixtures?|mocks?)(/|$)", lower):
        return False
    if re.search(r"\.(test|spec)\.[^.]+$", lower):
        return False
    if re.search(r"(^|/)(docs?|memory|\.github)(/|$)", lower):
        return False
    if lower.endswith(".md"):
        return False
    return True

non_test_files = [path for path in changed_files if is_non_test_file(path)]
scope_facts = {
    "testOnlyIntent": test_only_intent,
    "nonTestFilesChanged": bool(non_test_files),
    "possibleScopeDrift": bool(test_only_intent and non_test_files),
    "changedFileCount": len(changed_files),
    "nonTestFileCount": len(non_test_files),
}
print(json.dumps(scope_facts, ensure_ascii=False))
PY
)"
}

auto_mark_review_objectives() {
  [ "$OBJECTIVE_REQUIRED" = true ] || return 0
  [ -f "$OBJECTIVE_REVIEW_FILE" ] || return 0
  mark_objectives_done_matching 'targeted.*test.*pass|new tests pass|focused unit test|focused tests pass' "terminal review verification passed"
  if [ -n "$VERIFY_CMD" ] && printf '%s' "$VERIFY_CMD" | grep -q 'npm run test:unit'; then
    mark_objectives_done_matching_rule "unit_test_pass" "verify command passed: $VERIFY_CMD"
  fi
  if [ -n "$VERIFY_CMD" ] && printf '%s' "$VERIFY_CMD" | grep -q 'test:e2e:smoke'; then
    mark_objectives_done_matching_rule "e2e_smoke_pass" "verify command passed: $VERIFY_CMD"
  fi
  if [ "$CLEAN_TERMINAL_HANDOFF" = true ] && [ -n "$HANDOFF_FILE" ] && [ -f "$HANDOFF_FILE" ]; then
    mark_objectives_done_matching_rule "clean_terminal_handoff" "clean terminal handoff observed via $HANDOFF_FILE"
  fi
  if [ "$(ship_recommendation_artifact_ready)" = true ]; then
    mark_objectives_done_matching_rule "ship_recommendation_artifact" "ship recommendation artifact generated in $SHIP_DECISION_REVIEW_FILE"
  fi
}

compute_ship_recommendations() {
  local verify_state="${1:-not-run}"
  python3 - "$REPO" "$RANGE" "$VERIFY_CMD" "$verify_state" "$SCOPE_FACTS_JSON" <<'PY'
from __future__ import annotations
import json
import subprocess
import sys

repo, review_range, verify_cmd, verify_state, scope_facts_raw = sys.argv[1:6]
try:
    scope_facts = json.loads(scope_facts_raw) if scope_facts_raw else {}
except Exception:
    scope_facts = {}


def git(*args: str):
    proc = subprocess.run(
        ["git", *args],
        cwd=repo,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    return proc.returncode, proc.stdout.strip(), proc.stderr.strip()


branch_rc, branch_out, _ = git("symbolic-ref", "--quiet", "--short", "HEAD")
branch = branch_out if branch_rc == 0 and branch_out else "HEAD"
status_rc, status_out, _ = git("status", "--porcelain")
dirty = bool(status_out.strip()) if status_rc == 0 else True
file_rc, file_out, _ = git("diff", "--name-only", review_range, "--")
file_count = len([line for line in file_out.splitlines() if line.strip()]) if file_rc == 0 else 0
commit_rc, commit_out, _ = git("rev-list", "--count", review_range)
try:
    commit_count = int(commit_out) if commit_rc == 0 and commit_out else 0
except Exception:
    commit_count = 0
upstream_rc, upstream_out, _ = git("rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}")
upstream = upstream_out if upstream_rc == 0 and upstream_out else None
behind = 0
ahead = 0
if upstream:
    ahead_rc, ahead_out, _ = git("rev-list", "--left-right", "--count", f"{upstream}...HEAD")
    if ahead_rc == 0 and ahead_out:
        parts = ahead_out.split()
        if len(parts) >= 2:
            try:
                behind = int(parts[0])
                ahead = int(parts[1])
            except Exception:
                behind = 0
                ahead = 0

source = "omx-terminal-review:auto-prefill"
commit_rec = {"decision": "pending", "evidence": None, "source": source}
push_rec = {"decision": "pending", "evidence": None, "source": source}

if verify_state != "passed":
    if verify_state == "missing":
        reason = "no verify command hint detected; leave commit/push as explicit operator decisions"
    else:
        reason = "verification has not passed yet; leave commit/push as explicit operator decisions"
    commit_rec.update({"decision": "pending", "evidence": reason})
    push_rec.update({"decision": "pending", "evidence": reason})
elif scope_facts.get("possibleScopeDrift"):
    changed = scope_facts.get("changedFileCount")
    non_test = scope_facts.get("nonTestFileCount")
    reason = (
        "possible scope drift detected: objectives read as test-only, "
        f"but review range {review_range} changed {changed} file(s) including {non_test} non-test file(s); "
        "leave commit/push as explicit operator decisions"
    )
    commit_rec.update({"decision": "pending", "evidence": reason})
    push_rec.update({"decision": "pending", "evidence": reason})
elif branch == "HEAD":
    reason = "detached HEAD after review; do not prefill ship decisions until the work is attached to a branch"
    commit_rec.update({"decision": "rejected", "evidence": reason})
    push_rec.update({"decision": "rejected", "evidence": reason})
elif dirty:
    reason = "repo still has uncommitted changes after review; resolve working tree state before ship decisions"
    commit_rec.update({"decision": "rejected", "evidence": reason})
    push_rec.update({"decision": "rejected", "evidence": reason})
elif file_count == 0 and commit_count == 0:
    reason = f"review range {review_range} has no changed files or commits to ship"
    commit_rec.update({"decision": "rejected", "evidence": reason})
    push_rec.update({"decision": "rejected", "evidence": reason})
else:
    commit_reason = f"review passed on branch {branch}; range {review_range} contains {commit_count} commit(s) and {file_count} changed file(s) with a clean working tree"
    commit_rec.update({"decision": "accepted", "evidence": commit_reason})
    if branch in {"main", "master"}:
        push_reason = f"current branch is {branch}; keep push as a manual operator decision even though technical review passed"
        push_rec.update({"decision": "rejected", "evidence": push_reason})
    elif upstream is None:
        push_reason = f"branch {branch} has no upstream yet; technical review passed, so publishing this review branch is a reasonable next step if you want PR visibility"
        push_rec.update({"decision": "accepted", "evidence": push_reason})
    elif ahead <= 0 and behind > 0:
        push_reason = f"branch {branch} is behind {upstream} by {behind} commit(s) and not ahead; pushing would not publish the reviewed work"
        push_rec.update({"decision": "rejected", "evidence": push_reason})
    elif ahead <= 0:
        push_reason = f"branch {branch} is not ahead of {upstream}; there is nothing new to push"
        push_rec.update({"decision": "rejected", "evidence": push_reason})
    else:
        behind_suffix = f", behind by {behind}" if behind > 0 else ""
        push_reason = f"branch {branch} is ahead of {upstream} by {ahead} commit(s){behind_suffix}; technical review passed, so pushing the branch is a reasonable next step if you want to publish it"
        push_rec.update({"decision": "accepted", "evidence": push_reason})

print(json.dumps({
    "verifyState": verify_state,
    "branch": branch,
    "upstream": upstream,
    "dirty": dirty,
    "reviewRange": review_range,
    "commitCount": commit_count,
    "fileCount": file_count,
    "ahead": ahead,
    "behind": behind,
    "commit": commit_rec,
    "push": push_rec,
}, ensure_ascii=False))
PY
}

apply_ship_recommendations() {
  local verify_state="${1:-not-run}"
  SHIP_RECOMMENDATION_JSON="$(compute_ship_recommendations "$verify_state")"
  local commit_decision commit_evidence push_decision push_evidence
  commit_decision="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("commit",{}).get("decision","pending"))' <<<"$SHIP_RECOMMENDATION_JSON")"
  commit_evidence="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("commit",{}).get("evidence") or "")' <<<"$SHIP_RECOMMENDATION_JSON")"
  push_decision="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("push",{}).get("decision","pending"))' <<<"$SHIP_RECOMMENDATION_JSON")"
  push_evidence="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("push",{}).get("evidence") or "")' <<<"$SHIP_RECOMMENDATION_JSON")"
  bash "$SHIP_DECISION_GUARD" recommend --review-file "$SHIP_DECISION_REVIEW_FILE" --kind commit --decision "$commit_decision" --evidence "$commit_evidence" --source "omx-terminal-review:auto-prefill" >/dev/null
  bash "$SHIP_DECISION_GUARD" recommend --review-file "$SHIP_DECISION_REVIEW_FILE" --kind push --decision "$push_decision" --evidence "$push_evidence" --source "omx-terminal-review:auto-prefill" >/dev/null
}

print_ship_recommendations() {
  local source_json="${1:-$SHIP_DECISION_SUMMARY_JSON}"
  local commit_decision commit_evidence push_decision push_evidence
  commit_decision="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("commitRecommendation",{}).get("decision","pending"))' <<<"$source_json")"
  commit_evidence="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("commitRecommendation",{}).get("evidence") or "")' <<<"$source_json")"
  push_decision="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("pushRecommendation",{}).get("decision","pending"))' <<<"$source_json")"
  push_evidence="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("pushRecommendation",{}).get("evidence") or "")' <<<"$source_json")"
  echo "- auto-prefill suggestion: commit=${commit_decision}"
  if [ -n "$commit_evidence" ]; then
    echo "  evidence: $commit_evidence"
  fi
  echo "- auto-prefill suggestion: push=${push_decision}"
  if [ -n "$push_evidence" ]; then
    echo "  evidence: $push_evidence"
  fi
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
    --range)
      RANGE="${2:-}"
      shift 2
      ;;
    --verify-cmd)
      VERIFY_CMD="${2:-}"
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
    --no-report)
      REPORT=false
      shift
      ;;
    --no-shutdown)
      NO_SHUTDOWN=true
      shift
      ;;
    --force-shutdown)
      FORCE_SHUTDOWN=true
      shift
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

if [ -n "$HANDOFF_FILE" ] && [ -f "$HANDOFF_FILE" ]; then
  if [ -z "$TEAM" ]; then
    TEAM="$(json_field "$HANDOFF_FILE" team || true)"
  fi
  if [ -z "$STATE_FILE" ]; then
    STATE_FILE="$(json_field "$HANDOFF_FILE" stateFile || true)"
  fi
  if [ -z "$REPO" ] || [ "$REPO" = "$(pwd)" ]; then
    HANDOFF_REPO="$(json_field "$HANDOFF_FILE" repo || true)"
    if [ -n "$HANDOFF_REPO" ]; then
      REPO="$HANDOFF_REPO"
    fi
  fi
fi

if [ -z "$TEAM" ]; then
  echo "--team is required (or provide handoff file with team)" >&2
  usage >&2
  exit 1
fi

if [ ! -d "$REPO" ]; then
  echo "repo not found: $REPO" >&2
  exit 1
fi

if [ -z "$VERIFY_CMD" ] && [ -n "$STATE_FILE" ] && [ -f "$STATE_FILE" ]; then
  VERIFY_CMD="$(json_field "$STATE_FILE" verifyCommandHint || true)"
fi

if [ -z "$RANGE" ]; then
  RANGE="$(resolve_range "$REPO" "$STATE_FILE")"
fi

HANDOFF_SENT_AT_MS=""
TERMINAL_STATE=""
if [ -n "$HANDOFF_FILE" ] && [ -f "$HANDOFF_FILE" ]; then
  HANDOFF_SENT_AT_MS="$(json_field "$HANDOFF_FILE" sentAtMs || true)"
  TERMINAL_STATE="$(json_field "$HANDOFF_FILE" terminalState || true)"
  MANUAL_REVIEW_RECOMMENDED="$(json_field "$HANDOFF_FILE" manualReviewRecommended || true)"
fi
if [ "$TERMINAL_STATE" = "manual-supervisor-review" ] && [ "$NO_SHUTDOWN" != true ]; then
  FORCE_SHUTDOWN=true
fi
if [ "$TERMINAL_STATE" = "completed-awaiting-review" ] && [ "$MANUAL_REVIEW_RECOMMENDED" != "true" ]; then
  CLEAN_TERMINAL_HANDOFF=true
fi

REVIEW_RUN_FILE="$REPO/.omx/state/monitor/${TEAM}-review-run.json"
REVIEW_LOCK_DIR="$REPO/.omx/state/monitor/${TEAM}-review.lock"
OBJECTIVE_REVIEW_FILE="$REPO/.omx/state/monitor/${TEAM}-objective-review.json"
SHIP_DECISION_REVIEW_FILE="$REPO/.omx/state/monitor/${TEAM}-ship-decision.json"
OBJECTIVE_SUMMARY_JSON='{}'
SHIP_DECISION_SUMMARY_JSON='{}'
SHIP_RECOMMENDATION_JSON='{}'
SCOPE_FACTS_JSON='{}'
OBJECTIVE_REQUIRED=false
OBJECTIVE_FINAL_READY=true
SHIP_DECISION_READY=false
FINAL_READY=false
mkdir -p "$(dirname "$REVIEW_RUN_FILE")"
load_request_routing

echo "[omx-terminal-review] team=$TEAM"
echo "[omx-terminal-review] repo=$REPO"
echo "[omx-terminal-review] range=$RANGE"
if [ -n "$HANDOFF_FILE" ]; then
  echo "[omx-terminal-review] handoff_file=$HANDOFF_FILE"
fi
if [ -n "$STATE_FILE" ]; then
  echo "[omx-terminal-review] state_file=$STATE_FILE"
fi
if [ -n "$REQUEST_CHAT_ID" ]; then
  echo "[omx-terminal-review] request_chat_id=$REQUEST_CHAT_ID topic_id=$REQUEST_TOPIC_ID"
fi
if [ -n "$VERIFY_CMD" ]; then
  echo "[omx-terminal-review] verify_cmd=$VERIFY_CMD"
fi
if [ ! -x "$OBJECTIVE_GUARD" ]; then
  echo "objective guard not executable: $OBJECTIVE_GUARD" >&2
  exit 1
fi
if [ ! -x "$SHIP_DECISION_GUARD" ]; then
  echo "ship decision guard not executable: $SHIP_DECISION_GUARD" >&2
  exit 1
fi
refresh_objective_guard
refresh_ship_decision_guard
refresh_scope_facts
recompute_final_ready
if [ "$OBJECTIVE_REQUIRED" = true ]; then
  echo "[omx-terminal-review] objective_review_file=$OBJECTIVE_REVIEW_FILE"
  echo "[omx-terminal-review] objective_summary=$OBJECTIVE_SUMMARY_JSON"
fi
echo "[omx-terminal-review] ship_decision_review_file=$SHIP_DECISION_REVIEW_FILE"
echo "[omx-terminal-review] ship_decision_summary=$SHIP_DECISION_SUMMARY_JSON"
echo "[omx-terminal-review] clean_terminal_handoff=$CLEAN_TERMINAL_HANDOFF"
echo "[omx-terminal-review] scope_facts=$SCOPE_FACTS_JSON"
if [ "$DRY_RUN" = true ]; then
  echo "[omx-terminal-review] dry-run=true no_shutdown=$NO_SHUTDOWN force_shutdown=$FORCE_SHUTDOWN report=$REPORT"
  SHIP_RECOMMENDATION_JSON="$(compute_ship_recommendations "$( [ -n "$VERIFY_CMD" ] && echo not-run || echo missing )")"
  echo "[omx-terminal-review] ship_recommendation_preview=$SHIP_RECOMMENDATION_JSON"
  send_alert "🔎 auto-review 시작: ${TEAM} — state=${TERMINAL_STATE:-unknown}" || true
  local_cleanup_only_pending="false"
  if [ "$OBJECTIVE_REQUIRED" = true ] && [ "$OBJECTIVE_FINAL_READY" != true ]; then
    local_cleanup_only_pending="$(objective_pending_only_cleanup || echo false)"
  fi
  if [ "$OBJECTIVE_REQUIRED" = true ] && [ "$OBJECTIVE_FINAL_READY" != true ] && [ "$local_cleanup_only_pending" != true ]; then
    send_alert "📋 auto-review 완료 (objective 잔여): ${TEAM}" || true
  elif [ "$SHIP_DECISION_READY" != true ]; then
    send_alert "📋 auto-review 완료 (ship decision 대기): ${TEAM}" || true
  else
    send_alert "✅ auto-review 완료: ${TEAM}" || true
  fi
  send_requester_handoff success || true
  exit 0
fi

if [ -f "$REVIEW_RUN_FILE" ] && [ -n "$HANDOFF_SENT_AT_MS" ]; then
  EXISTING_DECISION="$(python3 - "$REVIEW_RUN_FILE" "$HANDOFF_SENT_AT_MS" <<'PY'
import json
import pathlib
import sys
path = pathlib.Path(sys.argv[1])
current_handoff = int(sys.argv[2])
if not path.exists():
    print("")
    raise SystemExit(0)
try:
    payload = json.loads(path.read_text())
except Exception:
    print("")
    raise SystemExit(0)
status = payload.get("status")
handoff_sent_at_ms = payload.get("handoffSentAtMs")
if handoff_sent_at_ms == current_handoff and status in {"running", "success"}:
    print(status)
PY
)"
  if [ -n "$EXISTING_DECISION" ]; then
    echo "[omx-terminal-review] duplicate review suppressed (status=$EXISTING_DECISION handoff=$HANDOFF_SENT_AT_MS)"
    if [ "$EXISTING_DECISION" = "success" ]; then
      send_requester_handoff success || true
    fi
    exit 0
  fi
fi

if ! mkdir "$REVIEW_LOCK_DIR" 2>/dev/null; then
  echo "[omx-terminal-review] review lock exists: $REVIEW_LOCK_DIR"
  exit 0
fi
cleanup_lock() {
  rmdir "$REVIEW_LOCK_DIR" 2>/dev/null || true
}

STARTED_MS="$(epoch_ms)"
STARTED_ISO="$(iso_from_ms "$STARTED_MS")"
write_review_run_file "$REVIEW_RUN_FILE" "running" "$STARTED_MS" "$STARTED_ISO" "" "" "$TEAM" "$REPO" "$RANGE" "$VERIFY_CMD" "$HANDOFF_FILE" "$HANDOFF_SENT_AT_MS" "$TERMINAL_STATE"
merge_review_run_guard_meta

  finish_review_run() {
  local status="$1"
  local completed_ms completed_iso
  completed_ms="$(epoch_ms)"
  completed_iso="$(iso_from_ms "$completed_ms")"
  refresh_objective_guard
  refresh_ship_decision_guard
  refresh_scope_facts
  recompute_final_ready
  write_review_run_file "$REVIEW_RUN_FILE" "$status" "$STARTED_MS" "$STARTED_ISO" "$completed_ms" "$completed_iso" "$TEAM" "$REPO" "$RANGE" "$VERIFY_CMD" "$HANDOFF_FILE" "$HANDOFF_SENT_AT_MS" "$TERMINAL_STATE"
  merge_review_run_guard_meta
}

on_exit() {
  local rc=$?
  cleanup_lock
  if [ $rc -eq 0 ]; then
    finish_review_run success
    local cleanup_only_pending="false"
    if [ "$OBJECTIVE_REQUIRED" = true ] && [ "$OBJECTIVE_FINAL_READY" != true ]; then
      cleanup_only_pending="$(objective_pending_only_cleanup || echo false)"
    fi
    if [ "$OBJECTIVE_REQUIRED" = true ] && [ "$OBJECTIVE_FINAL_READY" != true ] && [ "$cleanup_only_pending" != true ]; then
      send_alert "📋 auto-review 완료 (objective 잔여): ${TEAM}" || true
    elif [ "$SHIP_DECISION_READY" != true ]; then
      send_alert "📋 auto-review 완료 (ship decision 대기): ${TEAM}" || true
    else
      send_alert "✅ auto-review 완료: ${TEAM}" || true
    fi
    send_requester_handoff success || true
  else
    finish_review_run failed
    send_alert "🔴 auto-review 실패: ${TEAM} — state=${TERMINAL_STATE:-unknown}" || true
    send_requester_handoff failed || true
  fi
  exit $rc
}
trap on_exit EXIT

send_alert "🔎 auto-review 시작: ${TEAM} — state=${TERMINAL_STATE:-unknown}" || true

if [ "$NO_SHUTDOWN" != true ]; then
  SHUTDOWN_CMD=(omx team shutdown "$TEAM")
  if [ "$FORCE_SHUTDOWN" = true ]; then
    SHUTDOWN_CMD+=(--force)
  fi
  echo "[omx-terminal-review] best-effort shutdown: ${SHUTDOWN_CMD[*]}"
  set +e
  SHUTDOWN_OUTPUT="$(cd "$REPO" && "${SHUTDOWN_CMD[@]}" 2>&1)"
  SHUTDOWN_RC=$?
  set -e
  if [ "$SHUTDOWN_RC" -eq 0 ]; then
    echo "$SHUTDOWN_OUTPUT"
  else
    echo "[omx-terminal-review] shutdown warning (rc=$SHUTDOWN_RC): $SHUTDOWN_OUTPUT"
  fi
fi

echo
echo "== omx postrun review =="
bash ${OMX_WORKSPACE_ROOT:-$HOME/.openclaw/workspace}/work/omx-postrun-review.sh "$TEAM" "$REPO" "$RANGE"

if [ -n "$VERIFY_CMD" ]; then
  echo
  echo "== verification =="
  (
    cd "$REPO"
    bash -lc "$VERIFY_CMD"
  )
else
  echo
  echo "== verification =="
  echo "- no verify command hint detected; run the repo-specific validation manually"
fi

apply_ship_recommendations "$( [ -n "$VERIFY_CMD" ] && echo passed || echo missing )"
auto_mark_review_objectives
refresh_objective_guard
refresh_ship_decision_guard
refresh_scope_facts
recompute_final_ready
if [ "$OBJECTIVE_REQUIRED" = true ]; then
  echo
  echo "== objective guard =="
  echo "$OBJECTIVE_SUMMARY_JSON"
  if [ "$OBJECTIVE_FINAL_READY" != true ]; then
    echo "- objective completeness guard is still pending"
    echo "- mark items explicitly with: bash ${OMX_WORKSPACE_ROOT:-$HOME/.openclaw/workspace}/work/omx-objective-guard.sh mark --review-file '$OBJECTIVE_REVIEW_FILE' --id <obj-id> --status done --evidence '<why>'"
  fi
fi

echo

echo "== ship decision guard =="
echo "$SHIP_DECISION_SUMMARY_JSON"
print_ship_recommendations "$SHIP_DECISION_SUMMARY_JSON"
if [ "$SHIP_DECISION_READY" != true ]; then
  echo "- commit/push decision is still pending (auto-prefill does not execute anything)"
  echo "- mark commit decision: bash ${OMX_WORKSPACE_ROOT:-$HOME/.openclaw/workspace}/work/omx-ship-decision-guard.sh mark --review-file '$SHIP_DECISION_REVIEW_FILE' --kind commit --decision <accepted|rejected> --evidence '<why>'"
  echo "- mark push decision:   bash ${OMX_WORKSPACE_ROOT:-$HOME/.openclaw/workspace}/work/omx-ship-decision-guard.sh mark --review-file '$SHIP_DECISION_REVIEW_FILE' --kind push --decision <accepted|rejected> --evidence '<why>'"
fi

echo
echo "== scope facts =="
echo "$SCOPE_FACTS_JSON"
if python3 -c 'import json,sys; print("true" if json.load(sys.stdin).get("possibleScopeDrift") else "false")' <<<"$SCOPE_FACTS_JSON" | grep -q true; then
  echo "- review shows possible scope drift: objectives read as test-only, but non-test files changed in the reviewed range"
fi

echo
echo "== next state reminder =="
if [ "$OBJECTIVE_REQUIRED" = true ] && [ "$OBJECTIVE_FINAL_READY" != true ]; then
  echo "- current state should stay completed-awaiting-review until objective guard is cleared"
elif [ "$SHIP_DECISION_READY" != true ]; then
  echo "- technical review is complete, but commit/push decision is still pending; do not treat this as ship-ready yet"
else
  echo "- If diff/test review is sufficient: move to verified"
fi
echo "- If user-facing report + docs/memory update are done: move to reported"

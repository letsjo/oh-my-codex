#!/usr/bin/env bash
# omx-pipeline-selftest.sh — quick/state self-tests for OMX pipeline hardening
#
# Usage:
#   bash work/omx-pipeline-selftest.sh quick
#   bash work/omx-pipeline-selftest.sh state
#   bash work/omx-pipeline-selftest.sh e2e-state
#   bash work/omx-pipeline-selftest.sh live --repo /path/to/repo [--objective-file /path/to/objective.md]
#   bash work/omx-pipeline-selftest.sh all
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
WORKSPACE_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
MODE="${1:-quick}"
shift || true
RETRY_STATE_PY="$WORKSPACE_DIR/work/omx-pipeline-retry-state.py"
MONITOR_STATE_PY="$WORKSPACE_DIR/work/omx-pipeline-monitor-state.py"
STATE_HELPER="$WORKSPACE_DIR/work/omx-state-update.py"
STATUS_PARSE_PY="$WORKSPACE_DIR/work/omx-status-parse.py"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

pass() {
  echo "PASS: $*"
}

py_compile_clean() {
  local tmp
  tmp="$(mktemp -d /tmp/omx-pycache.XXXXXX)"
  if PYTHONPYCACHEPREFIX="$tmp" python3 -m py_compile "$@"; then
    rm -rf "$tmp"
    return 0
  fi
  local exit_code=$?
  rm -rf "$tmp"
  return "$exit_code"
}

LIVE_REPO=""
LIVE_OBJECTIVE_FILE=""
LIVE_MONITOR_EVERY="30s"
LIVE_TIMEOUT_MINUTES="20"
LIVE_WAIT_FINAL="0"
LIVE_EXPECT=""
LIVE_FINAL_WAIT_SECONDS="600"
LIVE_WORKERS="1"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo) LIVE_REPO="$2"; shift 2 ;;
    --objective-file) LIVE_OBJECTIVE_FILE="$2"; shift 2 ;;
    --monitor-every) LIVE_MONITOR_EVERY="$2"; shift 2 ;;
    --timeout-minutes) LIVE_TIMEOUT_MINUTES="$2"; shift 2 ;;
    --workers) LIVE_WORKERS="$2"; shift 2 ;;
    --wait-final) LIVE_WAIT_FINAL="1"; shift ;;
    --expect) LIVE_EXPECT="$2"; shift 2 ;;
    --final-wait-seconds) LIVE_FINAL_WAIT_SECONDS="$2"; shift 2 ;;
    *) fail "unknown arg: $1" ;;
  esac
done

require_file() {
  local f="$1"
  [[ -f "$f" ]] || fail "missing file: $f"
}

assert_contains() {
  local file="$1" needle="$2"
  grep -Fq "$needle" "$file" || fail "expected '$needle' in $file"
}

assert_json_expr() {
  local file="$1" expr="$2" label="$3"
  python3 - "$file" "$expr" "$label" <<'PY'
import json, sys
path, expr, label = sys.argv[1:4]
with open(path) as f:
    data = json.load(f)
if not eval(expr, {}, {"data": data}):
    raise SystemExit(f"FAIL: {label} :: {expr}")
print(f"PASS: {label}")
PY
}

run_quick() {
  echo "== OMX pipeline selftest: quick =="
  local files=(
    "$WORKSPACE_DIR/work/omx-pipeline.sh"
    "$WORKSPACE_DIR/work/omx-pipeline-monitor.sh"
    "$WORKSPACE_DIR/work/omx-pipeline-review.sh"
    "$WORKSPACE_DIR/work/omx-pipeline-review-watchdog.sh"
    "$WORKSPACE_DIR/work/omx-pipeline-retry.sh"
    "$WORKSPACE_DIR/work/omx-pipeline-retry-state.py"
    "$WORKSPACE_DIR/work/omx-pipeline-monitor-state.py"
    "$WORKSPACE_DIR/work/omx-status-parse.py"
    "$WORKSPACE_DIR/work/omx-state-update.py"
    "$WORKSPACE_DIR/work/omx-team-name-recovery.sh"
    "$WORKSPACE_DIR/work/omx-launch-recovery-cleanup.sh"
  )

  for f in "${files[@]}"; do
    require_file "$f"
    if [[ "$f" == *.py ]]; then
      py_compile_clean "$f"
      pass "python syntax: $(basename "$f")"
    else
      bash -n "$f"
      pass "bash syntax: $(basename "$f")"
    fi
  done

  assert_contains "$WORKSPACE_DIR/work/omx-pipeline-retry-state.py" "retry_launching"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline-retry-state.py" "retry_launch_pending_detection"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline-retry-state.py" "launchEpochMs"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline-retry-state.py" "candidateScore"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline-retry-state.py" "failureReason"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline-retry-state.py" "retry_launch_failed"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline-retry.sh" "scan_team_candidate_from_state"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline-retry.sh" "verify_team_candidate"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline-retry.sh" "retry_team_detection_candidate_unverified"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline-retry.sh" "retry_team_detection_no_candidate"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline-retry.sh" "notify_retry_failure_once"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline-retry.sh" "notify_retry_recovered_once"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline-retry.sh" "leader_session_conflict"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline-monitor-state.py" "retry_launch_failed"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline-monitor.sh" "monitor_state_py"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline-review.sh" "phase_guard_violation"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline-review.sh" "attempt_scope_violation"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline-review.sh" "noopPassApplied"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline-review.sh" "review_progress"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline-review-watchdog.sh" "review_not_started"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline-review-watchdog.sh" "review_stuck"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline-review-watchdog.sh" "review_redispatch_budget_exhausted"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline-review-watchdog.sh" "review_stale_lock"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline-monitor.sh" "final_status"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline-monitor.sh" "aborted|reported|completed|escalated|completed-awaiting-report|escalated-awaiting-report|failed"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline-monitor.sh" "omx-status-parse.py"
  assert_contains "$WORKSPACE_DIR/work/omx-monitor-run.sh" "omx-status-parse.py"
  assert_contains "$WORKSPACE_DIR/work/omx-monitor-watchdog.sh" "omx-status-parse.py"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline-review-watchdog.sh" "omx-status-parse.py"
  assert_contains "$WORKSPACE_DIR/work/omx-status-parse.py" "leader_shell_idle"
  assert_contains "$WORKSPACE_DIR/work/omx-status-parse.py" "repeated_deferred_leader_nudge"
  assert_contains "$WORKSPACE_DIR/work/omx-status-parse.py" "worker_dead"
  assert_contains "$WORKSPACE_DIR/work/omx-status-parse.py" "not_found_ambiguous"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline.sh" "cron add verification via JSON was inconclusive"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline.sh" "Monitor cron registration could not be confirmed automatically. Check manually."
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline-report.sh" "🧾 보고 종류: \${REPORT_LABEL}"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline-report.sh" "validation-result"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline-report.sh" "docs-result"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline-report.sh" "feature-result"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline-report.sh" "운영 검증 런 결과"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline-supervisor-runner.sh" "최종 종료 메시지는 이어지는 OMX Pipeline 최종 보고"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline-report.sh" "🏁 *Pipeline 최종 종료*"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline.sh" "validation-selftest launch-profile forbids using objective file directly as launch prompt"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline.sh" "workers=1; pass --allow-validation-fanout"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline.sh" "objectiveclass:"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline.sh" "allownooppass:"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline.sh" "extract_team_name_from_launch_output"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline.sh" "Team started:"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline.sh" "leader_check:"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline.sh" "grace_retry"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline.sh" "omx-team-name-recovery.sh"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline.sh" "omx-launch-recovery-cleanup.sh"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline.sh" "attempting guarded cleanup + one relaunch"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline.sh" "autoRecoveryAttempted"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline.sh" "autoRecoveryReason"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline.sh" "recoveryHint"
  assert_contains "$WORKSPACE_DIR/work/omx-team-name-recovery.sh" "launch_output_team_started"
  assert_contains "$WORKSPACE_DIR/work/omx-team-name-recovery.sh" "source_rank"
  assert_contains "$WORKSPACE_DIR/work/omx-team-name-recovery.sh" "if not isinstance(data, dict)"
  assert_contains "$WORKSPACE_DIR/work/omx-team-name-recovery.sh" "worker-\\d+"
  assert_contains "$WORKSPACE_DIR/work/omx-team-name-recovery.sh" "passesTried"
  assert_contains "$WORKSPACE_DIR/work/omx-team-name-recovery.sh" "passSummaries"
  assert_contains "$WORKSPACE_DIR/work/omx-team-name-recovery.sh" "git_worktree"
  assert_contains "$WORKSPACE_DIR/work/omx-launch-recovery-cleanup.sh" "git worktree prune"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline.sh" "abortCleanup"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline.sh" "abort_started aborting"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline-supervisor-runner.sh" "event-once"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline-supervisor-runner.sh" "supervisor-runner.lock"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline.sh" "supervisor_decision_"
  assert_contains "$WORKSPACE_DIR/work/omx-pipeline-report.sh" "final_reported_"

  pass "quick selftest complete"
}

run_state() {
  echo "== OMX pipeline selftest: state =="
  local tmp
  tmp="$(mktemp -d /tmp/omx-pipeline-selftest.XXXXXX)"
  trap 'rm -rf "$tmp"' EXIT

  local loop_meta="$tmp/loop-meta.json"
  local send_log="$tmp/send.log"
  local shutdown_log="$tmp/shutdown.log"
  : > "$send_log"
  : > "$shutdown_log"

  cat > "$loop_meta" <<'JSON'
{
  "pipelineId": "selftest-pipeline",
  "currentAttempt": 1,
  "status": "awaiting_supervisor_review",
  "retryAlertState": {}
}
JSON

  python3 "$RETRY_STATE_PY" mark-launching --loop-meta "$loop_meta" --attempt 2

  assert_json_expr "$loop_meta" "data['status'] == 'retry_launching'" "retry start status"
  assert_json_expr "$loop_meta" "data['retryPhase'] == 'launching'" "retry start phase"
  assert_json_expr "$loop_meta" "bool(data['retryStartedAt'])" "retryStartedAt set"
  assert_json_expr "$loop_meta" "isinstance(data['retryLaunchDetection']['launchEpochMs'], int) and data['retryLaunchDetection']['launchEpochMs'] > 0" "launchEpochMs set"
  assert_json_expr "$loop_meta" "data['retryAlertState']['launchingAttempt'] == 2" "launchingAttempt set"

  python3 "$RETRY_STATE_PY" mark-launch-detecting --loop-meta "$loop_meta" >/dev/null
  assert_json_expr "$loop_meta" "data['status'] == 'retry_launch_pending_detection'" "retry pending detection status"
  assert_json_expr "$loop_meta" "data['retryPhase'] == 'detecting_team'" "retry pending detection phase"
  assert_json_expr "$loop_meta" "data['retryLaunchDetection']['status'] == 'pending_detection'" "retry detection bookkeeping status"
  python3 "$RETRY_STATE_PY" mark-launch-failed --loop-meta "$loop_meta" --reason retry_team_name_extraction_failed --phase team_detection_failed >/dev/null
  local first_send
  first_send="$(python3 "$RETRY_STATE_PY" notify-failure --loop-meta "$loop_meta" --reason retry_team_name_extraction_failed)"
  [[ "$first_send" == "SEND" ]] || fail "first failure notification should send"
  echo 'failure-send' >> "$send_log"

  local dedupe_result
  dedupe_result="$(python3 "$RETRY_STATE_PY" notify-failure --loop-meta "$loop_meta" --reason retry_team_name_extraction_failed)"
  [[ "$dedupe_result" == "SKIP" ]] || fail "retry failure dedupe did not hold"
  [[ "$(grep -c '^failure-send$' "$send_log")" == "1" ]] || fail "failure alert send count should be 1"
  pass "retry failure dedupe"
  pass "retry failure send count"

  assert_json_expr "$loop_meta" "data['status'] == 'retry_launch_failed'" "retry failure status"
  assert_json_expr "$loop_meta" "data['retryPhase'] == 'team_detection_failed'" "retry failure phase"
  assert_json_expr "$loop_meta" "data['retryLaunchDetection']['status'] == 'failed'" "retry detection failed bookkeeping"
  assert_json_expr "$loop_meta" "data['retryAlertState']['activeFailure'] is True" "activeFailure true after failure"

  local wait_result
  wait_result="$(python3 "$MONITOR_STATE_PY" decision --loop-meta "$loop_meta")"
  [[ "$wait_result" == "WAIT" ]] || fail "monitor should WAIT on retry_launch_failed"
  pass "monitor waits on retry_launch_failed"

  python3 "$RETRY_STATE_PY" mark-recovered --loop-meta "$loop_meta" --team-name selftest-team --detection-source pane_team_started >/dev/null
  local recovery_send
  recovery_send="$(python3 "$RETRY_STATE_PY" notify-recovered --loop-meta "$loop_meta")"
  [[ "$recovery_send" == "SEND" ]] || fail "recovery notification should send after prior failure"
  echo 'recovery-send' >> "$send_log"

  assert_json_expr "$loop_meta" "data['status'] == 'monitoring'" "retry recovered status"
  assert_json_expr "$loop_meta" "data['retryPhase'] == 'monitoring_recovered'" "retry recovered phase"
  assert_json_expr "$loop_meta" "data['retryLaunchDetection']['status'] == 'resolved'" "retry detection resolved bookkeeping"
  assert_json_expr "$loop_meta" "data['retryAlertState']['activeFailure'] is False" "activeFailure false after recovery"
  assert_json_expr "$loop_meta" "data['retryAlertState']['activeFailureAttempt'] is None" "activeFailureAttempt cleared after recovery"
  assert_json_expr "$loop_meta" "data['retryAlertState']['recoveredAttempt'] == 2" "recoveredAttempt set"
  assert_json_expr "$loop_meta" "bool(data['retryAlertState']['recoveredNotifiedAt'])" "recoveredNotifiedAt set"
  [[ "$(grep -c '^recovery-send$' "$send_log")" == "1" ]] || fail "recovery alert send count should be 1"
  pass "retry recovery send count"

  local duplicate_recovery
  duplicate_recovery="$(python3 "$RETRY_STATE_PY" notify-recovered --loop-meta "$loop_meta")"
  [[ "$duplicate_recovery" == "SKIP" ]] || fail "duplicate recovery notification should skip"
  pass "retry recovery dedupe"

  python3 "$MONITOR_STATE_PY" decision --loop-meta "$loop_meta" > "$tmp/monitor-decision.txt"

  [[ "$(cat "$tmp/monitor-decision.txt")" == "CONTINUE" ]] || fail "monitor decision after recovery should continue"
  pass "monitor transition decision after recovery"

  local launch_parse_json
  launch_parse_json="$(TEAM_OUTPUT_RAW=$'noise\nTeam started: change-exactly-one-sentence-in\ntmux target: abc\n' bash -c 'source "$1" >/dev/null 2>&1; extract_team_name_from_launch_output' _ "$WORKSPACE_DIR/work/omx-pipeline.sh")"
  [[ "$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("team",""))' "$launch_parse_json")" == "change-exactly-one-sentence-in" ]] || fail "launch parser should extract Team started name"
  [[ "$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("source",""))' "$launch_parse_json")" == "pane_team_started" ]] || fail "launch parser should prefer Team started source"
  pass "launch parser extracts Team started line"

  local leader_check_json
  leader_check_json="$(TEAM_OUTPUT_RAW=$'noise\nleader_check: omx team status retry-live-prompt-scratch-fill\n' bash -c 'source "$1" >/dev/null 2>&1; extract_team_name_from_launch_output' _ "$WORKSPACE_DIR/work/omx-pipeline.sh")"
  [[ "$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("team",""))' "$leader_check_json")" == "retry-live-prompt-scratch-fill" ]] || fail "launch parser should extract leader_check fallback"
  [[ "$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("source",""))' "$leader_check_json")" == "pane_leader_check" ]] || fail "launch parser should label leader_check source"
  pass "launch parser extracts leader_check fallback"

  local parser_text_json parser_raw_json
  parser_text_json="$(cat <<'EOF' | python3 "$STATUS_PARSE_PY" parse-team-status
tasks: total=6 pending=1 blocked=0 in_progress=2 completed=3 failed=0
workers: total=2 dead=0 non_reporting=0
worker-1=%1
worker-2=%2
staffing_plan: executor x2
EOF
)"
  parser_raw_json="$(printf '%s\n' '{"status":"running","phase":"team-exec","tasks":{"total":6,"pending":1,"in_progress":2,"completed":3,"failed":0},"workers":{"total":2,"dead":0,"non_reporting":0},"panes":{"worker_panes":{"worker-1":"%1","worker-2":"%2"}}}' | python3 "$STATUS_PARSE_PY" parse-team-status)"
  python3 - "$parser_text_json" "$parser_raw_json" <<'PY'
import json
import sys
left = json.loads(sys.argv[1])
right = json.loads(sys.argv[2])
fields = ["status", "total", "pending", "in_progress", "completed", "failed", "dead_workers", "non_reporting_workers", "progress_pct", "primary_reason"]
for field in fields:
    if left.get(field) != right.get(field):
        raise SystemExit(f"FAIL: shared parser drift on {field}: {left.get(field)!r} != {right.get(field)!r}")
if set(left.get("worker_pane_ids", {}).keys()) != set(right.get("worker_pane_ids", {}).keys()):
    raise SystemExit("FAIL: shared parser worker pane ids drift")
if right.get("primary_reason") is not None:
    raise SystemExit(f"FAIL: worker-only panes should not imply leader issue: {right.get('primary_reason')!r}")
if right.get("total") != 6 or right.get("progress_pct") != 50:
    raise SystemExit(f"FAIL: nested JSON task counts parsed incorrectly: total={right.get('total')!r}, progress_pct={right.get('progress_pct')!r}")
print("PASS: shared parser normalizes text/json consistently")
PY

  local recovery_tmp
  recovery_tmp="$(mktemp -d /tmp/omx-team-recovery-selftest.XXXXXX)"
  mkdir -p "$recovery_tmp/.omx/team/selftest-recovered-team/worktrees/worker-1"
  local recovery_json
  recovery_json="$(bash "$WORKSPACE_DIR/work/omx-team-name-recovery.sh" --repo "$recovery_tmp" --team-output-file /dev/null)"
  [[ "$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("ok", False))' "$recovery_json")" == "True" ]] || fail "team-name recovery helper should find candidate from .omx/team"
  [[ "$(python3 -c 'import json,sys; print((json.loads(sys.argv[1]).get("best") or {}).get("name", ""))' "$recovery_json")" == "selftest-recovered-team" ]] || fail "team-name recovery helper should return .omx/team candidate"
  pass "team-name recovery helper finds .omx/team candidate"

  mkdir -p "$recovery_tmp/.omx/state/teams"
  touch "$recovery_tmp/.omx/state/teams/stale.txt"
  bash "$WORKSPACE_DIR/work/omx-launch-recovery-cleanup.sh" --repo "$recovery_tmp" --team-name selftest-recovered-team >/dev/null
  [[ ! -d "$recovery_tmp/.omx/team/selftest-recovered-team" ]] || fail "cleanup helper should remove targeted team dir"
  [[ ! -d "$recovery_tmp/.omx/state/teams" ]] || fail "cleanup helper should remove .omx/state/teams"
  pass "launch-recovery cleanup helper removes targeted stale state"
  rm -rf "$recovery_tmp"

  python3 - "$loop_meta" <<'PY'
import json, sys
path = sys.argv[1]
with open(path) as f:
    m = json.load(f)
m['status'] = 'completed'
with open(path, 'w') as f:
    json.dump(m, f, indent=2)
PY
  [[ "$(python3 "$MONITOR_STATE_PY" decision --loop-meta "$loop_meta")" == "REMOVE" ]] || fail "monitor should REMOVE on completed"
  pass "monitor removes on completed"

  python3 - "$loop_meta" <<'PY'
import json, sys
path = sys.argv[1]
with open(path) as f:
    m = json.load(f)
m['status'] = 'reported'
m['finalStatus'] = 'completed'
with open(path, 'w') as f:
    json.dump(m, f, indent=2)
PY
  [[ "$(python3 "$MONITOR_STATE_PY" decision --loop-meta "$loop_meta")" == "REMOVE" ]] || fail "monitor should REMOVE on reported"
  pass "monitor removes on reported"

  python3 - "$loop_meta" <<'PY'
import json, sys
from datetime import datetime, timezone, timedelta
path = sys.argv[1]
with open(path) as f:
    m = json.load(f)
m['status'] = 'aborted'
m['finalStatus'] = 'aborted'
m['timeoutAt'] = (datetime.now(timezone.utc) - timedelta(minutes=5)).isoformat().replace('+00:00', 'Z')
with open(path, 'w') as f:
    json.dump(m, f, indent=2)
PY
  local aborted_before aborted_after
  aborted_before="$(python3 -c "import json;print(json.load(open('$loop_meta')).get('status',''))")"
  bash "$WORKSPACE_DIR/work/omx-pipeline-monitor.sh" --pipeline-id selftest-pipeline --repo "$tmp" >/dev/null 2>&1 || true
  aborted_after="$(python3 -c "import json;print(json.load(open('$loop_meta')).get('status',''))")"
  [[ "$aborted_before" == "aborted" && "$aborted_after" == "aborted" ]] || fail "timeout guard should not overwrite aborted status"
  pass "timeout guard preserves aborted status"

  python3 - "$loop_meta" <<'PY'
import json, sys
from datetime import datetime, timezone, timedelta
path = sys.argv[1]
with open(path) as f:
    m = json.load(f)
m['status'] = 'timeout'
m['finalStatus'] = ''
m['timeoutAt'] = (datetime.now(timezone.utc) - timedelta(minutes=5)).isoformat().replace('+00:00', 'Z')
with open(path, 'w') as f:
    json.dump(m, f, indent=2)
PY
  local timeout_before timeout_after
  timeout_before="$(python3 -c "import json;print(json.load(open('$loop_meta')).get('status',''))")"
  bash "$WORKSPACE_DIR/work/omx-pipeline-monitor.sh" --pipeline-id selftest-pipeline --repo "$tmp" >/dev/null 2>&1 || true
  timeout_after="$(python3 -c "import json;print(json.load(open('$loop_meta')).get('status',''))")"
  [[ "$timeout_before" == "timeout" && "$timeout_after" == "timeout" ]] || fail "timeout guard should preserve timeout status idempotently"
  pass "timeout guard preserves timeout status"

  python3 - "$shutdown_log" <<'PY'
import json, sys
path = sys.argv[1]
cleanup = {
    'startedAt': '2026-03-27T00:00:00Z',
    'cronCleanup': 'done',
    'teamShutdown': 'force',
    'tmuxCleanup': {'launchSessionKilled': True, 'retrySessionKilled': False},
}
with open(path, 'a') as f:
    f.write('shutdown:graceful\n')
    graceful_ok = False
    if not graceful_ok:
        f.write('shutdown:force\n')
        f.write(json.dumps(cleanup) + '\n')
PY
  grep -Fxq 'shutdown:graceful' "$shutdown_log" || fail "preflight graceful shutdown missing"
  grep -Fxq 'shutdown:force' "$shutdown_log" || fail "preflight force fallback missing"
  local graceful_line force_line
  graceful_line="$(grep -n '^shutdown:graceful$' "$shutdown_log" | cut -d: -f1)"
  force_line="$(grep -n '^shutdown:force$' "$shutdown_log" | cut -d: -f1)"
  [[ "$graceful_line" -lt "$force_line" ]] || fail "preflight shutdown order invalid"
  assert_json_expr <(tail -n 1 "$shutdown_log") "data['teamShutdown'] == 'force'" "abort cleanup team shutdown record"
  pass "preflight graceful→force order"

  local stale_epoch_loop stale_epoch_out_json
  stale_epoch_loop="$tmp/stale-epoch-loop.json"
  cat > "$stale_epoch_loop" <<'JSON'
{
  "status": "monitoring",
  "attemptEpoch": 1,
  "reviewEpoch": 2,
  "notificationState": {"events": {}}
}
JSON
  stale_epoch_out_json="$tmp/stale-epoch-out.json"
  python3 "$STATE_HELPER" merge \
    --file "$stale_epoch_loop" \
    --writer selftest \
    --reason stale_epoch_noop \
    --patch-json '{"staleWrite":"should-not-apply"}' \
    --expect-review-epoch 999 \
    --noop-on-expect-mismatch > "$stale_epoch_out_json"
  assert_json_expr "$stale_epoch_out_json" "data['changed'] is False" "stale epoch writer no-op output"
  assert_json_expr "$stale_epoch_loop" "data['reviewEpoch'] == 2 and data['status'] == 'monitoring' and 'staleWrite' not in data" "stale epoch writer leaves state untouched"

  local reported_loop reported_out_json
  reported_loop="$tmp/reported-noop-loop.json"
  cat > "$reported_loop" <<'JSON'
{
  "status": "reported",
  "finalStatus": "completed",
  "attemptEpoch": 1,
  "reviewEpoch": 1
}
JSON
  reported_out_json="$tmp/reported-noop-out.json"
  python3 "$STATE_HELPER" transition \
    --file "$reported_loop" \
    --writer pipeline-monitor \
    --reason stale_monitor_reopen \
    --to-status reviewing \
    --expect-status monitoring \
    --patch-json '{"reviewQueuedAt":"2026-03-28T00:00:00Z"}' \
    --noop-on-expect-mismatch \
    --noop-on-transition-reject > "$reported_out_json"
  assert_json_expr "$reported_out_json" "data['changed'] is False" "reported stale monitor write no-op output"
  assert_json_expr "$reported_loop" "data['status'] == 'reported' and data['finalStatus'] == 'completed'" "reported stale monitor write preserves final state"

  local aborted_runner_loop aborted_runner_out_json
  aborted_runner_loop="$tmp/aborted-runner-noop.json"
  cat > "$aborted_runner_loop" <<'JSON'
{
  "status": "aborted",
  "finalStatus": "aborted",
  "supervisorDecision": ""
}
JSON
  aborted_runner_out_json="$tmp/aborted-runner-noop-out.json"
  python3 "$STATE_HELPER" transition \
    --file "$aborted_runner_loop" \
    --writer supervisor-runner \
    --reason stale_supervisor_timeout \
    --to-status awaiting_supervisor_review_timeout \
    --expect-status awaiting_supervisor_review \
    --noop-on-expect-mismatch \
    --noop-on-transition-reject > "$aborted_runner_out_json"
  assert_json_expr "$aborted_runner_out_json" "data['changed'] is False" "aborted stale runner write no-op output"
  assert_json_expr "$aborted_runner_loop" "data['status'] == 'aborted' and data['finalStatus'] == 'aborted'" "aborted stale runner write preserves final state"

  local concurrent_events_loop
  concurrent_events_loop="$tmp/concurrent-events-loop.json"
  cat > "$concurrent_events_loop" <<'JSON'
{
  "status": "awaiting_supervisor_review",
  "notificationState": {"events": {}}
}
JSON
  python3 "$STATE_HELPER" event-once --file "$concurrent_events_loop" --writer test-a --reason concurrent_a --event-key alpha >/dev/null &
  local event_pid_a=$!
  python3 "$STATE_HELPER" event-once --file "$concurrent_events_loop" --writer test-b --reason concurrent_b --event-key beta >/dev/null &
  local event_pid_b=$!
  wait "$event_pid_a"
  wait "$event_pid_b"
  assert_json_expr "$concurrent_events_loop" "'alpha' in data['notificationState']['events'] and 'beta' in data['notificationState']['events']" "concurrent event append preserves both keys"

  local reopen_guard_loop reopen_guard_out_json
  reopen_guard_loop="$tmp/reopen-guard-loop.json"
  cat > "$reopen_guard_loop" <<'JSON'
{
  "status": "completed-awaiting-report",
  "finalStatus": "completed",
  "reviewEpoch": 3
}
JSON
  reopen_guard_out_json="$tmp/reopen-guard-out.json"
  python3 "$STATE_HELPER" transition \
    --file "$reopen_guard_loop" \
    --writer pipeline-monitor \
    --reason stale_review_reopen \
    --to-status reviewing \
    --patch-json '{"reviewQueuedAt":"2026-03-28T00:00:00Z"}' \
    --noop-on-transition-reject > "$reopen_guard_out_json"
  assert_json_expr "$reopen_guard_out_json" "data['changed'] is False" "completed-awaiting-report review reopen rejected"
  assert_json_expr "$reopen_guard_loop" "data['status'] == 'completed-awaiting-report' and data['finalStatus'] == 'completed'" "completed-awaiting-report remains closed"

  local watchdog_fakebin watchdog_cron_log
  watchdog_fakebin="$tmp/watchdog-fakebin"
  watchdog_cron_log="$tmp/watchdog-cron.log"
  mkdir -p "$watchdog_fakebin"
  : > "$watchdog_cron_log"
  cat > "$watchdog_fakebin/openclaw" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${WATCHDOG_CRON_LOG:?}"
exit 0
SH
  cat > "$watchdog_fakebin/curl" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$watchdog_fakebin/openclaw" "$watchdog_fakebin/curl"

  local watchdog_repo watchdog_pipeline_id watchdog_pipeline_dir watchdog_review_run watchdog_lock_dir current_ms log_before log_after

  # review queued but not started → one redispatch + epoch bump
  watchdog_repo="$tmp/watchdog-review-not-started"
  watchdog_pipeline_id="watchdog-review-not-started"
  watchdog_pipeline_dir="$watchdog_repo/.omx/state/pipeline/$watchdog_pipeline_id"
  watchdog_review_run="$watchdog_pipeline_dir/attempt-1/review-run.json"
  mkdir -p "$watchdog_pipeline_dir/attempt-1"
  cat > "$watchdog_pipeline_dir/config.json" <<'JSON'
{
  "alerts": "off",
  "progressTopic": "454",
  "reviewModel": "openai-codex/gpt-5.4",
  "reviewThinking": "minimal"
}
JSON
  cat > "$watchdog_pipeline_dir/loop-meta.json" <<'JSON'
{
  "pipelineId": "watchdog-review-not-started",
  "currentAttempt": 1,
  "status": "reviewing",
  "reviewEpoch": 1,
  "reviewQueuedAt": "2026-03-28T00:00:00Z",
  "reviewQueuedAtMs": 1700000000000,
  "reviewExpectedBy": "2026-03-28T00:01:00Z",
  "reviewExpectedByMs": 1700000001000,
  "reviewRedispatchCount": 0,
  "notificationState": {"events": {}}
}
JSON
  cat > "$watchdog_review_run" <<'JSON'
{
  "pipelineId": "watchdog-review-not-started",
  "attempt": 1,
  "status": "queued",
  "reviewEpoch": 1,
  "reviewQueuedAtMs": 1700000000000,
  "reviewExpectedByMs": 1700000001000,
  "heartbeatCount": 0,
  "phase": "queued",
  "step": "scheduled"
}
JSON
  : > "$watchdog_cron_log"
  PATH="$watchdog_fakebin:$PATH" WATCHDOG_CRON_LOG="$watchdog_cron_log" bash "$WORKSPACE_DIR/work/omx-pipeline-review-watchdog.sh" --pipeline-id "$watchdog_pipeline_id" --repo "$watchdog_repo" >/dev/null 2>&1 || fail "review watchdog should redispatch queued review"
  assert_json_expr "$watchdog_pipeline_dir/loop-meta.json" "data['status'] == 'reviewing' and data['reviewEpoch'] == 2 and data['reviewRedispatchCount'] == 1 and data['reviewLastRedispatchReason'] == 'review_not_started'" "review watchdog redispatches queued review once"
  assert_json_expr "$watchdog_review_run" "data['status'] == 'queued' and data['reviewEpoch'] == 2 and data['redispatchCount'] == 1" "review-run resets to queued on redispatch"
  grep -Fq "pipeline-review-${watchdog_pipeline_id}" "$watchdog_cron_log" || fail "review redispatch should schedule one-shot review"
  pass "review watchdog redispatches queued review"

  # running but stale → redispatch with review_stuck reason
  watchdog_repo="$tmp/watchdog-review-stuck"
  watchdog_pipeline_id="watchdog-review-stuck"
  watchdog_pipeline_dir="$watchdog_repo/.omx/state/pipeline/$watchdog_pipeline_id"
  watchdog_review_run="$watchdog_pipeline_dir/attempt-1/review-run.json"
  mkdir -p "$watchdog_pipeline_dir/attempt-1"
  cat > "$watchdog_pipeline_dir/config.json" <<'JSON'
{
  "alerts": "off",
  "progressTopic": "454",
  "reviewModel": "openai-codex/gpt-5.4",
  "reviewThinking": "minimal"
}
JSON
  cat > "$watchdog_pipeline_dir/loop-meta.json" <<'JSON'
{
  "pipelineId": "watchdog-review-stuck",
  "currentAttempt": 1,
  "status": "reviewing",
  "reviewEpoch": 4,
  "reviewQueuedAt": "2026-03-28T00:00:00Z",
  "reviewQueuedAtMs": 1700000000000,
  "reviewExpectedBy": "2026-03-28T00:01:00Z",
  "reviewExpectedByMs": 1700000001000,
  "reviewStartedEpoch": 4,
  "reviewStartedAtMs": 1700000002000,
  "reviewLastProgressAtMs": 1700000003000,
  "reviewRedispatchCount": 0,
  "notificationState": {"events": {}}
}
JSON
  cat > "$watchdog_review_run" <<'JSON'
{
  "pipelineId": "watchdog-review-stuck",
  "attempt": 1,
  "status": "running",
  "reviewEpoch": 4,
  "reviewStartedAtMs": 1700000002000,
  "lastProgressAtMs": 1700000003000,
  "heartbeatCount": 2,
  "phase": "step-3",
  "step": "run-tests"
}
JSON
  : > "$watchdog_cron_log"
  PATH="$watchdog_fakebin:$PATH" WATCHDOG_CRON_LOG="$watchdog_cron_log" bash "$WORKSPACE_DIR/work/omx-pipeline-review-watchdog.sh" --pipeline-id "$watchdog_pipeline_id" --repo "$watchdog_repo" >/dev/null 2>&1 || fail "review watchdog should redispatch stale running review"
  assert_json_expr "$watchdog_pipeline_dir/loop-meta.json" "data['status'] == 'reviewing' and data['reviewEpoch'] == 5 and data['reviewLastRedispatchReason'] == 'review_stuck'" "review watchdog detects running stale review"
  assert_json_expr "$watchdog_review_run" "data['status'] == 'queued' and data['reviewEpoch'] == 5 and data['failureReason'] == 'review_stuck'" "review-run resets after stuck review redispatch"
  pass "review watchdog handles running stale review"

  # healthy running review should not be mistaken as completed or redispatched
  watchdog_repo="$tmp/watchdog-review-healthy"
  watchdog_pipeline_id="watchdog-review-healthy"
  watchdog_pipeline_dir="$watchdog_repo/.omx/state/pipeline/$watchdog_pipeline_id"
  watchdog_review_run="$watchdog_pipeline_dir/attempt-1/review-run.json"
  mkdir -p "$watchdog_pipeline_dir/attempt-1"
  current_ms="$(python3 -c 'import time; print(int(time.time()*1000))')"
  cat > "$watchdog_pipeline_dir/config.json" <<'JSON'
{
  "alerts": "off",
  "progressTopic": "454",
  "reviewModel": "openai-codex/gpt-5.4",
  "reviewThinking": "minimal"
}
JSON
  cat > "$watchdog_pipeline_dir/loop-meta.json" <<JSON
{
  "pipelineId": "watchdog-review-healthy",
  "currentAttempt": 1,
  "status": "reviewing",
  "reviewEpoch": 9,
  "reviewQueuedAtMs": ${current_ms},
  "reviewExpectedByMs": $(( current_ms + 90000 )),
  "reviewStartedEpoch": 9,
  "reviewStartedAtMs": ${current_ms},
  "reviewLastProgressAtMs": ${current_ms},
  "reviewRedispatchCount": 0,
  "notificationState": {"events": {}}
}
JSON
  cat > "$watchdog_review_run" <<JSON
{
  "pipelineId": "watchdog-review-healthy",
  "attempt": 1,
  "status": "running",
  "reviewEpoch": 9,
  "reviewStartedAtMs": ${current_ms},
  "lastProgressAtMs": ${current_ms},
  "heartbeatCount": 3,
  "phase": "step-4",
  "step": "run-lint"
}
JSON
  : > "$watchdog_cron_log"
  log_before="$(wc -l < "$watchdog_cron_log")"
  PATH="$watchdog_fakebin:$PATH" WATCHDOG_CRON_LOG="$watchdog_cron_log" bash "$WORKSPACE_DIR/work/omx-pipeline-review-watchdog.sh" --pipeline-id "$watchdog_pipeline_id" --repo "$watchdog_repo" >/dev/null 2>&1 || fail "healthy review watchdog pass should succeed"
  log_after="$(wc -l < "$watchdog_cron_log")"
  [[ "$log_before" == "$log_after" ]] || fail "healthy running review should not schedule redispatch"
  assert_json_expr "$watchdog_pipeline_dir/loop-meta.json" "data['status'] == 'reviewing' and data['reviewEpoch'] == 9 and data.get('reviewLastRedispatchReason', '') in ('', None)" "healthy running review remains untouched"
  pass "review watchdog does not false-positive healthy running review"

  # stale lock recovery → remove lock + redispatch
  watchdog_repo="$tmp/watchdog-review-stale-lock"
  watchdog_pipeline_id="watchdog-review-stale-lock"
  watchdog_pipeline_dir="$watchdog_repo/.omx/state/pipeline/$watchdog_pipeline_id"
  watchdog_review_run="$watchdog_pipeline_dir/attempt-1/review-run.json"
  watchdog_lock_dir="$watchdog_pipeline_dir/attempt-1/review.lock"
  mkdir -p "$watchdog_pipeline_dir/attempt-1" "$watchdog_lock_dir"
  cat > "$watchdog_pipeline_dir/config.json" <<'JSON'
{
  "alerts": "off",
  "progressTopic": "454",
  "reviewModel": "openai-codex/gpt-5.4",
  "reviewThinking": "minimal"
}
JSON
  cat > "$watchdog_pipeline_dir/loop-meta.json" <<'JSON'
{
  "pipelineId": "watchdog-review-stale-lock",
  "currentAttempt": 1,
  "status": "reviewing",
  "reviewEpoch": 6,
  "reviewQueuedAtMs": 1700000000000,
  "reviewExpectedByMs": 1700000001000,
  "reviewRedispatchCount": 0,
  "notificationState": {"events": {}}
}
JSON
  cat > "$watchdog_lock_dir/owner.json" <<'JSON'
{
  "writer": "pipeline-review",
  "pid": 999,
  "startedAtMs": 1700000000000,
  "startedAt": "2026-03-28T00:00:00Z"
}
JSON
  : > "$watchdog_cron_log"
  PATH="$watchdog_fakebin:$PATH" WATCHDOG_CRON_LOG="$watchdog_cron_log" bash "$WORKSPACE_DIR/work/omx-pipeline-review-watchdog.sh" --pipeline-id "$watchdog_pipeline_id" --repo "$watchdog_repo" >/dev/null 2>&1 || fail "review watchdog should recover stale lock"
  [[ ! -d "$watchdog_lock_dir" ]] || fail "stale review lock should be removed before redispatch"
  assert_json_expr "$watchdog_pipeline_dir/loop-meta.json" "data['status'] == 'reviewing' and data['reviewEpoch'] == 7 and data['reviewFailureReason'] == 'review_stale_lock' and data['reviewStaleLockRecoveredAtMs'] > 0" "review watchdog records stale lock recovery"
  pass "review watchdog recovers stale lock"

  # second redispatch attempt → manual escalation instead of infinite loop
  watchdog_repo="$tmp/watchdog-review-budget"
  watchdog_pipeline_id="watchdog-review-budget"
  watchdog_pipeline_dir="$watchdog_repo/.omx/state/pipeline/$watchdog_pipeline_id"
  watchdog_review_run="$watchdog_pipeline_dir/attempt-1/review-run.json"
  mkdir -p "$watchdog_pipeline_dir/attempt-1"
  cat > "$watchdog_pipeline_dir/config.json" <<'JSON'
{
  "alerts": "off",
  "progressTopic": "454",
  "reviewModel": "openai-codex/gpt-5.4",
  "reviewThinking": "minimal"
}
JSON
  cat > "$watchdog_pipeline_dir/loop-meta.json" <<'JSON'
{
  "pipelineId": "watchdog-review-budget",
  "currentAttempt": 1,
  "status": "reviewing",
  "reviewEpoch": 11,
  "reviewQueuedAtMs": 1700000000000,
  "reviewExpectedByMs": 1700000001000,
  "reviewRedispatchCount": 1,
  "notificationState": {"events": {}}
}
JSON
  cat > "$watchdog_review_run" <<'JSON'
{
  "pipelineId": "watchdog-review-budget",
  "attempt": 1,
  "status": "queued",
  "reviewEpoch": 11,
  "reviewQueuedAtMs": 1700000000000,
  "reviewExpectedByMs": 1700000001000,
  "heartbeatCount": 0,
  "phase": "queued",
  "step": "redispatch"
}
JSON
  : > "$watchdog_cron_log"
  PATH="$watchdog_fakebin:$PATH" WATCHDOG_CRON_LOG="$watchdog_cron_log" bash "$WORKSPACE_DIR/work/omx-pipeline-review-watchdog.sh" --pipeline-id "$watchdog_pipeline_id" --repo "$watchdog_repo" >/dev/null 2>&1 || fail "review watchdog manual escalation should succeed"
  assert_json_expr "$watchdog_pipeline_dir/loop-meta.json" "data['status'] == 'blocked' and data['blockReason'] == 'review_redispatch_budget_exhausted' and data['manualReviewRequired'] is True and data['manualReviewReason'] == 'review_not_started'" "review watchdog escalates after redispatch budget exhausted"
  assert_json_expr "$watchdog_review_run" "data['status'] == 'manual-required' and data['failureReason'] == 'review_not_started'" "review-run records manual escalation state"
  pass "review watchdog stops after redispatch budget"

  local fakebin report_repo report_pipeline_id report_pipeline_dir report_output_second report_hash_first report_hash_second
  fakebin="$tmp/fakebin"
  mkdir -p "$fakebin"
  cat > "$fakebin/openclaw" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$fakebin/curl" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fakebin/openclaw" "$fakebin/curl"

  report_repo="$tmp/report-repo"
  report_pipeline_id="report-idempotency-selftest"
  report_pipeline_dir="$report_repo/.omx/state/pipeline/$report_pipeline_id"
  mkdir -p "$report_pipeline_dir/attempt-1"
  cat > "$report_pipeline_dir/config.json" <<'JSON'
{
  "alerts": "off",
  "reportTopic": "454",
  "reportTo": "alarm",
  "progressTopic": "454",
  "maxRetries": 2,
  "baseCommit": "",
  "objectiveFile": ""
}
JSON
  cat > "$report_pipeline_dir/loop-meta.json" <<JSON
{
  "pipelineId": "$report_pipeline_id",
  "currentAttempt": 1,
  "status": "completed-awaiting-report",
  "startedAt": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "supervisorDecision": "pass"
}
JSON
  PATH="$fakebin:$PATH" bash "$WORKSPACE_DIR/work/omx-pipeline-report.sh" --pipeline-id "$report_pipeline_id" --repo "$report_repo" --verdict pass >/dev/null 2>&1 || fail "first report run should succeed"
  assert_json_expr "$report_pipeline_dir/loop-meta.json" "data['status'] == 'reported' and data['finalStatus'] == 'completed'" "report first run closes pipeline"
  [[ -f "$report_pipeline_dir/final-report.json" ]] || fail "final-report.json should exist after first report run"
  report_hash_first="$(shasum "$report_pipeline_dir/final-report.json" | awk '{print $1}')"
  report_output_second="$tmp/report-second.out"
  PATH="$fakebin:$PATH" bash "$WORKSPACE_DIR/work/omx-pipeline-report.sh" --pipeline-id "$report_pipeline_id" --repo "$report_repo" --verdict pass > "$report_output_second" 2>&1 || fail "second report run should no-op successfully"
  report_hash_second="$(shasum "$report_pipeline_dir/final-report.json" | awk '{print $1}')"
  [[ "$report_hash_first" == "$report_hash_second" ]] || fail "second report run should not rewrite final-report.json"
  grep -Fq "already reported" "$report_output_second" || fail "second report run should announce duplicate skip"
  assert_json_expr "$report_pipeline_dir/loop-meta.json" "len([k for k in data['notificationState']['events'] if k.startswith('final_reported_completed_attempt_1_epoch_0')]) == 1" "report idempotency writes final_reported event once"
  pass "report second run is idempotent"

  local supervisor_repo supervisor_pipeline_id supervisor_pipeline_dir runner_pid1 runner_pid2
  supervisor_repo="$tmp/supervisor-repo"
  supervisor_pipeline_id="supervisor-duplicate-selftest"
  supervisor_pipeline_dir="$supervisor_repo/.omx/state/pipeline/$supervisor_pipeline_id"
  mkdir -p "$supervisor_pipeline_dir"
  cat > "$supervisor_pipeline_dir/config.json" <<'JSON'
{
  "progressTopic": "454",
  "supervisorMode": "manual"
}
JSON
  cat > "$supervisor_pipeline_dir/loop-meta.json" <<'JSON'
{
  "pipelineId": "supervisor-duplicate-selftest",
  "currentAttempt": 1,
  "status": "awaiting_supervisor_review",
  "supervisorEpoch": 3,
  "notificationState": {"events": {}},
  "supervisorDecisionBasis": {
    "manualReviewRequired": true
  }
}
JSON
  PATH="$fakebin:$PATH" bash "$WORKSPACE_DIR/work/omx-pipeline-supervisor-runner.sh" --pipeline-id "$supervisor_pipeline_id" --repo "$supervisor_repo" >/dev/null 2>&1 &
  runner_pid1=$!
  PATH="$fakebin:$PATH" bash "$WORKSPACE_DIR/work/omx-pipeline-supervisor-runner.sh" --pipeline-id "$supervisor_pipeline_id" --repo "$supervisor_repo" >/dev/null 2>&1 &
  runner_pid2=$!
  wait "$runner_pid1" || fail "first concurrent supervisor runner should succeed"
  wait "$runner_pid2" || fail "second concurrent supervisor runner should succeed"
  assert_json_expr "$supervisor_pipeline_dir/loop-meta.json" "bool(data.get('manualSupervisorNotifiedAt'))" "supervisor runner records manual notification"
  assert_json_expr "$supervisor_pipeline_dir/loop-meta.json" "len(data['notificationState']['events']) == 1" "supervisor runner duplicate execution does not duplicate event entries"
  assert_json_expr "$supervisor_pipeline_dir/loop-meta.json" "int(data.get('supervisorRunnerDuplicateBlocked', 0)) >= 1" "supervisor runner lock blocks concurrent duplicate"
  pass "supervisor runner concurrent execution stays serialized"

  local decision_stub_dir decision_report_stub decision_retry_stub decision_log
  decision_stub_dir="$tmp/decision-stubs"
  mkdir -p "$decision_stub_dir"
  decision_report_stub="$decision_stub_dir/report-stub.sh"
  decision_retry_stub="$decision_stub_dir/retry-stub.sh"
  cat > "$decision_report_stub" <<'SH'
#!/usr/bin/env bash
echo "report:$*" >> "${DECISION_RACE_LOG:?}"
exit 0
SH
  cat > "$decision_retry_stub" <<'SH'
#!/usr/bin/env bash
echo "retry:$*" >> "${DECISION_RACE_LOG:?}"
exit 0
SH
  chmod +x "$decision_report_stub" "$decision_retry_stub"

  run_supervisor_decision_race() {
    local decision="$1" expected_status="$2" expected_prefix="$3" pipeline_id="$4"
    local repo="$tmp/${pipeline_id}-repo"
    local pipeline_dir="$repo/.omx/state/pipeline/$pipeline_id"
    local pid_a pid_b line_count
    mkdir -p "$pipeline_dir/attempt-1"
    cat > "$pipeline_dir/config.json" <<'JSON'
{
  "alerts": "off",
  "progressTopic": "454",
  "reportTopic": "454",
  "reportTo": "alarm",
  "supervisorMode": "auto",
  "maxRetries": 2
}
JSON
    cat > "$pipeline_dir/loop-meta.json" <<'JSON'
{
  "pipelineId": "decision-race-fixture",
  "currentAttempt": 1,
  "status": "awaiting_supervisor_review",
  "supervisorEpoch": 4,
  "notificationState": {"events": {}},
  "supervisorDecisionBasis": {}
}
JSON
    cat > "$pipeline_dir/attempt-1/review-result.json" <<'JSON'
{
  "verdict": "pass",
  "score": 93,
  "testResults": {"exitCode": 0, "failed": 0, "passed": 1, "skipped": 0},
  "lintResults": {"exitCode": 0},
  "commitCount": 1,
  "diffStat": "1 file changed",
  "warnings": [],
  "objectiveCompletion": {"completionPct": 100},
  "changedFilesCount": 1,
  "qualityFlags": []
}
JSON
    cat > "$pipeline_dir/attempt-1/supervisor-handoff.json" <<JSON
{
  "recommendedAction": "${decision}"
}
JSON
    decision_log="$tmp/${pipeline_id}.log"
    : > "$decision_log"
    PATH="$fakebin:$PATH" DECISION_RACE_LOG="$decision_log" OMX_PIPELINE_REPORT_SCRIPT="$decision_report_stub" OMX_PIPELINE_RETRY_SCRIPT="$decision_retry_stub" bash "$WORKSPACE_DIR/work/omx-pipeline.sh" supervisor-review --pipeline "$pipeline_id" --repo "$repo" --decision "$decision" >/dev/null 2>&1 &
    pid_a=$!
    PATH="$fakebin:$PATH" DECISION_RACE_LOG="$decision_log" OMX_PIPELINE_REPORT_SCRIPT="$decision_report_stub" OMX_PIPELINE_RETRY_SCRIPT="$decision_retry_stub" bash "$WORKSPACE_DIR/work/omx-pipeline.sh" supervisor-review --pipeline "$pipeline_id" --repo "$repo" --decision "$decision" >/dev/null 2>&1 &
    pid_b=$!
    wait "$pid_a" || fail "supervisor decision race first process (${decision}) should succeed"
    wait "$pid_b" || fail "supervisor decision race second process (${decision}) should succeed"
    assert_json_expr "$pipeline_dir/loop-meta.json" "data['status'] == '${expected_status}' and data.get('supervisorDecision') == '${decision}'" "supervisor ${decision} race keeps single final decision"
    assert_json_expr "$pipeline_dir/loop-meta.json" "len([k for k in data['notificationState']['events'] if k.startswith('supervisor_decision_${decision}_attempt_1_epoch_4')]) == 1" "supervisor ${decision} decision event recorded once"
    line_count="$(wc -l < "$decision_log")"
    [[ "$line_count" -eq 1 ]] || fail "supervisor ${decision} side-effect script should run once (got ${line_count})"
    grep -Fq "${expected_prefix}:" "$decision_log" || fail "supervisor ${decision} should invoke ${expected_prefix} stub"
    pass "supervisor ${decision} race runs side effects once"
  }

  run_supervisor_decision_race pass completed-awaiting-report report supervisor-pass-race
  run_supervisor_decision_race retry retrying retry supervisor-retry-race
  run_supervisor_decision_race escalate escalated-awaiting-report report supervisor-escalate-race

  local report_race_fakebin report_race_repo report_race_pipeline_id report_race_pipeline_dir report_race_curl_log report_pid1 report_pid2 report_curl_count
  report_race_fakebin="$tmp/report-race-fakebin"
  report_race_repo="$tmp/report-race-repo"
  report_race_pipeline_id="report-race-selftest"
  report_race_pipeline_dir="$report_race_repo/.omx/state/pipeline/$report_race_pipeline_id"
  report_race_curl_log="$tmp/report-race-curl.log"
  mkdir -p "$report_race_fakebin" "$report_race_pipeline_dir/attempt-1"
  : > "$report_race_curl_log"
  cat > "$report_race_fakebin/openclaw" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$report_race_fakebin/curl" <<'SH'
#!/usr/bin/env bash
echo "curl:$*" >> "${REPORT_RACE_CURL_LOG:?}"
exit 0
SH
  chmod +x "$report_race_fakebin/openclaw" "$report_race_fakebin/curl"
  cat > "$report_race_pipeline_dir/config.json" <<'JSON'
{
  "alerts": "on",
  "reportTopic": "454",
  "reportTo": "alarm",
  "progressTopic": "454",
  "maxRetries": 2,
  "baseCommit": "",
  "objectiveFile": ""
}
JSON
  cat > "$report_race_pipeline_dir/loop-meta.json" <<JSON
{
  "pipelineId": "$report_race_pipeline_id",
  "currentAttempt": 1,
  "status": "completed-awaiting-report",
  "supervisorEpoch": 7,
  "startedAt": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "supervisorDecision": "pass",
  "notificationState": {"events": {}}
}
JSON
  cat > "$report_race_pipeline_dir/attempt-1/review-result.json" <<'JSON'
{
  "score": 95,
  "testResults": {"passed": 1, "failed": 0, "skipped": 0, "exitCode": 0},
  "lintResults": {"exitCode": 0},
  "commitCount": 1,
  "changedFilesCount": 1,
  "objectiveCompletion": {"completionPct": 100},
  "warnings": [],
  "qualityFlags": [],
  "diffStat": "1 file changed"
}
JSON
  PATH="$report_race_fakebin:$PATH" REPORT_RACE_CURL_LOG="$report_race_curl_log" bash "$WORKSPACE_DIR/work/omx-pipeline-report.sh" --pipeline-id "$report_race_pipeline_id" --repo "$report_race_repo" --verdict pass >/dev/null 2>&1 &
  report_pid1=$!
  PATH="$report_race_fakebin:$PATH" REPORT_RACE_CURL_LOG="$report_race_curl_log" bash "$WORKSPACE_DIR/work/omx-pipeline-report.sh" --pipeline-id "$report_race_pipeline_id" --repo "$report_race_repo" --verdict pass >/dev/null 2>&1 &
  report_pid2=$!
  wait "$report_pid1" || fail "first concurrent report should succeed"
  wait "$report_pid2" || fail "second concurrent report should succeed"
  assert_json_expr "$report_race_pipeline_dir/loop-meta.json" "data['status'] == 'reported' and data['finalStatus'] == 'completed'" "concurrent report still closes pipeline once"
  assert_json_expr "$report_race_pipeline_dir/loop-meta.json" "len([k for k in data['notificationState']['events'] if k.startswith('final_reported_completed_attempt_1_epoch_7')]) == 1" "final_reported event recorded once"
  report_curl_count="$(grep -c '^curl:' "$report_race_curl_log" || true)"
  [[ "$report_curl_count" -eq 2 ]] || fail "concurrent report should emit exactly one report + one terminal marker (got ${report_curl_count})"
  pass "final report concurrent execution is serialized"

  echo "Artifacts: $tmp"
  pass "state selftest complete"
  trap - EXIT
  rm -rf "$tmp"
}

run_e2e_state() {
  echo "== OMX pipeline selftest: e2e-state =="

  local tmp repo fakebin pipeline_id pipeline_dir base_commit loop_meta objective_file
  tmp="$(mktemp -d /tmp/omx-pipeline-e2e-selftest.XXXXXX)"
  trap 'rm -rf "$tmp"' EXIT
  repo="$tmp/repo"
  fakebin="$tmp/fakebin"
  mkdir -p "$repo" "$fakebin"

  (
    cd "$repo"
    git init -q
    cat > package.json <<'JSON'
{
  "name": "omx-pipeline-e2e-fixture",
  "version": "1.0.0",
  "scripts": {
    "test": "echo Tests: 1 passed, 0 failed, 0 skipped",
    "lint": "echo lint ok",
    "typecheck": "echo typecheck ok"
  }
}
JSON
    echo 'hello' > README.md
    git add package.json README.md
    git commit -qm 'chore: seed fixture'
  )

  base_commit="$(git -C "$repo" rev-parse HEAD)"
  echo 'extra line' >> "$repo/README.md"
  git -C "$repo" add README.md
  git -C "$repo" commit -qm 'docs: simulate completed work'

  pipeline_id="pipeline-e2e-selftest-$(date +%Y%m%d-%H%M%S)"
  pipeline_dir="$repo/.omx/state/pipeline/$pipeline_id"
  mkdir -p "$pipeline_dir/attempt-2"
  objective_file="$repo/objective.md"
  cat > "$objective_file" <<'MD'
# fixture objective

## Done When
- Pipeline reaches review/supervisor/report path without stuck state
- Final state becomes reported or completed
MD

  cat > "$pipeline_dir/config.json" <<JSON
{
  "alerts": "off",
  "progressTopic": "454",
  "reportTopic": "10",
  "reportTo": "alarm",
  "timeoutMinutes": 20,
  "reviewModel": "openai-codex/gpt-5.4",
  "reviewThinking": "minimal",
  "objectiveFile": "$objective_file",
  "objectiveClass": "validation",
  "allowNoopPass": true,
  "referenceDocs": "",
  "maxRetries": 2,
  "baseCommit": "$base_commit",
  "skipSupervisorRunner": true,
  "workers": 1,
  "workerRole": "executor",
  "monitorEvery": "30s",
  "supervisorMode": "auto",
  "prompt": "fixture prompt"
}
JSON

  loop_meta="$pipeline_dir/loop-meta.json"
  cat > "$loop_meta" <<JSON
{
  "pipelineId": "$pipeline_id",
  "currentAttempt": 2,
  "status": "retry_launch_failed",
  "currentTeam": "fixture-team",
  "startedAt": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "retryAlertState": {},
  "retryLaunchDetection": {"status":"failed"}
}
JSON

  cat > "$fakebin/openclaw" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "cron" ]]; then
  shift
  case "${1:-}" in
    add)
      echo '{"ok":true,"name":"fake-job","enabled":true,"id":"fake-id"}'
      ;;
    rm|remove|run|list)
      echo '{}'
      ;;
    *)
      echo '{}'
      ;;
  esac
  exit 0
fi
printf 'openclaw-stub %s\n' "$*" >&2
exit 0
SH

  cat > "$fakebin/curl" <<'SH'
#!/usr/bin/env bash
exit 0
SH

  cat > "$fakebin/omx" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
scenario="${OMX_STUB_SCENARIO:-completed}"
if [[ "$1 $2" == "team status" ]]; then
  case "$scenario" in
    completed)
      cat <<'EOF'
tasks: total=1 pending=0 blocked=0 in_progress=0 completed=1 failed=0
workers: total=1 dead=0 non_reporting=0
worker-1=%1
staffing_plan: executor x1
EOF
      ;;
    worker_unhealthy)
      cat <<'EOF'
tasks: total=3 pending=1 blocked=0 in_progress=1 completed=1 failed=0
workers: total=2 dead=1 non_reporting=0
worker-1=%1
worker-2=%2
staffing_plan: executor x2
EOF
      ;;
    parse_error)
      printf 'garbled status output\n'
      ;;
    *)
      echo "unsupported scenario: $scenario" >&2
      exit 1
      ;;
  esac
  exit 0
fi
if [[ "$1 $2" == "team shutdown" ]]; then
  exit 0
fi
echo "unsupported omx stub: $*" >&2
exit 1
SH
  chmod +x "$fakebin/openclaw" "$fakebin/curl" "$fakebin/omx"

  PATH="$fakebin:$PATH" python3 "$RETRY_STATE_PY" mark-recovered --loop-meta "$loop_meta" --team-name fixture-team --detection-source omx_team_dir >/dev/null
  [[ "$(PATH="$fakebin:$PATH" python3 "$MONITOR_STATE_PY" decision --loop-meta "$loop_meta")" == "CONTINUE" ]] || fail "e2e-state should continue after retry recovery"
  pass "e2e-state decision continues after retry recovery"

  PATH="$fakebin:$PATH" bash "$WORKSPACE_DIR/work/omx-pipeline-monitor.sh" --pipeline-id "$pipeline_id" --repo "$repo" >/dev/null 2>&1 || fail "e2e-state monitor phase failed"
  assert_json_expr "$loop_meta" "data['status'] == 'reviewing'" "e2e-state monitor chains to review"

  PATH="$fakebin:$PATH" bash "$WORKSPACE_DIR/work/omx-pipeline-review.sh" --pipeline-id "$pipeline_id" --repo "$repo" >/dev/null 2>&1 || fail "e2e-state review phase failed"
  assert_json_expr "$loop_meta" "data['status'] == 'awaiting_supervisor_review'" "e2e-state review reaches supervisor handoff"
  assert_json_expr "$loop_meta" "data['recommendedAction'] == 'pass'" "e2e-state review recommends pass"

  PATH="$fakebin:$PATH" bash "$WORKSPACE_DIR/work/omx-pipeline.sh" supervisor-review --pipeline "$pipeline_id" --repo "$repo" --decision auto >/dev/null 2>&1 || fail "e2e-state supervisor review failed"
  assert_json_expr "$loop_meta" "data['status'] == 'reported'" "e2e-state final status reported"
  assert_json_expr "$loop_meta" "data['finalStatus'] == 'completed'" "e2e-state finalStatus completed"
  assert_json_expr "$loop_meta" "data['supervisorDecision'] == 'pass'" "e2e-state supervisor decision pass"
  assert_json_expr "$pipeline_dir/final-report.json" "data['verdict'] == 'pass'" "e2e-state final report verdict pass"

  local unhealthy_pipeline_id unhealthy_dir unhealthy_loop_meta
  unhealthy_pipeline_id="pipeline-e2e-unhealthy-$(date +%Y%m%d-%H%M%S)"
  unhealthy_dir="$repo/.omx/state/pipeline/$unhealthy_pipeline_id"
  mkdir -p "$unhealthy_dir/attempt-1"
  cp "$pipeline_dir/config.json" "$unhealthy_dir/config.json"
  unhealthy_loop_meta="$unhealthy_dir/loop-meta.json"
  cat > "$unhealthy_loop_meta" <<JSON
{
  "pipelineId": "$unhealthy_pipeline_id",
  "currentAttempt": 1,
  "status": "monitoring",
  "currentTeam": "fixture-team",
  "startedAt": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "retryAlertState": {}
}
JSON
  OMX_STUB_SCENARIO=worker_unhealthy PATH="$fakebin:$PATH" bash "$WORKSPACE_DIR/work/omx-pipeline-monitor.sh" --pipeline-id "$unhealthy_pipeline_id" --repo "$repo" >/dev/null 2>&1 || fail "e2e-state worker_unhealthy monitor phase failed"
  assert_json_expr "$unhealthy_loop_meta" "data['status'] == 'reviewing'" "e2e-state worker unhealthy escalates to review"

  local parse_pipeline_id parse_dir parse_loop_meta
  parse_pipeline_id="pipeline-e2e-parse-$(date +%Y%m%d-%H%M%S)"
  parse_dir="$repo/.omx/state/pipeline/$parse_pipeline_id"
  mkdir -p "$parse_dir/attempt-1"
  cp "$pipeline_dir/config.json" "$parse_dir/config.json"
  parse_loop_meta="$parse_dir/loop-meta.json"
  cat > "$parse_loop_meta" <<JSON
{
  "pipelineId": "$parse_pipeline_id",
  "currentAttempt": 1,
  "status": "monitoring",
  "currentTeam": "fixture-team",
  "startedAt": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "retryAlertState": {}
}
JSON
  OMX_STUB_SCENARIO=parse_error PATH="$fakebin:$PATH" bash "$WORKSPACE_DIR/work/omx-pipeline-monitor.sh" --pipeline-id "$parse_pipeline_id" --repo "$repo" >/dev/null 2>&1 || fail "e2e-state parse_error monitor phase failed"
  assert_json_expr "$parse_loop_meta" "data['status'] == 'blocked'" "e2e-state parse error blocks monitor safely"
  assert_json_expr "$parse_loop_meta" "data['blockReason'] == 'parse_error'" "e2e-state parse error block reason"

  echo "Artifacts: $tmp"
  pass "e2e-state selftest complete"
  trap - EXIT
  rm -rf "$tmp"
}

run_live() {
  echo "== OMX pipeline selftest: live =="
  [[ -n "$LIVE_REPO" ]] || fail "--repo is required for live mode"
  [[ -d "$LIVE_REPO/.git" ]] || fail "repo must be a git repository: $LIVE_REPO"

  local objective_file="$LIVE_OBJECTIVE_FILE"
  local prompt_file=""
  if [[ -z "$objective_file" ]]; then
    objective_file="$LIVE_REPO/.omx/objectives/pipeline-selftest-live-$(date +%Y%m%d-%H%M%S).md"
    mkdir -p "$(dirname "$objective_file")"
    local live_stamp
    live_stamp="$(date +%Y%m%d-%H%M%S)"
    cat > "$objective_file" <<MD
# ${live_stamp} OMX Pipeline Selftest Live Objective

## Goal
${live_stamp}: Validate the live OMX pipeline wrapper path end-to-end with a minimal clean-pass objective.

## Task
- Inspect the repository state
- Make either a minimal docs-only or no-op-safe validation change if needed
- Run validation required by the repo objective
- Keep scope minimal and avoid unrelated edits

## Constraints
- No dependency changes
- No unrelated refactor
- Conventional commit if any change is made
- Prefer the smallest change that still exercises pipeline launch/monitor/review/report flow

## Done When
- Pipeline reaches review/supervisor/report path without stuck state
- Final state is observable via loop-meta and status output
MD
    pass "generated live objective: $objective_file"
  fi

  prompt_file="$(mktemp /tmp/omx-pipeline-live-prompt.XXXXXX.md)"
  cat > "$prompt_file" <<MD
# OMX Pipeline Live Selftest Launch Prompt

Goal:
- Exercise the live OMX pipeline path end-to-end with the smallest safe scope.

Execution rules:
- Treat this as a validation-selftest objective, not a feature implementation task.
- Prefer a noop pass if repository inspection and required validations already satisfy the objective.
- Do not create extra subtasks for optional analysis, refactor, cleanup, documentation, or broad repo inspection.
- Do not expand scope beyond the exact validations needed to justify pass/fail.
- If validation already passes with zero repository changes, report that clearly and stop.
- Aim to close the loop fast: inspect, run required validation, summarize, finish.

Hard constraints:
- No dependency changes.
- No unrelated edits.
- No extra decomposition beyond the minimum needed to finish this selftest.
MD

  local launch_output
  launch_output="$(cd "$WORKSPACE_DIR" && bash work/omx-pipeline.sh launch \
    --repo "$LIVE_REPO" \
    --objective-file "$objective_file" \
    --launch-profile validation-selftest \
    --prompt-file "$prompt_file" \
    --workers "$LIVE_WORKERS" \
    --worker-role executor \
    --max-retries 2 \
    --monitor-every "$LIVE_MONITOR_EVERY" \
    --timeout-minutes "$LIVE_TIMEOUT_MINUTES" \
    --alerts on \
    --report-topic 10 \
    --progress-topic 454 \
    --report-to alarm \
    --supervisor-mode auto 2>&1)"

  echo "$launch_output"
  local pipeline_id
  pipeline_id="$(printf '%s\n' "$launch_output" | sed -n 's/.*Pipeline ID : \(pipeline-[A-Za-z0-9-]*\).*/\1/p' | tail -1)"
  [[ -n "$pipeline_id" ]] || fail "could not parse pipeline id from launch output"
  pass "live pipeline launched: $pipeline_id"

  local loop_meta="$LIVE_REPO/.omx/state/pipeline/$pipeline_id/loop-meta.json"
  require_file "$loop_meta"

  echo "Polling live state for up to 30s..."
  local i status
  status=""
  for i in {1..6}; do
    status="$(python3 - "$loop_meta" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    print(json.load(f).get('status','unknown'))
PY
)"
    echo "  [$i/6] status=$status"
    if [[ "$status" =~ ^(monitoring|retrying|retry_launching|reviewing|awaiting_supervisor_review|completed|escalated|completed-awaiting-report|escalated-awaiting-report|reported)$ ]]; then
      break
    fi
    sleep 5
  done

  [[ -n "$status" ]] || fail "live status polling returned empty status"
  pass "live pipeline observable status: $status"

  if [[ "$LIVE_WAIT_FINAL" == "1" ]]; then
    echo "Waiting for final state up to ${LIVE_FINAL_WAIT_SECONDS}s..."
    local waited=0 final_status verdict_summary final_score
    final_status="$status"
    while (( waited < LIVE_FINAL_WAIT_SECONDS )); do
      final_status="$(python3 - "$loop_meta" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    print(json.load(f).get('status','unknown'))
PY
)"
      echo "  [t=${waited}s] final_status=$final_status"
      if [[ "$final_status" =~ ^(completed|escalated|reported|failed|timeout|aborted)$ ]]; then
        break
      fi
      sleep 10
      waited=$(( waited + 10 ))
    done

    [[ "$final_status" =~ ^(completed|escalated|reported|failed|timeout|aborted)$ ]] || fail "live pipeline did not reach final state in time"
    pass "live pipeline final state: $final_status"

    if [[ -n "$LIVE_EXPECT" ]]; then
      [[ "$final_status" == "$LIVE_EXPECT" ]] || fail "expected final state '$LIVE_EXPECT' but got '$final_status'"
      pass "live expected final state matched: $LIVE_EXPECT"
    fi

    verdict_summary="$(python3 - "$loop_meta" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    m=json.load(f)
items=[]
for vh in m.get('verdictHistory',[]):
    items.append(f"attempt {vh.get('attempt')}: {vh.get('verdict')} ({vh.get('score','?')})")
print(' | '.join(items))
PY
)"
    final_score="$(python3 - "$loop_meta" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    print(json.load(f).get('finalScore',''))
PY
)"
    [[ -n "$verdict_summary" ]] && echo "verdictHistory: $verdict_summary"
    [[ -n "$final_score" ]] && echo "finalScore: $final_score"
  fi

  echo "loop-meta: $loop_meta"
  echo "status command: bash work/omx-pipeline.sh status --pipeline $pipeline_id"
  rm -f "$prompt_file"
}

case "$MODE" in
  quick) run_quick ;;
  state) run_state ;;
  e2e-state) run_e2e_state ;;
  live) run_live ;;
  all)
    run_quick
    echo "---"
    run_state
    echo "---"
    run_e2e_state
    ;;
  *)
    echo "Usage: bash work/omx-pipeline-selftest.sh <quick|state|e2e-state|live|all> [--repo <path>] [--objective-file <path>]" >&2
    exit 1
    ;;
esac

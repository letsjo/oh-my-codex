#!/usr/bin/env bash
# omx-pipeline-report.sh — Final report after supervisor approval/escalation
# Formats and sends final report via Bot API.
# Must be called only after supervisor decision, not directly by isolated review jobs.
#
# Usage: bash work/omx-pipeline-report.sh --pipeline-id <id> --repo <path> --verdict <pass|escalate>
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
STATE_HELPER="${SCRIPT_DIR}/omx-state-update.py"
PIPELINE_ID=""
REPO=""
VERDICT=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --pipeline-id) PIPELINE_ID="$2"; shift 2;;
    --repo) REPO="$2"; shift 2;;
    --verdict) VERDICT="$2"; shift 2;;
    *) shift;;
  esac
done

if [[ -z "$PIPELINE_ID" || -z "$REPO" || -z "$VERDICT" ]]; then
  echo "❌ --pipeline-id, --repo, and --verdict required" >&2; exit 1
fi

PIPELINE_DIR="${REPO}/.omx/state/pipeline/${PIPELINE_ID}"
CONFIG="${PIPELINE_DIR}/config.json"
LOOP_META="${PIPELINE_DIR}/loop-meta.json"
REPORT_LOCK_DIR="${PIPELINE_DIR}/report.lock"

if [[ ! -f "$CONFIG" ]]; then echo "❌ Pipeline not found" >&2; exit 1; fi

# ── load config ──
ALERTS="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('alerts','on'))")"
REPORT_TOPIC="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('reportTopic','454'))")"
REPORT_TO="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('reportTo','alarm'))")"
PROGRESS_TOPIC="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('progressTopic','454'))")"
MAX_RETRIES="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('maxRetries',2))")"
BASE_COMMIT="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('baseCommit',''))")"
OBJECTIVE_FILE="$(python3 -c "import json;print(json.load(open('${CONFIG}')).get('objectiveFile',''))")"

CURRENT_ATTEMPT="$(python3 -c "import json;print(json.load(open('${LOOP_META}')).get('currentAttempt',1))")"
CURRENT_STATUS="$(python3 -c "import json;print(json.load(open('${LOOP_META}')).get('status',''))")"
CURRENT_SUPERVISOR_EPOCH="$(python3 -c "import json;print(int(json.load(open('${LOOP_META}')).get('supervisorEpoch',0) or 0))")"
ATTEMPT_DIR="${PIPELINE_DIR}/attempt-${CURRENT_ATTEMPT}"
FINAL_REPORT_FILE="${PIPELINE_DIR}/final-report.json"

if [[ "$CURRENT_STATUS" == "reported" && -f "$FINAL_REPORT_FILE" ]]; then
  echo "ℹ️ Pipeline ${PIPELINE_ID} already reported; skipping duplicate final report."
  exit 0
fi

# ── helpers ──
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

state_transition() {
  local reason="$1" to_status="$2"
  local patch_json='{}'
  if [[ $# -ge 3 ]]; then
    patch_json="$3"
  fi
  shift 3 || true
  python3 "$STATE_HELPER" transition \
    --file "$LOOP_META" \
    --writer pipeline-report \
    --reason "$reason" \
    --to-status "$to_status" \
    --status-owner pipeline-report \
    --status-reason "$reason" \
    --patch-json "$patch_json" \
    "$@"
}

state_event_once() {
  local reason="$1" event_key="$2" payload_json="${3:-{}}"
  shift 3 || true
  python3 "$STATE_HELPER" event-once \
    --file "$LOOP_META" \
    --writer pipeline-report \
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

write_report_lock_owner() {
  python3 - "$REPORT_LOCK_DIR/owner.json" <<'PY'
import json, os, socket, sys, time
from datetime import datetime, timezone
path = sys.argv[1]
now = datetime.now(timezone.utc)
payload = {
    'writer': 'pipeline-report',
    'pid': os.getpid(),
    'host': socket.gethostname(),
    'reason': 'final-report-lock',
    'startedAtMs': int(time.time() * 1000),
    'startedAt': now.isoformat().replace('+00:00', 'Z'),
}
with open(path, 'w') as f:
    json.dump(payload, f, indent=2)
PY
}

cleanup_report_lock() {
  rm -f "$REPORT_LOCK_DIR/owner.json" 2>/dev/null || true
  rmdir "$REPORT_LOCK_DIR" 2>/dev/null || true
}

if ! mkdir "$REPORT_LOCK_DIR" 2>/dev/null; then
  echo "ℹ️ Pipeline ${PIPELINE_ID} final report already in progress; skipping duplicate reporter."
  exit 0
fi
write_report_lock_owner
trap cleanup_report_lock EXIT

CURRENT_STATUS="$(python3 -c "import json;print(json.load(open('${LOOP_META}')).get('status',''))")"
if [[ "$CURRENT_STATUS" == "reported" && -f "$FINAL_REPORT_FILE" ]]; then
  echo "ℹ️ Pipeline ${PIPELINE_ID} already reported after lock acquisition; skipping duplicate final report."
  exit 0
fi
if [[ ! "$CURRENT_STATUS" =~ ^(completed-awaiting-report|escalated-awaiting-report)$ ]]; then
  echo "ℹ️ Pipeline ${PIPELINE_ID} not reportable anymore (status=${CURRENT_STATUS}); skipping stale report actor."
  exit 0
fi

# ── collect summary data ──
REVIEW_JSON="${ATTEMPT_DIR}/review-result.json"
SCORE=0
TEST_PASSED=0
TEST_FAILED=0
TEST_SKIPPED=0
TEST_EXIT=0
LINT_EXIT=0
COMMIT_COUNT=0
DIFF_STAT=""
FAIL_REASONS=""
QUALITY_FLAGS="없음"
WARNINGS_TEXT="없음"
WARNINGS_COUNT=0
OBJECTIVE_PCT=100
OBJECTIVE_MISSING_COUNT=0
CHANGED_FILES_COUNT=0
PHASE_GUARD_SUMMARY="없음"
REPORT_KIND="feature-result"
REPORT_LABEL="실제 구현/기능 결과"
RUN_INTERPRETATION="기능/구현 결과 중심"
RUN_NOTE_EXTRA=""
EXECUTION_SUMMARY="피피가 supervisor-approved pipeline/report 경로를 실행했습니다."
VERIFICATION_SUMMARY="자동 review 결과 없음"
JUDGMENT_SUMMARY="최종 판정 데이터 없음"

if [[ -f "$REVIEW_JSON" ]]; then
  SCORE="$(python3 -c "import json;print(json.load(open('${REVIEW_JSON}')).get('score',0))")"
  TEST_PASSED="$(python3 -c "import json;print(json.load(open('${REVIEW_JSON}')).get('testResults',{}).get('passed',0))")"
  TEST_FAILED="$(python3 -c "import json;print(json.load(open('${REVIEW_JSON}')).get('testResults',{}).get('failed',0))")"
  TEST_SKIPPED="$(python3 -c "import json;print(json.load(open('${REVIEW_JSON}')).get('testResults',{}).get('skipped',0))")"
  TEST_EXIT="$(python3 -c "import json;print(json.load(open('${REVIEW_JSON}')).get('testResults',{}).get('exitCode',0))")"
  LINT_EXIT="$(python3 -c "import json;print(json.load(open('${REVIEW_JSON}')).get('lintResults',{}).get('exitCode',0))")"
  COMMIT_COUNT="$(python3 -c "import json;print(json.load(open('${REVIEW_JSON}')).get('commitCount',0))")"
  DIFF_STAT="$(python3 -c "import json;print(json.load(open('${REVIEW_JSON}')).get('diffStat',''))")"
  FAIL_REASONS="$(python3 -c "import json;print('\n'.join(json.load(open('${REVIEW_JSON}')).get('failReasons',[])))")"
  QUALITY_FLAGS="$(python3 -c "import json;flags=json.load(open('${REVIEW_JSON}')).get('qualityFlags',[]); print(', '.join(flags) if flags else '없음')")"
  WARNINGS_TEXT="$(python3 -c "import json;warnings=json.load(open('${REVIEW_JSON}')).get('warnings',[]); print('\n'.join(warnings[:5]) if warnings else '없음')")"
  WARNINGS_COUNT="$(python3 -c "import json;print(len(json.load(open('${REVIEW_JSON}')).get('warnings',[])))")"
  OBJECTIVE_PCT="$(python3 -c "import json;print(json.load(open('${REVIEW_JSON}')).get('objectiveCompletion',{}).get('completionPct',100))")"
  OBJECTIVE_MISSING_COUNT="$(python3 -c "import json;print(len(json.load(open('${REVIEW_JSON}')).get('objectiveCompletion',{}).get('missing',[])))")"
  CHANGED_FILES_COUNT="$(python3 -c "import json;print(json.load(open('${REVIEW_JSON}')).get('changedFilesCount',0))")"
  PHASE_GUARD_SUMMARY="$(python3 -c "import json;pg=json.load(open('${REVIEW_JSON}')).get('phaseGuard',{}); viol=pg.get('violations',[]); print(f\"attempt {pg.get('attempt','?')} / violations {len(viol)}\") if pg else print('없음')")"
  REPORT_KIND="$(python3 -c "import json; r=json.load(open('${REVIEW_JSON}')); changed=r.get('changedFiles',[]); objective_class=r.get('objectiveClass','implementation'); docs_only=bool(changed) and all(f.endswith(('.md','.txt','.rst')) or '/docs/' in f or f.startswith('docs/') for f in changed); validation=objective_class in {'validation-selftest','noop-safe'}; print('docs-result' if docs_only else ('validation-result' if validation else 'feature-result'))")"
  REPORT_LABEL="$(python3 -c "mapping={'feature-result':'실제 구현/기능 결과','validation-result':'운영 검증 런 결과','docs-result':'문서/운영 정리 결과'}; print(mapping.get('${REPORT_KIND}','실제 구현/기능 결과'))")"
  RUN_INTERPRETATION="$(python3 -c "mapping={'feature-result':'기능/구현 결과 중심','validation-result':'운영 경로/메커니즘 검증 중심','docs-result':'문서/운영 정리 중심'}; print(mapping.get('${REPORT_KIND}','기능/구현 결과 중심'))")"
  RUN_NOTE_EXTRA="$(python3 -c "notes={'feature-result':'','validation-result':'- 실제 기능 출시/실서비스 완료 보고와 동일한 의미로 읽으면 안 됩니다.','docs-result':'- 이 결과는 제품 기능 변경 완료 보고라기보다 문서/운영 정리 결과입니다.'}; print(notes.get('${REPORT_KIND}',''))")"
  EXECUTION_SUMMARY="피피가 supervisor-approved pipeline/report 경로를 실행했습니다. worker/review가 만든 결과를 회수해 최종 보고한 것입니다."
  VERIFICATION_SUMMARY="자동 review에서 테스트 ${TEST_PASSED} passed / ${TEST_FAILED} failed / ${TEST_SKIPPED} skipped, test exit ${TEST_EXIT}, lint/typecheck exit ${LINT_EXIT}를 확인했습니다."
  JUDGMENT_SUMMARY="피피가 review artifact와 verdict history를 확인하고 ${VERDICT}로 최종 판정했습니다."
fi

# elapsed time
STARTED_AT="$(python3 -c "import json;print(json.load(open('${LOOP_META}')).get('startedAt',''))")"
ELAPSED=""
if [[ -n "$STARTED_AT" ]]; then
  ELAPSED="$(python3 -c "
from datetime import datetime,timezone
start=datetime.fromisoformat('${STARTED_AT}'.replace('Z','+00:00'))
now=datetime.now(timezone.utc)
mins=int((now-start).total_seconds()//60)
print(f'{mins}분')
" 2>/dev/null || echo "?")"
fi

# verdict history summary
VERDICT_HISTORY="$(python3 -c "
import json
m=json.load(open('${LOOP_META}'))
vh=m.get('verdictHistory',[])
parts=[]
for v in vh:
  emoji='✅' if v.get('verdict')=='pass' else '❌'
  parts.append(f\"{emoji} attempt {v.get('attempt')}: {v.get('verdict')} ({v.get('score',0)}점)\")
print('\n'.join(parts) if parts else '(no history)')
" 2>/dev/null || echo "(no history)")"

# ── build report ──
if [[ "$VERDICT" == "pass" ]]; then
  REPORT="✅ *OMX Pipeline 최종 보고*
━━━━━━━━━━━━━━━━━━━━━━

📋 Pipeline: \`${PIPELINE_ID}\`
🧾 보고 종류: ${REPORT_LABEL}
⏱ 소요: ${ELAPSED}
🔢 시도: ${CURRENT_ATTEMPT}회

👤 *실행*
${EXECUTION_SUMMARY}

🧪 *검증*
${VERIFICATION_SUMMARY}
- 커밋: ${COMMIT_COUNT}개
- 변경 파일 수: ${CHANGED_FILES_COUNT}개
- 변경 요약: ${DIFF_STAT}
- quality flags: ${QUALITY_FLAGS}
- warnings: ${WARNINGS_COUNT}건
- phase guard: ${PHASE_GUARD_SUMMARY}
- objective completion: ${OBJECTIVE_PCT}% (${OBJECTIVE_MISSING_COUNT}개 미체크)

🧭 *판정*
${JUDGMENT_SUMMARY}
- 리뷰 점수: ${SCORE}/100
- 현재 상태: reported

📝 *해석*
- 이 결과는 **${RUN_INTERPRETATION}** 으로 읽는 게 맞습니다.
${RUN_NOTE_EXTRA}
- 'tests passed'는 자동 review 결과이지, 피피가 수동으로 테스트를 하나씩 실행했다는 뜻은 아닙니다.

📜 *시도 이력*
${VERDICT_HISTORY}

상태: 🟢 reported"

elif [[ "$VERDICT" == "escalate" ]]; then
  ESCALATE_REASON="$(python3 -c "import json;print(json.load(open('${LOOP_META}')).get('escalateReason','unknown'))")"

  REPORT="⚠️ *OMX Pipeline 에스컬레이션*
━━━━━━━━━━━━━━━━━━━━━━

📋 Pipeline: \`${PIPELINE_ID}\`
⏱ 소요: ${ELAPSED}
🔢 시도: ${CURRENT_ATTEMPT}/${MAX_RETRIES}회

👤 *실행*
${EXECUTION_SUMMARY}

🧪 *검증*
${VERIFICATION_SUMMARY}
- quality flags: ${QUALITY_FLAGS}
- warnings: ${WARNINGS_COUNT}건
- objective completion: ${OBJECTIVE_PCT}% (${OBJECTIVE_MISSING_COUNT}개 미체크)

🚨 *에스컬레이션 사유*
$([ "$ESCALATE_REASON" == "same_failure_repeat" ] && echo "동일 실패 2회 반복" || echo "최대 재시도 횟수 도달 또는 자동 판정 보류")

❌ *마지막 실패 원인*
${FAIL_REASONS}

🧭 *판정*
- 현재 상태: escalated
- 리뷰 점수: ${SCORE}/100
- phase guard: ${PHASE_GUARD_SUMMARY}

📝 *해석*
- 자동 검증 결과와 supervisor 정책만으로는 final close가 불충분해서 사람 판단이 필요합니다.
- 이 메시지는 실패 보고이자 handoff이며, 최종 완료 보고가 아닙니다.

📜 *시도 이력*
${VERDICT_HISTORY}

상태: 🟡 주인님 판단 필요
Pipeline dir: \`${PIPELINE_DIR}\`"
fi

# ── send report ──
echo "$REPORT"

if [[ "$ALERTS" == "on" || "$VERDICT" == "escalate" ]]; then
  # always send escalations regardless of alerts setting
  bot_send "$REPORT_TOPIC" "$REPORT"
fi

if [[ "$ALERTS" == "on" ]]; then
  TERMINAL_STATUS="completed"
  [[ "$VERDICT" == "pass" ]] || TERMINAL_STATUS="escalated"
  TERMINAL_MARKER="🏁 *Pipeline 최종 종료*\nPipeline: \`${PIPELINE_ID}\`\n최종 상태: ${TERMINAL_STATUS}\n\n이 메시지가 마지막 종료 알림입니다. 자세한 내용은 최종 보고 메시지를 확인하세요."
  bot_send "$PROGRESS_TOPIC" "$TERMINAL_MARKER"
fi

# ── save final report ──
cat > "$FINAL_REPORT_FILE" << RPTEOF
{
  "pipelineId": "${PIPELINE_ID}",
  "verdict": "${VERDICT}",
  "score": ${SCORE},
  "attempts": ${CURRENT_ATTEMPT},
  "elapsed": "${ELAPSED}",
  "testsPassed": ${TEST_PASSED},
  "testsFailed": ${TEST_FAILED},
  "testsSkipped": ${TEST_SKIPPED},
  "testExit": ${TEST_EXIT},
  "lintExit": ${LINT_EXIT},
  "commitCount": ${COMMIT_COUNT},
  "changedFilesCount": ${CHANGED_FILES_COUNT},
  "objectiveCompletionPct": ${OBJECTIVE_PCT},
  "warningsCount": ${WARNINGS_COUNT},
  "qualityFlags": $(python3 -c "import json;print(json.dumps('${QUALITY_FLAGS}'.split(', ') if '${QUALITY_FLAGS}' != '없음' else []))"),
  "reportKind": $(python3 -c "import json;print(json.dumps('${REPORT_KIND}'))"),
  "reportLabel": $(python3 -c "import json;print(json.dumps('${REPORT_LABEL}'))"),
  "interpretation": $(python3 -c "import json;print(json.dumps('${RUN_INTERPRETATION}'))"),
  "reportedAt": "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}
RPTEOF

# ── update final state ──
FINAL_STATUS_VALUE="completed"
[[ "$VERDICT" == "pass" ]] || FINAL_STATUS_VALUE="escalated"
REPORT_PATCH_JSON="$(FINAL_STATUS_VALUE="$FINAL_STATUS_VALUE" REPORTED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)" CURRENT_SUPERVISOR_EPOCH="$CURRENT_SUPERVISOR_EPOCH" python3 - <<'PY'
import json, os
patch = {
    'finalStatus': os.environ['FINAL_STATUS_VALUE'],
    'reportedAt': os.environ['REPORTED_AT'],
    'reportDecisionEpoch': int(os.environ['CURRENT_SUPERVISOR_EPOCH']),
}
print(json.dumps(patch, ensure_ascii=False))
PY
)"
TRANSITION_RESULT="$(state_transition "final_report_sent" reported "$REPORT_PATCH_JSON" \
  --expect-status 'completed-awaiting-report,escalated-awaiting-report' \
  --expect-supervisor-epoch "$CURRENT_SUPERVISOR_EPOCH" \
  --noop-on-expect-mismatch \
  --noop-on-transition-reject)"
if [[ "$(state_result_changed "$TRANSITION_RESULT")" == "true" ]]; then
  REPORT_EVENT_PATCH_JSON="$(CURRENT_ATTEMPT="$CURRENT_ATTEMPT" CURRENT_SUPERVISOR_EPOCH="$CURRENT_SUPERVISOR_EPOCH" VERDICT_VALUE="$VERDICT" REPORTED_AT_VALUE="$(date -u +%Y-%m-%dT%H:%M:%SZ)" FINAL_STATUS_VALUE="$FINAL_STATUS_VALUE" python3 - <<'PY'
import json, os
key = f"final_reported_{os.environ['FINAL_STATUS_VALUE']}_attempt_{os.environ['CURRENT_ATTEMPT']}_epoch_{os.environ['CURRENT_SUPERVISOR_EPOCH']}"
payload = {
    'notificationState': {
        'events': {
            key: {
                'notifiedAt': os.environ['REPORTED_AT_VALUE'],
                'attempt': int(os.environ['CURRENT_ATTEMPT']),
                'supervisorEpoch': int(os.environ['CURRENT_SUPERVISOR_EPOCH']),
                'verdict': os.environ['VERDICT_VALUE'],
                'reportedAt': os.environ['REPORTED_AT_VALUE'],
            }
        }
    }
}
print(json.dumps(payload, ensure_ascii=False))
PY
)"
  python3 "$STATE_HELPER" merge \
    --file "$LOOP_META" \
    --writer pipeline-report \
    --reason final_report_recorded \
    --patch-json "$REPORT_EVENT_PATCH_JSON" \
    --expect-status reported \
    --expect-supervisor-epoch "$CURRENT_SUPERVISOR_EPOCH" \
    --noop-on-expect-mismatch >/dev/null 2>&1 || true
else
  echo "ℹ️ Final report state transition became stale/no-op for ${PIPELINE_ID}."
fi

# ── cleanup all crons ──
openclaw cron rm "pipeline-monitor-${PIPELINE_ID}" 2>/dev/null || true
openclaw cron rm "pipeline-review-${PIPELINE_ID}" 2>/dev/null || true
openclaw cron rm "pipeline-review-watchdog-${PIPELINE_ID}" 2>/dev/null || true
openclaw cron rm "pipeline-supervisor-ping-${PIPELINE_ID}" 2>/dev/null || true
openclaw cron rm "pipeline-supervisor-runner-${PIPELINE_ID}" 2>/dev/null || true

echo ""
echo "📬 Report sent to topic ${REPORT_TOPIC} (${REPORT_TO})"
echo "🧹 Crons cleaned up"
echo "✅ Pipeline ${VERDICT}"

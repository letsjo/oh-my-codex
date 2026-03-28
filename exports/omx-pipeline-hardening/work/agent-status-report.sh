#!/bin/bash
set -euo pipefail

STATE=""
MODE="generic"
HEADLINE=""
DETAILS=""
NEXT_STEP=""
VERIFICATION=""
RISK=""

usage() {
  cat <<'EOF'
usage: agent-status-report.sh --state <started|progressing|blocked|failed|completed-awaiting-review|verified|reported> [options]

options:
  --mode <generic|omx|acp>
  --headline <text>
  --details <text>
  --next <text>
  --verification <text>
  --risk <text>

examples:
  bash work/agent-status-report.sh \
    --mode omx \
    --state completed-awaiting-review \
    --headline "OMX team phase complete 감지" \
    --details "pending 0 / in_progress 0 / completed 3" \
    --next "diff/test/result 검수 후 최종 보고"

  bash work/agent-status-report.sh \
    --state reported \
    --headline "dashboard-v2 최적화 1차 반영 완료" \
    --verification "py_compile 통과 + 핵심 12페이지 HTTP 200 확인" \
    --risk "낮음"
EOF
}

append_sentence() {
  local text="${1:-}"
  if [ -z "$text" ]; then
    return
  fi
  if [ -n "$OUTPUT" ]; then
    OUTPUT+=" "
  fi
  OUTPUT+="$text"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --state)
      STATE="${2:-}"
      shift 2
      ;;
    --mode)
      MODE="${2:-}"
      shift 2
      ;;
    --headline)
      HEADLINE="${2:-}"
      shift 2
      ;;
    --details)
      DETAILS="${2:-}"
      shift 2
      ;;
    --next)
      NEXT_STEP="${2:-}"
      shift 2
      ;;
    --verification)
      VERIFICATION="${2:-}"
      shift 2
      ;;
    --risk)
      RISK="${2:-}"
      shift 2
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

if [ -z "$STATE" ]; then
  echo "--state is required" >&2
  usage >&2
  exit 1
fi

case "$MODE" in
  generic|omx|acp) ;;
  *)
    echo "unsupported --mode: $MODE" >&2
    exit 1
    ;;
esac

case "$STATE" in
  started|progressing|blocked|failed|completed-awaiting-review|verified|reported) ;;
  *)
    echo "unsupported --state: $STATE" >&2
    exit 1
    ;;
esac

if [ "$STATE" = "reported" ] && [ -z "$VERIFICATION" ]; then
  echo "reported state requires --verification so final-complete wording cannot be emitted without evidence" >&2
  exit 1
fi

OUTPUT=""

case "$STATE" in
  started)
    append_sentence "작업 시작됐어요."
    ;;
  progressing)
    append_sentence "진행 중입니다."
    ;;
  blocked)
    append_sentence "지금은 막힌 상태입니다."
    ;;
  failed)
    append_sentence "실패 상태로 판단됩니다."
    ;;
  completed-awaiting-review)
    if [ "$MODE" = "omx" ]; then
      append_sentence "OMX 실행은 끝난 것으로 보이지만 아직 최종 완료는 아닙니다."
      append_sentence "지금 상태는 completed-awaiting-review 입니다."
    else
      append_sentence "작업 실행은 끝났고 지금 결과 검수 중입니다."
      append_sentence "지금 상태는 completed-awaiting-review 입니다."
    fi
    ;;
  verified)
    append_sentence "핵심 변경은 반영됐고 검증까지 확인된 상태입니다."
    append_sentence "지금 상태는 verified 입니다."
    ;;
  reported)
    append_sentence "최종 보고 가능한 상태입니다."
    append_sentence "지금 상태는 reported 입니다."
    ;;
esac

if [ -n "$HEADLINE" ]; then
  append_sentence "$HEADLINE."
fi

if [ -n "$DETAILS" ]; then
  append_sentence "$DETAILS."
fi

if [ -n "$VERIFICATION" ]; then
  append_sentence "검증: $VERIFICATION."
fi

if [ -n "$RISK" ]; then
  append_sentence "남은 리스크: $RISK."
fi

if [ -n "$NEXT_STEP" ]; then
  append_sentence "다음: $NEXT_STEP."
fi

printf '%s\n' "$OUTPUT"

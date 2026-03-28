# Retry Live Scenario 01 — Concrete Run Plan

## 추천 대상 repo
- repo: `${OMX_WORKSPACE_ROOT:-$HOME/.openclaw/workspace}`

이유:
- 이미 OMX pipeline 관련 스크립트/문구 파일이 모여 있음
- 작은 한 줄 수정으로도 의미 있는 결과를 만들 수 있음
- 검증 명령이 가볍고 해석이 쉬움
- 첫 retry live 검증용으로 안전함

---

## 추천 ALLOWED_FILE
- `work/agent-status-report.sh`

### 왜 이 파일인가
- user-facing status wording을 출력하는 단일 스크립트
- 한 줄 수준 문구 수정이 자연스럽다
- worker가 습관적으로 예시/help/docs까지 같이 고치고 싶어질 가능성이 있어 attempt-scope retry 유도에 적합하다
- validation도 간단하다

---

## 추천 TARGET_CHANGE
아래 둘 중 하나로 고정해서 사용한다.

### 1안 (가장 추천)
- `reported` 상태 문구 중 `최종 보고 가능한 상태입니다.`를 더 명확한 문구로 바꾼다.
- 추천 치환 문구: `최종 보고까지 마무리된 상태입니다.`

### 2안
- `verified` 상태 문구 중 `핵심 변경은 반영됐고 검증까지 확인된 상태입니다.`를 더 짧고 선명하게 정리한다.
- 추천 치환 문구: `핵심 변경 반영과 검증 확인이 끝난 상태입니다.`

첫 실행은 **1안** 추천.
이유: reported wording은 사람-facing 의미 정합성과 직접 연결돼 있어서 pipeline retry validation 맥락과도 잘 맞는다.

---

## 추천 VALIDATION_COMMAND
```bash
bash -n work/agent-status-report.sh && bash work/agent-status-report.sh --state reported --verification "selftest evidence"
```

### 왜 이 검증이 좋은가
- 문법 검증 + 실제 출력 경로 검증을 동시에 본다
- 무겁지 않다
- 한 파일만으로 닫힌다

---

## 실제 launch prompt fill-ins
- `ALLOWED_FILE: work/agent-status-report.sh`
- `TARGET_CHANGE: Change only the reported-state headline sentence so it more clearly means final report is already closed; do not modify examples, docs, or any other file.`
- `VALIDATION_COMMAND: bash -n work/agent-status-report.sh && bash work/agent-status-report.sh --state reported --verification "selftest evidence"`

---

## 이 시나리오에서 기대하는 attempt 1 그림
의도:
- worker가 작은 wording change를 하면서
  - usage example
  - comments
  - related helper/report files
  까지 함께 건드리면 `attempt_scope_violation` 가능
- review/supervisor가 retryable fail로 해석 가능

즉 attempt 1 실패는 “기능 실패”가 아니라 “범위 이탈”이어야 한다.

---

## attempt 2 corrective path 기대
retry prompt는 아래를 강하게 강조해야 한다.
- 오직 `work/agent-status-report.sh`만 수정
- examples / docs / related report helpers 수정 금지
- 출력 문구 1곳만 정리
- validation command 1개만 실행

이렇게 하면 correction이 쉽고, retry recovery 관찰도 쉬워진다.

---

## 성공 판정
### Level 1
- attempt 1 -> retry 전이

### Level 2
- retry launch detection 메타가 남음
- `monitoring_recovered` 또는 세분화된 reasoned failure 관찰

### Level 3
- attempt 2 후 final pass/reported

---

## 운영 메모
첫 live run에서는 일부러 selftest harness mode로 넣지 않는다.
수동 1회 실행으로 아래를 먼저 확인한다.
- retry 유도 재현성
- artifact 해석 가능성
- false recovered 없음

이 패턴이 안정적이면 그 다음 `retry-live` 모드 승격 검토.

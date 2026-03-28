# OMX Packet Hardening Roadmap (2026-03-28)

## 목적
2026-03-28에 관찰된 OMX team/pipeline coordination failure를 바탕으로, 운영 하드닝을 **Packet 단위**로 분해해 안전하게 진행할 수 있도록 설계 기준과 우선순위를 고정한다.

이 문서는 즉시 실행용이다. 아이디어 메모가 아니라:
- 왜 이 순서가 맞는지
- 각 Packet이 무엇을 막는지
- 어디를 바꿔야 하는지
- 무엇을 통과해야 다음 Packet으로 넘어가는지
를 명확히 남긴다.

---

## 배경: 지금 실제로 드러난 문제
관찰된 핵심 실패 패턴은 다음과 같다.

1. worker는 일부 작업을 끝냈다.
2. leader가 후속 dispatch / lifecycle close를 닫지 못했다.
3. monitor / timeout / pipeline 상위 계층이 이 상태를 충분히 정확히 구분하지 못했다.
4. 결과적으로 **남은 일이 있는데 timeout/blocked/중간 종료처럼 보이는 상태**가 발생했다.

이 문제는 단일 버그가 아니라 아래 3축의 결합 문제다.

### 축 1 — liveness 증명 부족
- `running` 같은 상태 문자열이 실제로 살아있음을 충분히 증명하지 못한다.
- queued / started / healthy / stuck이 섞여 있다.

### 축 2 — 상태 파일 discipline 부족
- 여러 스크립트가 각자 JSON을 read-modify-write 하며 race 가능성이 있다.
- stale actor가 뒤늦게 와서 현재 상태를 덮어쓸 수 있다.

### 축 3 — phase 간 경계가 약함
- worker done ≠ team done ≠ review done ≠ supervisor done ≠ reported
- 완료의 정의가 층마다 다르지만 guard는 충분히 강하지 않다.

---

## 왜 Packet A부터 해야 하는가
이번 하드닝의 핵심 판단:

> 제일 먼저 막아야 할 것은 leader stall 그 자체보다도,
> **맞는 판정이 나와도 stale writer / race / 역행 전이로 다시 무너지는 구조**다.

즉 순서는 반드시 아래여야 한다.

1. **Packet A — State Discipline**
2. **Packet B — Review Liveness**
3. **Packet C — Supervisor Serialization + Event Discipline**
4. **Packet D — Parser / Reason-Code Unification**
5. **Packet E — Live proving / chaos validation**

---

## 전역 invariant
모든 Packet은 아래 invariant를 지켜야 한다.

### I1. stale actor는 현재 상태를 바꾸면 안 된다
- 오래된 cron run
- 오래된 handoff
- 오래된 watchdog run
- 이전 attempt의 review/supervisor runner

모두 현재 epoch가 아니면 **no-op**여야 한다.

### I2. 상태 역행 금지
예:
- `reported` → `reviewing` 금지
- `completed-awaiting-report` → `reviewing` 금지
- `aborted` → `monitoring` 금지
- `timeout` → `reviewing` 금지

### I3. queued / started / running / completed를 분리한다
- dispatch 됨
- 실제 시작됨
- heartbeat 있음
- 정상 완료됨
을 같은 상태로 취급하면 안 된다.

### I4. event dedupe는 append-only atomic이어야 한다
동시 writer가 있어도 `notificationState.events[...]`가 유실/중복되지 않아야 한다.

### I5. final done/report는 evidence quorum이 있어야 한다
아래 중 하나라도 false면 final/report 금지:
- pending=0
- in_progress=0
- review success
- objectiveFinalReady=true
- shipDecisionReady=true
- manual escalation reason 없음
- stale lease 없음

---

# Packet 개요

## Packet A — State Discipline Hardening
### 목적
상태 오염 방지. race / stale actor / 역행 전이를 차단한다.

### 해결할 문제
- JSON 상태 파일 race
- stale actor overwrite
- event dedupe 유실
- final-adjacent 상태 재오픈

### 핵심 수단
- 공통 state update helper
- epoch guard
- monotonic transition guard
- writer provenance

### Done when
- stale writer no-op
- 상태 역행 불가
- 핵심 state write가 helper 경유
- selftest 통과

---

## Packet B — Review Liveness Hardening
### 목적
review가 실제로 시작/진행/정지했는지 구분하고 stuck을 복구한다.

### 해결할 문제
- review queued but not started
- review running but actually stuck
- stale review lock
- premature watchdog exit

### 핵심 수단
- review lease
- queued vs started 분리
- stale lock scavenger
- redispatch budget

### Done when
- `review_not_started`, `review_stuck` 자동 감지
- stale lock 자동 복구
- same handoff redispatch 1회 제한

---

## Packet C — Supervisor Serialization + Event Discipline
### 목적
최종 판정 계층에서 race와 중복 보고를 막는다.

### 해결할 문제
- supervisor runner 동시 실행
- decision race
- final report 중복
- manual/auto path overwrite

### 핵심 수단
- supervisor lock
- decision-once CAS
- event-once atomic write
- report-once guard

### Done when
- decision 1회만 기록
- report 1회만 전송
- stale supervisor actor no-op

---

## Packet D — Parser / Reason-Code Unification
### 목적
monitor/watchdog/pipeline/report가 같은 상황을 같은 언어로 해석하게 한다.

### 해결할 문제
- parser drift
- status 판단 불일치
- reason code 불일치
- 대시보드/리포트 해석 차이

### 핵심 수단
- shared parser helper (`work/omx-status-parse.py`)
- normalized schema
- reason code enum 통일

### Done when
- 같은 raw input → 같은 normalized interpretation
- reason code 체계가 전 구성요소에서 일치

---

## Packet E — Live proving / chaos validation
### 목적
문서/코드상 맞아 보이는 수준이 아니라, 실전에서 일부러 꼬아도 안전한지 증명한다.

### 해결할 문제
- synthetic selftest만 통과하고 live edge case에 약한 문제

### 핵심 수단
- live fixture repo
- stale actor injection
- duplicate runner injection
- forced timeout / lock / parse ambiguity scenario

### Done when
- representative failure scenarios에서 fail-closed 동작 확인

---

# Packet A 상세 설계

## 목표
상태 파일과 전이 규칙을 먼저 잠근다. Packet B/C는 그 위에 올라간다.

## 새 helper 제안
### 파일
`work/omx-state-update.py`

### 역할
모든 핵심 state write를 공통 경로로 통일한다.

### 최소 서브커맨드
1. `get`
2. `merge`
3. `cas`
4. `event-once`
5. `bump-epoch`
6. `transition`

### 기대 기능
- lock 획득
- json load
- 상태 전이 검증
- epoch 검증
- patch 적용
- `updatedAt`, `updatedBy`, `updateReason`, `stateVersion` 기록
- 저장 후 unlock

---

## lock 정책
### 권장 방식
`${state_file}.lock/` 디렉토리 lock

### lock 내부 owner metadata
`owner.json`
- `writer`
- `pid`
- `startedAtMs`
- `host`
- `reason`

Packet A에서는 stale lock cleanup까지 구현하지 않아도 된다.
단, owner metadata는 지금부터 남겨야 Packet B에서 재사용 가능하다.

---

## 공통 state schema 보강

### 모든 주요 state file 공통
- `stateVersion`
- `updatedAtMs`
- `updatedAt`
- `updatedBy`
- `updateReason`
- `transitionCount`
- `lastTransition`

### pipeline loop-meta 추가
- `attemptEpoch`
- `reviewEpoch`
- `supervisorEpoch`
- `statusOwner`
- `statusReason`
- `notificationState.events`
- `transitionLogTail`

### team monitor state 추가
- `monitorEpoch`
- `statusOwner`
- `statusReason`

### review-run 최소 추가
- `reviewEpoch`
- `handoffSentAtMs`
- `updatedAtMs`
- `updatedBy`

---

## 전이 정책

### 정상 전이
- `launching` → `monitoring`
- `monitoring` → `reviewing`
- `reviewing` → `awaiting_supervisor_review`
- `awaiting_supervisor_review` → `completed-awaiting-report`
- `awaiting_supervisor_review` → `escalated-awaiting-report`
- `completed-awaiting-report` → `reported`
- `escalated-awaiting-report` → `reported`

### retry / abort 전이
- `awaiting_supervisor_review` → `retrying`
- `retrying` → `retry_launching`
- `retry_launching` → `retry_launch_pending_detection`
- `retry_launch_pending_detection` → `monitoring`
- `retry_launch_pending_detection` → `retry_launch_failed`
- `*` → `aborting`
- `aborting` → `aborted`

### blocked / timeout 전이
- `monitoring` → `blocked`
- `reviewing` → `blocked`
- `awaiting_supervisor_review` → `awaiting_supervisor_review_timeout`
- `monitoring|reviewing|awaiting_supervisor_review` → `timeout`

### 명시적 금지 전이
- `reported` → anything else
- `aborted` → anything else
- `completed-awaiting-report` → `reviewing`
- `escalated-awaiting-report` → `retrying`
- `timeout` → `monitoring`

---

## epoch 모델

### attemptEpoch
새 attempt가 열릴 때 증가
- launch
- retry start

### reviewEpoch
새 review chain이 열릴 때 증가
- terminal review dispatch 직전

### supervisorEpoch
새 supervisor handoff가 준비될 때 증가
- review 완료 후 handoff 생성 직전

### 규칙
consumer는 write 전에 반드시 현재 epoch와 자기 epoch를 비교한다.
불일치면 no-op + log 남기고 종료한다.

---

## Packet A 파일별 적용 우선순위

### 1차
- `work/omx-pipeline.sh`
- `work/omx-pipeline-monitor.sh`

이 둘이 `loop-meta.json`을 가장 자주/중요하게 건드린다.

### 2차
- `work/omx-pipeline-supervisor-runner.sh`
- `work/omx-pipeline-report.sh`

여기서 event dedupe / final state discipline을 고정한다.

### 3차
- `work/omx-monitor-run.sh`
- `work/omx-monitor-watchdog.sh`
- `work/omx-terminal-review.sh`

여긴 Packet B 대비 최소한의 epoch/state discipline만 먼저 연결한다.

---

## Packet A 테스트 계획

### 반드시 추가할 selftest
1. stale epoch writer write 시도 → no-op
2. `reported` 이후 stale monitor가 `reviewing` write 시도 → reject
3. `aborted` 이후 stale runner write 시도 → reject
4. `notificationState.events` 동시 append → 중복/유실 없음
5. `completed-awaiting-report` 상태에서 monitor review reopen 시도 → reject
6. report 2회 실행 → 중복 방지
7. supervisor runner 2개 동시 실행 → decision/event 1회

### 회귀 테스트
- `bash work/omx-hardening-selftest.sh dry`
- `bash work/omx-pipeline-selftest.sh state`
- `bash work/omx-pipeline-selftest.sh e2e-state`

---

## Packet A stop conditions
아래 중 하나라도 발생하면 다음 Packet으로 넘어가지 않는다.

1. 정상 전이가 transition reject에 과도하게 걸림
2. stale guard가 live 경로까지 막음
3. final/report 경로가 누락 또는 중복됨
4. helper 도입 후 selftest가 비결정적으로 flaky 해짐

---

# Packet B 상세 설계 개요

## 핵심 질문
- review가 dispatch만 됐나?
- 실제 시작했나?
- 살아 있나?
- lock만 남고 죽었나?
- 자동 복구는 몇 번까지 허용하나?

## 핵심 필드
- `reviewQueuedAtMs`
- `reviewExpectedByMs`
- `reviewStartedAtMs`
- `lastProgressAtMs`
- `heartbeatCount`
- `redispatchCount`
- `reviewLease`

## 핵심 결과 코드
- `review_not_started`
- `review_stuck`
- `review_stale_lock`
- `review_redispatch_budget_exhausted`

---

# Packet C 상세 설계 개요

## 핵심 질문
- supervisor runner가 둘 이상 동시에 판정할 수 있는가?
- final report가 두 번 갈 수 있는가?
- manual-required 상태를 auto path가 덮을 수 있는가?

## 핵심 수단
- supervisor runner lock
- decision-once CAS
- final report once guard
- event-once atomic write

---

# Packet D 상세 설계 개요

## shared parser 목표
raw OMX team status / pane info / worker health를 **하나의 normalized schema**로 만든다.

### normalized example
- `pending`
- `in_progress`
- `completed`
- `failed`
- `dead_workers`
- `non_reporting_workers`
- `leader_pane_id`
- `leader_pane_missing`
- `leader_pane_unresolved`
- `worker_panes`
- `worker_pane_ids`
- `reason_codes`
- `raw_status`
- `phase`

## reason code 목표
- `leader_pane_missing`
- `leader_pane_unresolved`
- `leader_shell_idle`
- `repeated_deferred_leader_nudge`
- `worker_dead`
- `worker_non_reporting_persistent`
- `review_not_started`
- `review_stuck`
- `review_stale_lock`
- `parse_error`
- `epoch_mismatch`
- `state_transition_rejected`
- `not_found_ambiguous`

---

# Packet E 상세 설계 개요

## live proving 시나리오
1. leader stall live
2. review queued but never starts
3. stale review lock
4. stale watchdog run
5. duplicate supervisor runner
6. `reported` 이후 stale actor write
7. retry launch ambiguity
8. timeout vs final-adjacent collision

## 목표
문서/코드가 아니라 **운영 동작 자체가 fail-closed인지** 확인한다.

---

# 실행 원칙

## 원칙 1
한 Packet 안에서도 **작게 자르고 gate로 닫는다**.

## 원칙 2
각 Packet은 아래 보고 구조를 따른다.
- 현재 상태
- 바꾼 파일
- 막은 취약점
- 남은 리스크
- 다음 Packet 진입 가능 여부

## 원칙 3
`agent done != final done`
- 설계 완료
- 코드 반영
- selftest 통과
- live reasoning 검수
- 보고
를 분리한다.

---

# 추천 실행 순서 요약
1. Packet A — state discipline
2. Packet B — review liveness
3. Packet C — supervisor/event discipline
4. Packet D — parser/reason-code unification
5. Packet E — live/chaos validation

한 줄로 요약하면:

> **A로 상태를 잠그고, B로 살아있음을 증명하고, C로 최종 판정을 직렬화한 뒤, D/E로 해석 일관성과 실전 신뢰성을 닫는다.**

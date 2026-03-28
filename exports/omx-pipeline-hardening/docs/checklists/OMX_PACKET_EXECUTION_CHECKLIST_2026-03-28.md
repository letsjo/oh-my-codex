# OMX Packet Execution Checklist (2026-03-28)

> 사용 목적: OMX team/pipeline hardening을 Packet 단위로 진행할 때, 빠뜨리지 않고 하나씩 닫기 위한 실행 체크리스트.
>
> 기준 문서:
> - `docs/guides/OMX_PACKET_HARDENING_ROADMAP_2026-03-28.md`
> - `docs/guides/OMX_PIPELINE_HARDENING_DESIGN_2026-03-27.md`

---

# 공통 운영 규칙
- [ ] 변경 전에 대상 Packet의 목적 / 비목표 / 성공조건을 다시 확인했다.
- [ ] 상태 변경은 가능한 한 공통 helper 경유로 통일한다.
- [ ] stale actor / epoch mismatch는 fail-closed로 처리한다.
- [ ] `reported` / `aborted` / final-adjacent 상태는 재오픈 금지 원칙을 유지한다.
- [ ] 각 Packet 종료 전 selftest + 회귀 테스트를 실행한다.
- [ ] Packet 종료 보고에는 `바꾼 파일 / 막은 취약점 / 남은 리스크 / 다음 Packet 진입 가능 여부`를 포함한다.

---

# Packet A — State Discipline Hardening

## A0. Preflight
- [x] 현재 관련 파일 변경 범위를 확인했다.
- [x] 상태 write가 어디서 일어나는지 grep/rg로 목록화했다.
- [x] loop-meta / monitor state / review-run의 현재 필드 차이를 파악했다.

## A1. 공통 helper 설계
- [x] `work/omx-state-update.py` 파일을 만들었다.
- [x] lock 획득/해제 경로를 구현했다.
- [x] `get` 동작을 구현했다.
- [x] `merge` 동작을 구현했다.
- [x] `cas` 동작을 구현했다.
- [x] `event-once` 동작을 구현했다.
- [x] `bump-epoch` 동작을 구현했다.
- [x] writer provenance (`updatedAt*`, `updatedBy`, `updateReason`) 기록을 넣었다.

## A2. 전이/epoch 규칙 고정
- [x] 허용 전이표를 코드 상수 또는 helper 내부 정책으로 고정했다.
- [x] 금지 전이표를 고정했다.
- [x] `attemptEpoch` 규칙을 고정했다.
- [x] `reviewEpoch` 규칙을 고정했다.
- [x] `supervisorEpoch` 규칙을 고정했다.
- [x] epoch mismatch 시 no-op + reason 기록 경로를 만들었다.

## A3. 1차 이관
### `work/omx-pipeline.sh`
- [x] 주요 상태 write를 helper 경유로 바꿨다.
- [x] supervisor decision write에 transition/epoch guard를 붙였다.
- [x] abort path write를 helper 경유로 바꿨다.

### `work/omx-pipeline-monitor.sh`
- [x] `reviewing` 진입 write를 helper 경유로 바꿨다.
- [x] parse_error/unknown blocked write를 helper 경유로 바꿨다.
- [x] stale monitor가 review chain을 다시 열지 못하게 막았다.

## A4. 2차 이관
### `work/omx-pipeline-supervisor-runner.sh`
- [x] `notificationState.events` 갱신을 helper 경유로 바꿨다.
- [x] timeout 승격 write를 helper 경유로 바꿨다.
- [x] manual supervisor notify bookkeeping을 helper 경유로 바꿨다.

### `work/omx-pipeline-report.sh`
- [x] `reported` 진입 write를 helper 경유로 바꿨다.
- [x] final report bookkeeping이 stale actor에 의해 덮이지 않게 했다.

## A5. 3차 이관
### `work/omx-monitor-run.sh`
- [x] monitor state write를 helper 경유로 바꿨다.
- [x] request routing metadata write를 helper 경유로 바꿨다.

### `work/omx-monitor-watchdog.sh`
- [x] watchdog bookkeeping write를 helper 경유로 바꿨다.
- [x] stale watchdog run이 최신 상태를 덮지 못하게 했다.

### `work/omx-terminal-review.sh`
- [x] 최소한 review-run write는 helper 경유로 바꿨다.
- [x] `reviewEpoch` / `handoffSentAtMs` 정합을 맞췄다.

## A6. Packet A selftest
- [x] stale epoch writer no-op 테스트를 추가했다.
- [x] `reported` 이후 stale monitor write reject 테스트를 추가했다.
- [x] `aborted` 이후 stale runner write reject 테스트를 추가했다.
- [x] `notificationState.events` 동시 append 보존 테스트를 추가했다.
- [x] `completed-awaiting-report` 상태 review reopen reject 테스트를 추가했다.
- [x] report 2회 실행 idempotency 테스트를 추가했다.
- [x] supervisor runner 중복 실행 방어 테스트를 추가했다.

## A7. Gate
- [x] `bash work/omx-hardening-selftest.sh dry`
- [x] `bash work/omx-pipeline-selftest.sh state`
- [x] `bash work/omx-pipeline-selftest.sh e2e-state`
- [x] 정상 전이가 transition reject에 과도하게 걸리지 않았다.
- [x] stale guard가 live 경로를 막지 않았다.
- [x] final/report 경로 중복/누락이 없다.
- [x] Packet B로 진입해도 된다고 판정했다.

---

# Packet B — Review Liveness Hardening

## B1. review lease
- [x] `review-run.json` 필드 스키마를 확장했다.
- [x] `startedAtMs`를 기록한다.
- [x] `lastProgressAtMs`를 step마다 갱신한다.
- [x] `heartbeatCount`를 갱신한다.
- [x] `phase` / `step`를 기록한다.
- [x] `reviewEpoch` / `handoffSentAtMs`를 유지한다.

## B2. queued vs started 분리
- [x] `reviewQueuedAtMs`를 기록한다.
- [x] `reviewExpectedByMs`를 계산한다.
- [x] `reviewStartedAtMs`를 분리한다.
- [x] queued but not started 감지 경로를 넣었다.

## B3. stale lock 복구
- [x] review lock owner metadata를 남긴다.
- [x] stale lock 판정식을 정의했다.
- [x] stale lock 자동 정리 경로를 넣었다.

## B4. stuck review 감지
- [x] `status=running` + stale heartbeat 조합을 감지한다.
- [x] same handoff redispatch 1회 제한을 넣었다.
- [x] budget 초과 시 manual escalation 한다.

## B5. Packet B tests
- [x] review queued but not started 테스트
- [x] review running but no heartbeat 테스트
- [x] stale lock recovery 테스트
- [x] redispatch 2회차 manual escalation 테스트

## B6. Gate
- [x] review_not_started 감지 OK
- [x] review_stuck 감지 OK
- [x] stale lock 자동 복구 OK
- [x] watchdog가 running을 completed로 착각하지 않음

---

# Packet C — Supervisor Serialization + Event Discipline

## C1. supervisor 직렬화
- [x] supervisor runner lock 도입
- [x] decision-once CAS 도입
- [x] stale supervisor actor no-op 처리

## C2. event discipline
- [x] event key 체계를 고정했다.
- [x] `review_started_*` event-once 보장
- [x] `awaiting_supervisor_review_*` event-once 보장
- [x] `supervisor_decision_*` event-once 보장
- [x] `final_reported_*` event-once 보장

## C3. report once
- [x] final report 중복 전송 방지
- [x] stale report actor no-op

## C4. Packet C tests
- [x] supervisor runner 2개 동시 실행 테스트
- [x] pass/retry/escalate 중복 경합 방어 테스트
- [x] final report 2회 실행 idempotency 테스트

## C5. Gate
- [x] decision 1회만 기록됨
- [x] report 1회만 전송됨
- [x] event dedupe race 없음

---

# Packet D — Parser / Reason-Code Unification

## D1. shared parser
- [x] `work/omx-status-parse.py` helper로 status/worker/pane normalize 경로를 단일화했다.
- [x] team status normalize output(`status`, counts, `reason_codes`)을 고정했다.
- [x] worker health normalize output(`worker_dead`, `worker_non_reporting_persistent`)을 고정했다.
- [x] pane metadata normalize output(`leader_pane_id`, `leader_pane_unresolved`, `worker_pane_ids`)을 고정했다.

## D2. reason code enum
- [x] `leader_pane_missing`
- [x] `leader_pane_unresolved`
- [x] `leader_shell_idle`
- [x] `repeated_deferred_leader_nudge`
- [x] `worker_dead`
- [x] `worker_non_reporting_persistent`
- [x] `review_not_started`
- [x] `review_stuck`
- [x] `review_stale_lock`
- [x] `parse_error`
- [x] `epoch_mismatch`
- [x] `state_transition_rejected`
- [x] `not_found_ambiguous`

## D3. consumer 통일
- [x] `omx-monitor-run.sh`가 shared parser를 사용한다.
- [x] `omx-monitor-watchdog.sh` / `omx-pipeline-review-watchdog.sh`가 shared reason normalization을 사용한다.
- [x] `omx-pipeline-monitor.sh`가 shared parser를 사용한다.
- [x] `omx-pipeline-selftest.sh` / `omx-hardening-selftest.sh`가 shared parser fixture를 검증한다.

## D4. Gate
- [x] 같은 raw input(text/json fixture)에서 같은 normalized 결과가 selftest로 검증된다.
- [x] monitor/watchdog/pipeline/selftest reason code drift를 canonical enum으로 제거했다.

---

# Packet E — Live proving / chaos validation

## E1. live fixture
- [ ] 최소 fixture repo 준비
- [ ] chaos scenario 실행 계획 준비

## E2. 실전 시나리오
- [ ] leader stall live
- [ ] review queued but never starts
- [ ] stale review lock
- [ ] stale watchdog run
- [ ] duplicate supervisor runner
- [ ] `reported` 이후 stale actor write
- [ ] retry launch ambiguity
- [ ] timeout vs final-adjacent collision

## E3. Gate
- [ ] fail-closed 동작 확인
- [ ] 중복 알림/중복 report 없음
- [ ] operator가 원인을 reason code로 설명 가능

---

# 완료 보고 체크리스트
각 Packet 완료 보고 전에 확인:
- [ ] 바꾼 파일 목록을 정리했다.
- [ ] 막은 취약점을 1줄씩 정리했다.
- [ ] 남은 리스크를 분리했다.
- [ ] 다음 Packet 진입 조건 충족 여부를 판정했다.
- [ ] 필요하면 다음 Packet에 carry-over 항목을 넘겼다.

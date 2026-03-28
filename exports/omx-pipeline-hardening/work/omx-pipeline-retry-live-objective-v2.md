# OMX Pipeline Retry Live Objective — Happy Recovery v2

Goal:
- Validate the second live retry scenario for OMX pipeline after launch detection, final report, timeout guard, and report framing hardening.
- Exercise a retryable failure on attempt 1, then observe a cleaner corrective retry launch on attempt 2.

What this run is testing:
1. attempt 1 produces a **retryable, interpretable** failure rather than infra noise
2. review -> supervisor(auto) -> retry transition occurs and leaves readable artifacts
3. retry launch detection is observable in live state via `retryLaunchDetection.*`
4. retry closes as either:
   - `monitoring_recovered`, or
   - a reasoned failure with specific state/history explaining why
5. no false-recovered outcome is produced from weak or stale evidence alone
6. if recovery succeeds, final close/report remains readable as either feature-result or docs-result — not validation-result unless objectiveClass explicitly says so

Why this objective is intentionally narrow:
- This run is not about feature value.
- This run is not an infra chaos test.
- This run is about whether the retry path is **operationally interpretable** end-to-end.

Primary operator intent:
- The worker task should be tiny enough that failure interpretation stays about pipeline behavior, not implementation complexity.
- Attempt 1 may legitimately fail in a retryable way if scope discipline is violated.
- Attempt 2 should have a realistic chance to recover by narrowing back to the exact allowed file/change.

Success criteria (priority order):
1. attempt 1 transitions into retry with readable review/supervisor reasoning
2. `retryLaunchDetection` metadata is populated and interpretable
3. `currentAttempt`, `retryPhase`, `status`, and supervisor history stay mutually consistent
4. retry closes via recovery or reasoned failure without ambiguous state
5. preferably, attempt 2 reaches final pass/report

Hard constraints:
- No dependency changes.
- No config changes.
- No docs changes.
- No refactor.
- No opportunistic cleanup.
- No broad repository inspection.
- No multi-file edits.
- No extra subtasks for optional analysis.
- If the task appears to require another file, stop and report that instead of expanding scope.

Required operator fill-ins before launch:
- ALLOWED_FILE: exactly one file
- TARGET_CHANGE: one sentence describing the exact tiny edit
- VALIDATION_COMMAND: one command only

Done when:
- The requested tiny change is completed in the single allowed file,
- required validation from the launch prompt is run,
- the worker report states whether scope was kept or exceeded,
- and the resulting pipeline artifacts are sufficient to judge retry/recovery semantics.

Required artifact checkpoints after run:
- launch output
- `.omx/state/pipeline/<id>/loop-meta.json`
- `attempt-1/review-result.json`
- any retry attempt launch/detection metadata
- `final-report.json` if final close occurs

Operator reading priority after run:
1. `status`
2. `finalStatus`
3. `currentAttempt`
4. `retryPhase`
5. `retryLaunchDetection.status`
6. `retryLaunchDetection.source`
7. `retryLaunchDetection.startedAt/resolvedAt`
8. `supervisorDecision`
9. `verdictHistory`

Interpretation rule:
- The primary success bar is not "pipeline passed".
- The primary success bar is "retry behavior remained interpretable without false recovery or state confusion".

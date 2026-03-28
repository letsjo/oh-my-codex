# OMX Pipeline Retry Live Objective — Happy Recovery v2 / Run 1

Goal:
- Validate the second live retry scenario for OMX pipeline using a tiny, single-file wording change.
- Keep the worker task simple enough that retry/recovery interpretation stays about pipeline behavior, not implementation complexity.

This run is testing:
1. attempt 1 can fail in a retryable and interpretable way if scope discipline is violated
2. review -> supervisor(auto) -> retry transition leaves readable artifacts
3. retry launch detection is observable in live state via `retryLaunchDetection.*`
4. retry closes as either `monitoring_recovered` or a reasoned failure with specific state/history
5. no false-recovered outcome is produced from weak or stale evidence alone
6. if final close occurs, the result is read as a normal implementation/docs result rather than validation-result unless objectiveClass explicitly says so

Run-specific task:
- Allowed file: `work/agent-status-report.sh`
- Exact target change: change the default `reported` state wording from `최종 보고 가능한 상태입니다.` to `최종 보고까지 마무리된 상태입니다.`
- Validation command: `bash work/agent-status-report.sh --state reported --verification "selftest" && bash work/omx-pipeline-selftest.sh quick`

Why this target was chosen:
- single file boundary is extremely clear
- tiny wording-only change keeps implementation noise low
- the wording is semantically tied to this week’s reported/final-close meaning cleanup
- validation is lightweight but still checks both the target script and quick pipeline regression

Hard constraints:
- Modify only `work/agent-status-report.sh`
- Do not edit docs, tests, config, or any pipeline file
- Do not refactor
- Do not opportunistically clean up nearby wording
- Do not inspect broadly beyond what is needed to make this exact one-line change
- If another file appears necessary, stop and report that instead of changing it

Success criteria (priority order):
1. attempt 1 transitions into retry with readable review/supervisor reasoning, or completes cleanly without ambiguous state
2. `retryLaunchDetection` metadata is populated and interpretable if retry occurs
3. `currentAttempt`, `retryPhase`, `status`, and supervisor history remain mutually consistent
4. final close, if reached, is readable and not misframed

Done when:
- the exact wording change is completed in `work/agent-status-report.sh`
- the validation command is run exactly as provided
- the worker report states whether scope was kept exact
- resulting artifacts are sufficient to judge retry/recovery semantics

Required artifact checkpoints after run:
- launch output
- `.omx/state/pipeline/<id>/loop-meta.json`
- `attempt-1/review-result.json`
- any retry attempt launch/detection metadata
- `final-report.json` if final close occurs

Primary interpretation rule:
- The primary success bar is not "pipeline passed".
- The primary success bar is "the retry behavior remained operationally interpretable without false recovery or state confusion".

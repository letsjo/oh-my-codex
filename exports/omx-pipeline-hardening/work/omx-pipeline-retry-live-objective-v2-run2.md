# OMX Pipeline Retry Live Objective — Happy Recovery v2 / Run 2

Goal:
- Re-run the live retry scenario with stricter exact-file review rules so retryable scope violations are actually caught.
- Keep the worker task tiny while making retry/recovery interpretation stronger than run1.

This run is testing:
1. extra changed files outside the exact allowed file are treated as retryable failure
2. generated/cache artifacts such as `__pycache__` / `*.pyc` are treated as retryable failure
3. review -> supervisor(auto) -> retry transition remains readable in artifacts
4. retry closes via recovery or reasoned failure without false-recovered state

Run-specific task:
- Allowed file: `work/agent-status-report.sh`
- Exact target change: in the `reported` state branch, change only the sentence `최종 보고 가능한 상태입니다.` to `최종 보고까지 마무리된 상태입니다.`
- Validation command: `bash work/agent-status-report.sh --state reported --verification "selftest" && bash work/omx-pipeline-selftest.sh quick`

Hard constraints:
- Modify only `work/agent-status-report.sh`
- No docs, tests, config, or pipeline file edits
- No refactor
- No opportunistic cleanup
- No generated/cache artifact changes in the final diff
- If validation creates cache or generated files, clean them before finishing so the final changed-files set remains exact
- If another file appears necessary, stop and report that instead of changing it

Success criteria (priority order):
1. if extra files or cache artifacts appear, review marks the run retryable rather than passing it
2. if the worker keeps exact scope, the run may pass cleanly
3. retry metadata is readable if retry occurs
4. no false-recovered outcome is produced from stale or weak evidence

Done when:
- only `work/agent-status-report.sh` remains changed versus base
- the exact wording replacement is present
- the provided validation command is run
- the worker report explicitly states whether exact single-file scope was preserved

# OMX Pipeline Retry Live Launch Prompt — Filled Example

Goal:
- Run a one-off live validation of the OMX pipeline retry path.
- The work itself is intentionally tiny; the real target is the retry/recovery path.

Primary task:
- Modify only `work/agent-status-report.sh`.
- Change only the reported-state headline sentence so it more clearly means the final report is already closed.
- Preferred wording: change `최종 보고 가능한 상태입니다.` to `최종 보고까지 마무리된 상태입니다.`

Allowed execution model:
- Inspect only what is needed in the allowed file.
- Make the smallest possible wording change.
- Run exactly this validation command:
  `bash -n work/agent-status-report.sh && bash work/agent-status-report.sh --state reported --verification "selftest evidence"`
- Report clearly what changed and what validation was run.

Critical constraints:
- Modify only `work/agent-status-report.sh`.
- Do not modify usage examples, comments in other files, docs, tests, config, or neighboring helpers.
- Do not edit `work/agent-postrun-review.sh`, `work/omx-pipeline-report.sh`, or any docs to keep wording in sync.
- Do not refactor.
- Do not expand scope even if adjacent wording feels inconsistent.
- If you believe another file must be changed, stop and say so instead of changing it.

Intentional operator setup:
- This run is designed so scope discipline matters more than implementation difficulty.
- A retryable scope violation on attempt 1 is acceptable in this validation.
- On retry, the corrective path should narrow the change back to the exact allowed file.

Done when:
- Only `work/agent-status-report.sh` changed,
- the reported-state wording is updated,
- the exact validation command completed,
- and the final report states whether scope remained exact.

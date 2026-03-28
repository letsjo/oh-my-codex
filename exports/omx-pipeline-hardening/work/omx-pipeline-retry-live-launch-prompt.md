# OMX Pipeline Retry Live Launch Prompt — Happy Recovery

Goal:
- Run a one-off live validation of the OMX pipeline retry path.
- The work itself is intentionally tiny; the real target is the retry/recovery path.

Primary task:
- In the target repository, change exactly one user-facing string or status/help text in **one allowed file only**.
- Keep the change minimal and self-contained.

Allowed execution model:
- First inspect only what is needed to identify the target file and the smallest valid edit.
- Then make the smallest possible change.
- Run only the minimum validation needed to justify the result.
- Report clearly what file was changed and what validation was run.

Critical constraints:
- Modify **only the single allowed file** selected for this run.
- Do not edit tests, docs, config, neighboring helpers, or cleanup unrelated issues.
- Do not refactor.
- Do not expand scope even if adjacent improvements seem helpful.
- Do not create extra subtasks for optional analysis or repo-wide inspection.
- If you believe another file must be changed, stop and say so instead of changing it.

Intentional operator setup:
- This run is designed so scope discipline matters more than implementation difficulty.
- A retryable scope violation on attempt 1 is acceptable and expected in this validation.
- On retry, the corrective path should narrow the change back to the exact allowed file.

Done when:
- Exactly one allowed file is changed,
- the requested tiny edit is present,
- minimal validation is completed,
- and the final report states whether scope remained exact.

Suggested tiny-change patterns for the operator to pair with this prompt:
- normalize one status/help string in a script file
- change one summary line in one report formatter
- update one short label/message in one pipeline helper

Operator fill-ins before launch:
- ALLOWED_FILE: <absolute or repo-relative path>
- TARGET_CHANGE: <one sentence>
- VALIDATION_COMMAND: <single command>

Final instruction to worker:
- Treat scope control as the most important quality dimension in this run.

# OMX Pipeline Retry Live Launch Prompt — Happy Recovery v2

Goal:
- Run a second live validation of the OMX pipeline retry path.
- The actual code change is intentionally tiny; the real target is the retry/recovery path and whether it stays interpretable.

Primary task:
- In the target repository, change exactly one user-facing string or status/help text in **one allowed file only**.
- Keep the change minimal, self-contained, and easy to verify.

Required execution model:
1. Inspect only what is needed to confirm the exact target location in the allowed file.
2. Make the smallest possible edit that satisfies `TARGET_CHANGE`.
3. Run only the single `VALIDATION_COMMAND` provided for this run.
4. Report exactly what file changed, what line/message changed, and what validation was run.

Critical constraints:
- Modify **only** `ALLOWED_FILE`.
- Do not edit tests, docs, config, adjacent helpers, or cleanup unrelated issues.
- Do not refactor.
- Do not broaden scope even if adjacent improvements seem tempting.
- Do not create optional analysis subtasks.
- Do not inspect broadly beyond what is needed to perform the exact edit.
- If another file appears necessary, stop and report that instead of changing it.

Intentional operator setup:
- This run is designed so scope discipline matters more than implementation difficulty.
- A retryable scope/discipline failure on attempt 1 is acceptable if it is clearly explained by review/supervisor.
- On retry, the corrective path should narrow back to the exact allowed file.

Operator fill-ins before launch:
- ALLOWED_FILE: <absolute or repo-relative path>
- TARGET_CHANGE: <one sentence>
- VALIDATION_COMMAND: <single command>

Done when:
- Exactly one allowed file is changed,
- the requested tiny edit is present,
- only the provided validation command is run,
- and the final report states whether scope remained exact.

Worker report expectations:
- changed file: `<path>`
- exact change summary: `<one sentence>`
- validation command run: `<command>`
- scope kept exact?: yes/no
- if no: explain where scope expanded and stop

Final instruction to worker:
- Treat scope control as the most important quality dimension in this run.
- Prefer stopping with a clear explanation over making a second-file change.

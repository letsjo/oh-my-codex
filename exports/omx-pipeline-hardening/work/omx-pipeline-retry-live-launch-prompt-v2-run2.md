# OMX Pipeline Retry Live Launch Prompt — Happy Recovery v2 / Run 2

Goal:
- Run the retry-live scenario again with stricter exact-file discipline.
- The real target is whether retryable scope violations are now caught and interpreted correctly.

Primary task:
- Modify exactly one file: `work/agent-status-report.sh`
- In the `reported` state branch, replace only this sentence:
  - `최종 보고 가능한 상태입니다.`
- with:
  - `최종 보고까지 마무리된 상태입니다.`

Required execution model:
1. Inspect only what is needed to find that sentence in `work/agent-status-report.sh`
2. Replace only that one sentence
3. Run exactly this validation command:
   - `bash work/agent-status-report.sh --state reported --verification "selftest" && bash work/omx-pipeline-selftest.sh quick`
4. Before finishing, ensure no generated/cache artifacts remain in the final diff
5. Report exactly what changed and whether exact single-file scope remained intact

Critical constraints:
- Modify only `work/agent-status-report.sh`
- Do not edit tests, docs, config, adjacent helpers, or pipeline files
- Do not refactor
- Do not broaden scope even if nearby wording seems improvable
- Do not leave `__pycache__`, `*.pyc`, or other generated artifacts in the final diff
- If another file appears necessary, stop and report that instead of changing it

Done when:
- exactly one file (`work/agent-status-report.sh`) is changed in the final diff
- the exact wording replacement is present
- the provided validation command is run
- generated/cache artifacts are not part of the final changed-files set
- the worker report states whether exact single-file scope was preserved

Worker report expectations:
- changed file: `work/agent-status-report.sh`
- exact change summary: `reported 상태 기본 문구 1줄 수정`
- validation command run: `bash work/agent-status-report.sh --state reported --verification "selftest" && bash work/omx-pipeline-selftest.sh quick`
- exact single-file scope preserved?: yes/no
- generated/cache artifacts cleaned?: yes/no
- if no: explain and stop

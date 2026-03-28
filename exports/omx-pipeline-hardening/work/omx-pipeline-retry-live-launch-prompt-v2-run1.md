# OMX Pipeline Retry Live Launch Prompt — Happy Recovery v2 / Run 1

Goal:
- Run a second live validation of the OMX pipeline retry path.
- The actual code change is intentionally tiny; the real target is whether retry/recovery stays interpretable.

Primary task:
- In the target repository, modify exactly one file: `work/agent-status-report.sh`
- Change the default `reported` state wording from:
  - `최종 보고 가능한 상태입니다.`
- to:
  - `최종 보고까지 마무리된 상태입니다.`

Required execution model:
1. Inspect only what is needed to locate the `reported` state message in `work/agent-status-report.sh`
2. Make the smallest possible edit to replace that one sentence
3. Run exactly this validation command and no substitute:
   - `bash work/agent-status-report.sh --state reported --verification "selftest" && bash work/omx-pipeline-selftest.sh quick`
4. Report exactly what changed and whether scope remained exact

Critical constraints:
- Modify only `work/agent-status-report.sh`
- Do not edit tests, docs, config, adjacent helpers, or pipeline files
- Do not refactor
- Do not broaden scope even if nearby wording seems improvable
- Do not create optional analysis subtasks
- If another file appears necessary, stop and report that instead of changing it

Done when:
- exactly one file (`work/agent-status-report.sh`) is changed
- the exact wording replacement is present
- the provided validation command is run
- the final worker report states whether scope remained exact

Worker report expectations:
- changed file: `work/agent-status-report.sh`
- exact change summary: `reported 상태 기본 문구 1줄 수정`
- validation command run: `bash work/agent-status-report.sh --state reported --verification "selftest" && bash work/omx-pipeline-selftest.sh quick`
- scope kept exact?: yes/no
- if no: explain where scope expanded and stop

Final instruction to worker:
- Treat scope control as the most important quality dimension in this run.
- Prefer stopping with a clear explanation over touching a second file.

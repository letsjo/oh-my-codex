# OMX Pipeline Retry Live Objective — Happy Recovery

Goal:
- Validate the live retry path of OMX pipeline after retry-detection hardening.
- Exercise a real retryable failure on attempt 1, then observe retry launch recovery on attempt 2.

What this run is testing:
1. review -> supervisor(auto) -> retry transition occurs on a retryable quality issue
2. retry launch is observable in live state
3. retry detection closes safely via recovery or reasoned failure
4. no false-recovered outcome is produced from weak state evidence alone

Success criteria (priority order):
1. attempt 1 transitions into retry
2. `retryLaunchDetection` metadata is populated and interpretable
3. retry closes as either:
   - `monitoring_recovered`, or
   - a reasoned failure with specific `failureReason`
4. if recovery succeeds, the pipeline preferably reaches final pass/report

Task for worker:
- Make a very small, localized change in exactly one allowed file to satisfy the launch prompt.
- Do not broaden scope.
- Do not touch supporting docs, tests, config, or adjacent files unless explicitly allowed.

Why this objective is intentionally narrow:
- This run is not about feature value.
- It is about creating a correction-friendly retry path with minimal runtime noise.

Hard constraints:
- No dependency changes.
- No refactor.
- No cleanup outside the exact requested file.
- No documentation changes.
- No opportunistic test additions.
- No broad repository inspection.
- No extra decomposition beyond what is strictly needed.

Done when:
- The requested tiny change is completed in the single allowed file,
- required validation from the launch prompt is run,
- and the worker report clearly states whether scope was kept or exceeded.

Operator note:
- This objective is for a manual one-off live retry validation run.
- It is intentionally designed so attempt 1 may become a retryable scope violation, and attempt 2 can correct it.

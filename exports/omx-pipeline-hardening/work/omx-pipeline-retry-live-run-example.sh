#!/usr/bin/env bash
# Example launch for manual retry-live happy-recovery validation.
# Review values before running.
set -euo pipefail

REPO="${OMX_WORKSPACE_ROOT:-$HOME/.openclaw/workspace}"
OBJECTIVE_FILE="$REPO/work/omx-pipeline-retry-live-objective.md"
PROMPT_FILE="$REPO/work/omx-pipeline-retry-live-launch-prompt-filled.md"

bash "$REPO/work/omx-pipeline.sh" launch \
  --repo "$REPO" \
  --objective-file "$OBJECTIVE_FILE" \
  --prompt-file "$PROMPT_FILE" \
  --workers 1 \
  --worker-role executor \
  --max-retries 2 \
  --monitor-every 1m \
  --timeout-minutes 20 \
  --alerts on \
  --report-topic 10 \
  --progress-topic 454 \
  --report-to alarm \
  --supervisor-mode auto

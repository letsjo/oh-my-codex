#!/bin/bash
set -euo pipefail

MODE="${1:-bug}"
REPO="${2:-${OMX_WORKSPACE_ROOT:-$HOME/.openclaw/workspace}/ec_dev_tool_extension}"

bash "$HOME/.openclaw/workspace/work/omx-open-task.sh" "$MODE"
bash "$HOME/.openclaw/workspace/work/omx-run-task.sh" "$MODE" "$REPO"

#!/bin/bash
set -euo pipefail

LABEL="${1:-omx-task}"
REPO="${2:-.}"
RANGE="${3:-HEAD~5..HEAD}"

bash ${OMX_WORKSPACE_ROOT:-$HOME/.openclaw/workspace}/work/agent-postrun-review.sh "$LABEL" "$REPO" "$RANGE" omx

#!/bin/bash
set -euo pipefail

REPO="${1:-${OMX_WORKSPACE_ROOT:-$HOME/.openclaw/workspace}/ec_dev_tool_extension}"
shift $(( $# > 0 ? 1 : 0 )) || true
PROMPT="${*:-Reproduce the reported issue, isolate the real root cause, implement the smallest defensible fix, validate the repaired path, and report concrete evidence before calling it done.}"

cd "$REPO"
echo "[omx-bugfix-preset] repo=$REPO"
echo "[omx-bugfix-preset] mode=codex-only debugger lane"
echo "[omx-bugfix-preset] prompt=$PROMPT"
exec bash "$HOME/.openclaw/workspace/work/omx-team-with-monitor.sh" --repo "$REPO" -- 3:debugger "$PROMPT"

#!/bin/bash
set -euo pipefail

REPO="${1:-${OMX_WORKSPACE_ROOT:-$HOME/.openclaw/workspace}/ec_dev_tool_extension}"
shift $(( $# > 0 ? 1 : 0 )) || true
PROMPT="${*:-Refactor the targeted area with disciplined scope. Preserve behavior, improve boundaries, reduce unnecessary complexity, validate the changed path, and report evidence and remaining risk.}"

cd "$REPO"
echo "[omx-refactor-preset] repo=$REPO"
echo "[omx-refactor-preset] mode=codex-only execution lane"
echo "[omx-refactor-preset] prompt=$PROMPT"
exec bash "$HOME/.openclaw/workspace/work/omx-team-with-monitor.sh" --repo "$REPO" -- 3:executor "$PROMPT"

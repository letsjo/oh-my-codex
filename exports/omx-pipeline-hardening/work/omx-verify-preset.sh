#!/bin/bash
set -euo pipefail

REPO="${1:-${OMX_WORKSPACE_ROOT:-$HOME/.openclaw/workspace}/ec_dev_tool_extension}"
shift $(( $# > 0 ? 1 : 0 )) || true
PROMPT="${*:-Treat this as a release gate. Check whether the claimed result satisfies the real requirement, identify hidden regressions, challenge weak evidence, and return a crisp ship / no-ship judgment with concrete reasons.}"

cd "$REPO"
echo "[omx-verify-preset] repo=$REPO"
echo "[omx-verify-preset] mode=codex-only verification gate"
echo "[omx-verify-preset] prompt=$PROMPT"
exec bash "$HOME/.openclaw/workspace/work/omx-team-with-monitor.sh" --repo "$REPO" -- 2:verifier "$PROMPT"

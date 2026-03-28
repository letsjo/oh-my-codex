#!/bin/bash
set -euo pipefail

REPO="${1:-${OMX_WORKSPACE_ROOT:-$HOME/.openclaw/workspace}/ec_dev_tool_extension}"
shift $(( $# > 0 ? 1 : 0 )) || true
PROMPT="${*:-Split work into investigation, implementation, and verification lanes. Keep scope disciplined, avoid speculative expansion, and report concrete evidence clearly.}"

cd "$REPO"
echo "[omx-mixed-safe-preset] repo=$REPO"
echo "[omx-mixed-safe-preset] mode=mixed claude,codex,codex"
echo "[omx-mixed-safe-preset] warning=use only when Claude analysis is truly needed and A-mode/allowance is available"
echo "[omx-mixed-safe-preset] prompt=$PROMPT"
exec env OMX_TEAM_WORKER_CLI_MAP=claude,codex,codex bash "$HOME/.openclaw/workspace/work/omx-team-with-monitor.sh" --repo "$REPO" -- 3:executor "$PROMPT"

#!/bin/bash
set -euo pipefail

REPO="${1:-${OMX_WORKSPACE_ROOT:-$HOME/.openclaw/workspace}/ec_dev_tool_extension}"
TASK_FILE="${2:-/tmp/omx-verify-task.txt}"

mkdir -p "$(dirname "$TASK_FILE")"
if [ ! -f "$TASK_FILE" ]; then
  cat > "$TASK_FILE" <<'EOF'
Treat this as a release gate. Check whether the claimed result satisfies the real requirement, identify hidden regressions, challenge weak evidence, and return a crisp ship / no-ship judgment with concrete reasons.
EOF
fi

cd "$REPO"
echo "[omx-verify-file-preset] repo=$REPO"
echo "[omx-verify-file-preset] task_file=$TASK_FILE"
echo "[omx-verify-file-preset] edit the task file first if needed, then rerun"
exec bash "$HOME/.openclaw/workspace/work/omx-team-with-monitor.sh" --repo "$REPO" -- 2:verifier "$(cat "$TASK_FILE")"

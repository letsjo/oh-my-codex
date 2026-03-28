#!/bin/bash
set -euo pipefail

REPO="${1:-${OMX_WORKSPACE_ROOT:-$HOME/.openclaw/workspace}/ec_dev_tool_extension}"
TASK_FILE="${2:-/tmp/omx-bugfix-task.txt}"

mkdir -p "$(dirname "$TASK_FILE")"
if [ ! -f "$TASK_FILE" ]; then
  cat > "$TASK_FILE" <<'EOF'
Reproduce the reported issue, isolate the real root cause, implement the smallest defensible fix, validate the repaired path, and report concrete evidence before calling it done.
EOF
fi

cd "$REPO"
echo "[omx-bugfix-file-preset] repo=$REPO"
echo "[omx-bugfix-file-preset] task_file=$TASK_FILE"
echo "[omx-bugfix-file-preset] edit the task file first if needed, then rerun"
exec bash "$HOME/.openclaw/workspace/work/omx-team-with-monitor.sh" --repo "$REPO" -- 3:debugger "$(cat "$TASK_FILE")"

#!/bin/bash
set -euo pipefail

REPO="${1:-${OMX_WORKSPACE_ROOT:-$HOME/.openclaw/workspace}/ec_dev_tool_extension}"
TASK_FILE="${2:-/tmp/omx-refactor-task.txt}"

mkdir -p "$(dirname "$TASK_FILE")"
if [ ! -f "$TASK_FILE" ]; then
  cat > "$TASK_FILE" <<'EOF'
Refactor the targeted area with disciplined scope. Preserve behavior, improve boundaries, reduce unnecessary complexity, validate the changed path, and report evidence and remaining risk.
EOF
fi

cd "$REPO"
echo "[omx-refactor-file-preset] repo=$REPO"
echo "[omx-refactor-file-preset] task_file=$TASK_FILE"
echo "[omx-refactor-file-preset] edit the task file first if needed, then rerun"
exec bash "$HOME/.openclaw/workspace/work/omx-team-with-monitor.sh" --repo "$REPO" -- 3:executor "$(cat "$TASK_FILE")"

#!/bin/bash
set -euo pipefail

MODE="${1:-bug}"
TASK_FILE=""
DEFAULT_CONTENT=""

case "$MODE" in
  bug)
    TASK_FILE="/tmp/omx-bugfix-task.txt"
    DEFAULT_CONTENT='Reproduce the reported issue, isolate the real root cause, implement the smallest defensible fix, validate the repaired path, and report concrete evidence before calling it done.'
    ;;
  refactor)
    TASK_FILE="/tmp/omx-refactor-task.txt"
    DEFAULT_CONTENT='Refactor the targeted area with disciplined scope. Preserve behavior, improve boundaries, reduce unnecessary complexity, validate the changed path, and report evidence and remaining risk.'
    ;;
  verify)
    TASK_FILE="/tmp/omx-verify-task.txt"
    DEFAULT_CONTENT='Treat this as a release gate. Check whether the claimed result satisfies the real requirement, identify hidden regressions, challenge weak evidence, and return a crisp ship / no-ship judgment with concrete reasons.'
    ;;
  *)
    echo "usage: $0 <bug|refactor|verify>" >&2
    exit 1
    ;;
esac

mkdir -p "$(dirname "$TASK_FILE")"
if [ ! -f "$TASK_FILE" ]; then
  printf '%s\n' "$DEFAULT_CONTENT" > "$TASK_FILE"
fi

if command -v code >/dev/null 2>&1; then
  code "$TASK_FILE"
elif command -v nvim >/dev/null 2>&1; then
  nvim "$TASK_FILE"
elif command -v vim >/dev/null 2>&1; then
  vim "$TASK_FILE"
elif command -v nano >/dev/null 2>&1; then
  nano "$TASK_FILE"
else
  open -a TextEdit "$TASK_FILE"
fi

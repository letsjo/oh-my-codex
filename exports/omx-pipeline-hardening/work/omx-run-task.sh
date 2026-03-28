#!/bin/bash
set -euo pipefail

MODE="${1:-bug}"
REPO="${2:-${OMX_WORKSPACE_ROOT:-$HOME/.openclaw/workspace}/ec_dev_tool_extension}"

case "$MODE" in
  bug)
    exec bash "$HOME/.openclaw/workspace/work/omx-bugfix-file-preset.sh" "$REPO" /tmp/omx-bugfix-task.txt
    ;;
  refactor)
    exec bash "$HOME/.openclaw/workspace/work/omx-refactor-file-preset.sh" "$REPO" /tmp/omx-refactor-task.txt
    ;;
  verify)
    exec bash "$HOME/.openclaw/workspace/work/omx-verify-file-preset.sh" "$REPO" /tmp/omx-verify-task.txt
    ;;
  *)
    echo "usage: $0 <bug|refactor|verify> [repo]" >&2
    exit 1
    ;;
esac

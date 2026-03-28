#!/bin/bash
set -euo pipefail

PANE="${1:-omx-team:0.0}"

echo "[omx-a-mode-mixed-prep] pane=$PANE"
echo

echo "== readiness =="
bash ${OMX_WORKSPACE_ROOT:-$HOME/.openclaw/workspace}/work/check-omx-team-readiness.sh "$PANE"
echo

echo "== next step =="
echo "If config_mode_guess is A-ish and claude is present, run:"
echo "  bash work/run-omx-a-mode-mixed-smoke.sh $PANE"
echo

echo "== follow-up =="
echo "  tmux capture-pane -t $PANE -p | tail -120"
echo

echo "Checklist: docs/checklists/omx-a-mode-mixed-smoke-checklist.md"

#!/usr/bin/env bash
set -euo pipefail

REPO=""
TEAM_NAME=""
REMOVE_CRONS=false

usage() {
  cat <<'EOF'
usage:
  bash work/omx-launch-recovery-cleanup.sh --repo <path> [--team-name <name>] [--remove-crons]
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo) REPO="$2"; shift 2 ;;
    --team-name) TEAM_NAME="$2"; shift 2 ;;
    --remove-crons) REMOVE_CRONS=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

[[ -n "$REPO" ]] || { echo "--repo required" >&2; exit 1; }
REPO="$(cd "$REPO" && pwd)"

if [[ -n "$TEAM_NAME" ]]; then
  echo "🧹 shutting down team: $TEAM_NAME"
  (cd "$REPO" && omx team shutdown "$TEAM_NAME" 2>/dev/null) || \
  (cd "$REPO" && omx team shutdown "$TEAM_NAME" --force 2>/dev/null) || true
fi

echo "🧹 removing stale team/worktree state"
if [[ -n "$TEAM_NAME" && -d "$REPO/.omx/team/$TEAM_NAME" ]]; then
  rm -rf "$REPO/.omx/team/$TEAM_NAME"
else
  rm -rf "$REPO/.omx/team"
fi
rm -rf "$REPO/.omx/state/teams"
(cd "$REPO" && git worktree prune >/dev/null 2>&1) || true

if [[ "$REMOVE_CRONS" == "true" ]]; then
  echo "🧹 removing OMX-related crons (best effort)"
  openclaw cron list 2>/dev/null | grep -E '(omx-monitor|omx-watchdog|pipeline-monitor|pipeline-supervisor)' | awk '{print $1}' | while read -r id; do
    [[ -n "$id" ]] || continue
    openclaw cron remove "$id" >/dev/null 2>&1 || true
  done
fi

echo "✅ launch-recovery cleanup complete"
echo "   repo: $REPO"

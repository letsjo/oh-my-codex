#!/usr/bin/env bash
set -euo pipefail

REPO=""
PIPELINE_ID=""
TMUX_SESSION=""
TEAM_OUTPUT_FILE=""
MODE="recover"
CLEANUP=false
MAX_PASSES="${OMX_TEAM_NAME_RECOVERY_MAX_PASSES:-4}"
PASS_SLEEP_SEC="${OMX_TEAM_NAME_RECOVERY_PASS_SLEEP_SEC:-1}"

usage() {
  cat <<'EOF'
usage:
  bash work/omx-team-name-recovery.sh --repo <path> [options]

options:
  --repo <path>             Target repo (required)
  --pipeline-id <id>        Optional pipeline id for reporting
  --tmux-session <name>     Optional launch tmux session name to inspect
  --team-output-file <path> Optional saved launch output file
  --mode <recover|cleanup>  recover = detect only, cleanup = detect + cleanup hints
  --cleanup                 Perform orphan cleanup when a team is detected
  -h, --help                Show help

env:
  OMX_TEAM_NAME_RECOVERY_MAX_PASSES      bounded rescan passes (default: 4)
  OMX_TEAM_NAME_RECOVERY_PASS_SLEEP_SEC  sleep between passes (default: 1)
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo) REPO="$2"; shift 2 ;;
    --pipeline-id) PIPELINE_ID="$2"; shift 2 ;;
    --tmux-session) TMUX_SESSION="$2"; shift 2 ;;
    --team-output-file) TEAM_OUTPUT_FILE="$2"; shift 2 ;;
    --mode) MODE="$2"; shift 2 ;;
    --cleanup) CLEANUP=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

[[ -n "$REPO" ]] || { echo "--repo required" >&2; exit 1; }
REPO="$(cd "$REPO" && pwd)"

python3 - "$REPO" "$PIPELINE_ID" "$TMUX_SESSION" "$TEAM_OUTPUT_FILE" "$MODE" "$MAX_PASSES" "$PASS_SLEEP_SEC" <<'PY'
import json
import re
import subprocess
import sys
import time
from pathlib import Path

repo = Path(sys.argv[1])
pipeline_id = sys.argv[2]
tmux_session = sys.argv[3]
team_output_file = sys.argv[4]
mode = sys.argv[5]
max_passes = max(1, int(float(sys.argv[6] or '1')))
pass_sleep_sec = max(0.0, float(sys.argv[7] or '0'))

patterns = [
    (re.compile(r'Team started:\s*([A-Za-z0-9][A-Za-z0-9-]*)'), 'launch_output_team_started'),
    (re.compile(r'\bleader_check:\s*omx\s+team\s+status\s+([A-Za-z0-9][A-Za-z0-9-]*)'), 'launch_output_leader_check'),
    (re.compile(r'\bteam=([A-Za-z0-9][A-Za-z0-9-]*)\b'), 'launch_output_team_eq'),
]


def valid_name(name: str) -> bool:
    if not name:
        return False
    if not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9-]{0,63}', name):
        return False
    if re.fullmatch(r'worker-\d+', name.lower()):
        return False
    return True


def source_rank(source: str) -> int:
    if source.startswith('tmux_capture:launch_output_team_started'):
        return 0
    if source.startswith('tmux_capture:launch_output_leader_check'):
        return 1
    if source.startswith('saved_output:launch_output_team_started'):
        return 2
    if source.startswith('saved_output:launch_output_leader_check'):
        return 3
    if source == 'omx_team_dir':
        return 4
    if source == 'git_worktree':
        return 5
    if source.startswith('state_json:teamName'):
        return 6
    if source.startswith('state_json:currentTeam'):
        return 7
    if source.startswith('state_json:team'):
        return 8
    if source.startswith('state_json:name'):
        return 9
    return 50


all_candidates = []
seen = set()
pass_summaries = []


def add(candidates, name, source, evidence, scan_pass):
    name = (name or '').strip()
    if not valid_name(name):
        return
    key = (name, source)
    if key in seen:
        return
    seen.add(key)
    candidate = {
        'name': name,
        'source': source,
        'evidence': evidence,
        'scanPass': scan_pass,
    }
    candidates.append(candidate)
    all_candidates.append(candidate)


for scan_pass in range(1, max_passes + 1):
    candidates = []

    def scan_text(text, source_prefix):
        for line in text.splitlines():
            stripped = line.strip()
            for pattern, suffix in patterns:
                m = pattern.search(stripped)
                if m:
                    add(candidates, m.group(1), f'{source_prefix}:{suffix}', stripped, scan_pass)

    if team_output_file:
        p = Path(team_output_file)
        if p.exists():
            try:
                scan_text(p.read_text(errors='ignore'), 'saved_output')
            except Exception:
                pass

    if tmux_session:
        try:
            out = subprocess.check_output(
                ['tmux', 'capture-pane', '-t', f'{tmux_session}:0', '-p', '-J', '-S', '-260'],
                stderr=subprocess.DEVNULL,
                text=True,
            )
            scan_text(out, 'tmux_capture')
        except Exception:
            pass

    omx_team_dir = repo / '.omx' / 'team'
    if omx_team_dir.exists():
        for child in sorted(omx_team_dir.iterdir()):
            if child.is_dir():
                add(candidates, child.name, 'omx_team_dir', str(child), scan_pass)

    state_root = repo / '.omx' / 'state'
    if state_root.exists():
        for p in state_root.rglob('*.json'):
            try:
                data = json.loads(p.read_text())
            except Exception:
                continue
            if not isinstance(data, dict):
                continue
            for key in ('teamName', 'currentTeam', 'team', 'name'):
                val = data.get(key)
                if isinstance(val, str) and val.strip():
                    add(candidates, val, f'state_json:{key}', str(p), scan_pass)

    try:
        wt = subprocess.check_output(['git', '-C', str(repo), 'worktree', 'list'], text=True, stderr=subprocess.DEVNULL)
        for line in wt.splitlines():
            m = re.search(r'\.omx/team/([^/]+)/worktrees/', line)
            if m:
                add(candidates, m.group(1), 'git_worktree', line.strip(), scan_pass)
    except Exception:
        pass

    candidates.sort(key=lambda c: (source_rank(c['source']), c['scanPass'], c['name']))
    pass_summaries.append({
        'scanPass': scan_pass,
        'candidateCount': len(candidates),
        'topSource': candidates[0]['source'] if candidates else None,
    })

    if candidates:
        print(json.dumps({
            'ok': True,
            'best': candidates[0],
            'candidates': all_candidates,
            'repo': str(repo),
            'pipelineId': pipeline_id or None,
            'mode': mode,
            'passesTried': scan_pass,
            'passSummaries': pass_summaries,
        }, ensure_ascii=False))
        raise SystemExit(0)

    if scan_pass < max_passes and pass_sleep_sec > 0:
        time.sleep(pass_sleep_sec)

print(json.dumps({
    'ok': False,
    'best': None,
    'candidates': all_candidates,
    'repo': str(repo),
    'pipelineId': pipeline_id or None,
    'mode': mode,
    'passesTried': max_passes,
    'passSummaries': pass_summaries,
}, ensure_ascii=False))
PY

if [[ "$CLEANUP" == "true" ]]; then
  :
fi

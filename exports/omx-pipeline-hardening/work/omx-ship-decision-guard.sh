#!/bin/bash
set -euo pipefail

ACTION="${1:-help}"
if [ $# -gt 0 ]; then
  shift
fi

REVIEW_FILE=""
KIND=""
DECISION=""
EVIDENCE=""
SOURCE=""

usage() {
  cat <<'EOF'
usage:
  omx-ship-decision-guard.sh init --review-file <path>
  omx-ship-decision-guard.sh mark --review-file <path> --kind <commit|push> --decision <pending|accepted|rejected> [--evidence <text>]
  omx-ship-decision-guard.sh recommend --review-file <path> --kind <commit|push> --decision <pending|accepted|rejected> [--evidence <text>] [--source <text>]
  omx-ship-decision-guard.sh summary --review-file <path>

notes:
  - init creates or refreshes a ship-decision review file with commit/push decisions defaulting to pending.
  - recommend stores auto-prefill guidance without changing the explicit operator decision.
  - ready=true only when both commitDecision and pushDecision are explicitly decided (accepted or rejected).
  - use this after technical review so commit/push remains an explicit operator decision.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --review-file)
      REVIEW_FILE="${2:-}"
      shift 2
      ;;
    --kind)
      KIND="${2:-}"
      shift 2
      ;;
    --decision)
      DECISION="${2:-}"
      shift 2
      ;;
    --evidence)
      EVIDENCE="${2:-}"
      shift 2
      ;;
    --source)
      SOURCE="${2:-}"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "unknown argument: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

case "$ACTION" in
  init)
    if [ -z "$REVIEW_FILE" ]; then
      echo "init requires --review-file" >&2
      exit 1
    fi
    python3 - "$REVIEW_FILE" <<'PY'
import json
import pathlib
import sys

review_file = pathlib.Path(sys.argv[1])
review_file.parent.mkdir(parents=True, exist_ok=True)
existing = {}
if review_file.exists():
    try:
        existing = json.loads(review_file.read_text())
    except Exception:
        existing = {}

def sync_review_run(review_path, summary):
    name = review_path.name
    if not name.endswith('-ship-decision.json'):
        return
    review_run = review_path.with_name(name.replace('-ship-decision.json', '-review-run.json'))
    if not review_run.exists():
        return
    try:
        payload = json.loads(review_run.read_text())
    except Exception:
        payload = {}
    objective_final_ready = payload.get('objectiveFinalReady')
    if objective_final_ready is None:
        objective_guard = payload.get('objectiveGuard') if isinstance(payload.get('objectiveGuard'), dict) else {}
        objective_final_ready = objective_guard.get('finalReady', True)
    final_ready = bool(objective_final_ready) and bool(summary.get('ready'))
    payload.update({
        'shipDecisionReviewFile': str(review_path),
        'shipDecisionGuard': summary,
        'shipDecisionReady': bool(summary.get('ready')),
        'finalReady': final_ready,
    })
    review_run.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + '\n')

def normalize_decision(node):
    if not isinstance(node, dict):
        node = {}
    status = node.get('status')
    if status not in {'pending', 'accepted', 'rejected'}:
        status = 'pending'
    return {
        'status': status,
        'evidence': node.get('evidence'),
        'lastUpdatedAt': node.get('lastUpdatedAt'),
    }

def normalize_recommendation(node):
    if not isinstance(node, dict):
        node = {}
    decision = node.get('decision')
    if decision not in {'pending', 'accepted', 'rejected'}:
        decision = 'pending'
    return {
        'decision': decision,
        'evidence': node.get('evidence'),
        'source': node.get('source'),
        'lastUpdatedAt': node.get('lastUpdatedAt'),
    }

payload = {
    'required': True,
    'commitDecision': normalize_decision(existing.get('commitDecision')),
    'pushDecision': normalize_decision(existing.get('pushDecision')),
    'commitRecommendation': normalize_recommendation(existing.get('commitRecommendation')),
    'pushRecommendation': normalize_recommendation(existing.get('pushRecommendation')),
}
payload['ready'] = payload['commitDecision']['status'] != 'pending' and payload['pushDecision']['status'] != 'pending'
review_file.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + '\n')
sync_review_run(review_file, payload)
print(json.dumps(payload, ensure_ascii=False, indent=2))
PY
    ;;
  mark)
    if [ -z "$REVIEW_FILE" ] || [ -z "$KIND" ] || [ -z "$DECISION" ]; then
      echo "mark requires --review-file --kind --decision" >&2
      exit 1
    fi
    python3 - "$REVIEW_FILE" "$KIND" "$DECISION" "$EVIDENCE" <<'PY'
import datetime
import json
import pathlib
import sys

review_file, kind, decision, evidence = sys.argv[1:5]
if kind not in {'commit', 'push'}:
    raise SystemExit(f'unsupported kind: {kind}')
if decision not in {'pending', 'accepted', 'rejected'}:
    raise SystemExit(f'unsupported decision: {decision}')
path = pathlib.Path(review_file)
if not path.exists():
    raise SystemExit(f'review file not found: {path}')
payload = json.loads(path.read_text())
field = 'commitDecision' if kind == 'commit' else 'pushDecision'
current = payload.get(field) if isinstance(payload.get(field), dict) else {}
current['status'] = decision
current['evidence'] = evidence or None
current['lastUpdatedAt'] = datetime.datetime.now(datetime.timezone.utc).astimezone().isoformat(timespec='seconds')
payload[field] = current
payload['required'] = True
payload['ready'] = (payload.get('commitDecision') or {}).get('status') != 'pending' and (payload.get('pushDecision') or {}).get('status') != 'pending'
path.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + '\n')
name = path.name
if name.endswith('-ship-decision.json'):
    review_run = path.with_name(name.replace('-ship-decision.json', '-review-run.json'))
    if review_run.exists():
        try:
            review_payload = json.loads(review_run.read_text())
        except Exception:
            review_payload = {}
        objective_final_ready = review_payload.get('objectiveFinalReady')
        if objective_final_ready is None:
            objective_guard = review_payload.get('objectiveGuard') if isinstance(review_payload.get('objectiveGuard'), dict) else {}
            objective_final_ready = objective_guard.get('finalReady', True)
        review_payload.update({
            'shipDecisionReviewFile': str(path),
            'shipDecisionGuard': payload,
            'shipDecisionReady': bool(payload.get('ready')),
            'finalReady': bool(objective_final_ready) and bool(payload.get('ready')),
        })
        review_run.write_text(json.dumps(review_payload, ensure_ascii=False, indent=2) + '\n')
print(json.dumps(payload, ensure_ascii=False, indent=2))
PY
    ;;
  recommend)
    if [ -z "$REVIEW_FILE" ] || [ -z "$KIND" ] || [ -z "$DECISION" ]; then
      echo "recommend requires --review-file --kind --decision" >&2
      exit 1
    fi
    python3 - "$REVIEW_FILE" "$KIND" "$DECISION" "$EVIDENCE" "$SOURCE" <<'PY'
import datetime
import json
import pathlib
import sys

review_file, kind, decision, evidence, source = sys.argv[1:6]
if kind not in {'commit', 'push'}:
    raise SystemExit(f'unsupported kind: {kind}')
if decision not in {'pending', 'accepted', 'rejected'}:
    raise SystemExit(f'unsupported decision: {decision}')
path = pathlib.Path(review_file)
if not path.exists():
    raise SystemExit(f'review file not found: {path}')
payload = json.loads(path.read_text())
field = 'commitRecommendation' if kind == 'commit' else 'pushRecommendation'
current = payload.get(field) if isinstance(payload.get(field), dict) else {}
current['decision'] = decision
current['evidence'] = evidence or None
current['source'] = source or None
current['lastUpdatedAt'] = datetime.datetime.now(datetime.timezone.utc).astimezone().isoformat(timespec='seconds')
payload[field] = current
payload['required'] = True
payload['ready'] = (payload.get('commitDecision') or {}).get('status') != 'pending' and (payload.get('pushDecision') or {}).get('status') != 'pending'
path.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + '\n')
name = path.name
if name.endswith('-ship-decision.json'):
    review_run = path.with_name(name.replace('-ship-decision.json', '-review-run.json'))
    if review_run.exists():
        try:
            review_payload = json.loads(review_run.read_text())
        except Exception:
            review_payload = {}
        objective_final_ready = review_payload.get('objectiveFinalReady')
        if objective_final_ready is None:
            objective_guard = review_payload.get('objectiveGuard') if isinstance(review_payload.get('objectiveGuard'), dict) else {}
            objective_final_ready = objective_guard.get('finalReady', True)
        review_payload.update({
            'shipDecisionReviewFile': str(path),
            'shipDecisionGuard': payload,
            'shipDecisionReady': bool(payload.get('ready')),
            'finalReady': bool(objective_final_ready) and bool(payload.get('ready')),
        })
        review_run.write_text(json.dumps(review_payload, ensure_ascii=False, indent=2) + '\n')
print(json.dumps(payload, ensure_ascii=False, indent=2))
PY
    ;;
  summary)
    if [ -z "$REVIEW_FILE" ]; then
      echo "summary requires --review-file" >&2
      exit 1
    fi
    python3 - "$REVIEW_FILE" <<'PY'
import json
import pathlib
import sys
path = pathlib.Path(sys.argv[1])
if not path.exists():
    raise SystemExit(f'review file not found: {path}')
payload = json.loads(path.read_text())
result = {
    'required': bool(payload.get('required', True)),
    'reviewFile': str(path),
    'commitDecision': payload.get('commitDecision') or {'status': 'pending', 'evidence': None, 'lastUpdatedAt': None},
    'pushDecision': payload.get('pushDecision') or {'status': 'pending', 'evidence': None, 'lastUpdatedAt': None},
    'commitRecommendation': payload.get('commitRecommendation') or {'decision': 'pending', 'evidence': None, 'source': None, 'lastUpdatedAt': None},
    'pushRecommendation': payload.get('pushRecommendation') or {'decision': 'pending', 'evidence': None, 'source': None, 'lastUpdatedAt': None},
    'ready': bool(payload.get('ready')),
}
print(json.dumps(result, ensure_ascii=False, indent=2))
PY
    ;;
  help|--help|-h)
    usage
    ;;
  *)
    echo "unsupported action: $ACTION" >&2
    usage >&2
    exit 1
    ;;
esac

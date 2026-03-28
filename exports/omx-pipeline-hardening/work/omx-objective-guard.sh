#!/bin/bash
set -euo pipefail

ACTION="${1:-help}"
if [ $# -gt 0 ]; then
  shift
fi

OBJECTIVE_FILE=""
STATE_FILE=""
REVIEW_FILE=""
ID=""
STATUS_VALUE=""
EVIDENCE=""

usage() {
  cat <<'EOF'
usage:
  omx-objective-guard.sh extract --file <objective-file>
  omx-objective-guard.sh init --review-file <path> (--state-file <path> | --file <objective-file>)
  omx-objective-guard.sh mark --review-file <path> --id <objective-id> --status <pending|done|not-done> [--evidence <text>]
  omx-objective-guard.sh summary --review-file <path>

notes:
  - extract parses markdown/json objective sources into normalized objective items.
  - nested bullets under a parent bullet ending with `one of:` / `one of these:` are treated as alternative-group objectives.
  - init creates or refreshes an objective review file while preserving prior statuses when ids/text match.
  - summary returns JSON including finalReady=false until all required objectives are satisfied.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --file)
      OBJECTIVE_FILE="${2:-}"
      shift 2
      ;;
    --state-file)
      STATE_FILE="${2:-}"
      shift 2
      ;;
    --review-file)
      REVIEW_FILE="${2:-}"
      shift 2
      ;;
    --id)
      ID="${2:-}"
      shift 2
      ;;
    --status)
      STATUS_VALUE="${2:-}"
      shift 2
      ;;
    --evidence)
      EVIDENCE="${2:-}"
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
  extract)
    if [ -z "$OBJECTIVE_FILE" ]; then
      echo "extract requires --file" >&2
      exit 1
    fi
    ;;
  init)
    if [ -z "$REVIEW_FILE" ]; then
      echo "init requires --review-file" >&2
      exit 1
    fi
    ;;
  mark)
    if [ -z "$REVIEW_FILE" ] || [ -z "$ID" ] || [ -z "$STATUS_VALUE" ]; then
      echo "mark requires --review-file --id --status" >&2
      exit 1
    fi
    ;;
  summary)
    if [ -z "$REVIEW_FILE" ]; then
      echo "summary requires --review-file" >&2
      exit 1
    fi
    ;;
  help|--help|-h)
    usage
    exit 0
    ;;
  *)
    echo "unsupported action: $ACTION" >&2
    usage >&2
    exit 1
    ;;
esac

python3 - "$ACTION" "$OBJECTIVE_FILE" "$STATE_FILE" "$REVIEW_FILE" "$ID" "$STATUS_VALUE" "$EVIDENCE" <<'PY'
from __future__ import annotations
import datetime
import json
import pathlib
import re
import sys
from collections import defaultdict
from typing import Any

ACTION, OBJECTIVE_FILE, STATE_FILE, REVIEW_FILE, OBJECTIVE_ID, STATUS_VALUE, EVIDENCE = sys.argv[1:8]
VALID_STATUSES = {"pending", "done", "not-done"}
RELEVANT_SECTIONS = ("objective", "objectives", "goal", "goals", "done when", "success criteria", "acceptance")
ALTERNATIVE_MARKERS = ("one of:", "one of these:", "choose one:", "either:")


def expand_indent(raw: str) -> int:
    return len(raw.replace("\t", "  "))


def is_alternative_parent(text: str) -> bool:
    lowered = text.strip().lower()
    return any(lowered.endswith(marker) for marker in ALTERNATIVE_MARKERS)


def parse_markdown_objectives(path: pathlib.Path) -> dict[str, Any]:
    heading_re = re.compile(r'^(#{1,6})\s+(.*\S)\s*$')
    bullet_re = re.compile(r'^(\s*)(?:[-*+]\s+|\d+[.)]\s+)(.+\S)\s*$')
    checkbox_re = re.compile(r'^(\s*)[-*+]\s+\[(?: |x|X)\]\s+(.+\S)\s*$')

    text = path.read_text()
    scoped_items: list[dict[str, Any]] = []
    fallback_items: list[dict[str, Any]] = []
    relevant_heading: str | None = None
    active_alt_indent: int | None = None
    active_alt_group: str | None = None
    alt_counter = 0

    for line_no, raw_line in enumerate(text.splitlines(), start=1):
        line = raw_line.rstrip("\n")
        heading_match = heading_re.match(line)
        if heading_match:
            heading_text = heading_match.group(2).strip().lower()
            relevant_heading = heading_text if any(token in heading_text for token in RELEVANT_SECTIONS) else None
            active_alt_indent = None
            active_alt_group = None
            continue

        match = checkbox_re.match(line) or bullet_re.match(line)
        if not match:
            continue

        indent = expand_indent(match.group(1))
        item_text = match.group(2).strip()
        if active_alt_group is not None and active_alt_indent is not None and indent <= active_alt_indent:
            active_alt_group = None
            active_alt_indent = None

        target = scoped_items if relevant_heading else fallback_items
        entry: dict[str, Any] = {
            "text": item_text,
            "sourceLine": line_no,
            "section": relevant_heading or "fallback",
        }
        if active_alt_group is not None and active_alt_indent is not None and indent > active_alt_indent:
            entry["alternativeGroup"] = active_alt_group
        target.append(entry)

        if is_alternative_parent(item_text):
            alt_counter += 1
            active_alt_group = f"alt-{alt_counter}"
            active_alt_indent = indent

    items = scoped_items or fallback_items
    normalized: list[dict[str, Any]] = []
    seen: set[tuple[str, str | None]] = set()
    for raw in items:
        text_key = str(raw.get("text") or "").strip().lower()
        alt_key = raw.get("alternativeGroup")
        key = (text_key, alt_key)
        if not text_key or key in seen:
            continue
        seen.add(key)
        entry = {
            "id": f"obj-{len(normalized)+1}",
            "text": str(raw.get("text") or "").strip(),
            "sourceLine": raw.get("sourceLine"),
            "section": raw.get("section") or "markdown",
        }
        if raw.get("alternativeGroup"):
            entry["alternativeGroup"] = raw.get("alternativeGroup")
        normalized.append(entry)

    return {
        "sourceFile": str(path.resolve()),
        "items": normalized,
        "total": len(normalized),
        "required": bool(normalized),
    }


def parse_json_objectives(path: pathlib.Path) -> dict[str, Any]:
    try:
        payload = json.loads(path.read_text())
    except Exception as exc:
        raise SystemExit(f"failed to parse json objective file: {exc}")

    if isinstance(payload, list):
        raw_items = payload
    elif isinstance(payload, dict):
        raw_items = payload.get("items") or payload.get("objectives") or []
    else:
        raw_items = []

    normalized: list[dict[str, Any]] = []
    for raw in raw_items:
        if isinstance(raw, dict):
            item_text = str(raw.get("text") or raw.get("objective") or "").strip()
            source_line = raw.get("sourceLine")
            section = raw.get("section") or "json"
            alt_group = raw.get("alternativeGroup")
        else:
            item_text = str(raw).strip()
            source_line = None
            section = "json"
            alt_group = None
        if not item_text:
            continue
        entry = {
            "id": f"obj-{len(normalized)+1}",
            "text": item_text,
            "sourceLine": source_line,
            "section": section,
        }
        if alt_group:
            entry["alternativeGroup"] = alt_group
        normalized.append(entry)

    return {
        "sourceFile": str(path.resolve()),
        "items": normalized,
        "total": len(normalized),
        "required": bool(normalized),
    }


def extract_objectives(path_text: str) -> dict[str, Any]:
    path = pathlib.Path(path_text).expanduser().resolve()
    if not path.exists():
        raise SystemExit(f"objective file not found: {path}")
    if path.suffix.lower() == ".json":
        return parse_json_objectives(path)
    return parse_markdown_objectives(path)


def build_summary(payload: dict[str, Any], review_path: pathlib.Path | None = None) -> dict[str, Any]:
    items = payload.get("items") or []
    counts = {
        "total": len(items),
        "done": sum(1 for item in items if item.get("status") == "done"),
        "pending": sum(1 for item in items if item.get("status") == "pending"),
        "notDone": sum(1 for item in items if item.get("status") == "not-done"),
    }

    groups: dict[str, list[dict[str, Any]]] = defaultdict(list)
    for item in items:
        alt_group = item.get("alternativeGroup")
        if alt_group:
            groups[str(alt_group)].append(item)

    alternative_groups = []
    non_group_items = []
    for item in items:
        if not item.get("alternativeGroup"):
            non_group_items.append(item)

    non_group_ready = all(item.get("status") == "done" for item in non_group_items)
    groups_ready = True
    for group_id, group_items in groups.items():
        done = sum(1 for item in group_items if item.get("status") == "done")
        pending = sum(1 for item in group_items if item.get("status") == "pending")
        not_done = sum(1 for item in group_items if item.get("status") == "not-done")
        satisfied = done >= 1
        groups_ready = groups_ready and satisfied
        alternative_groups.append({
            "id": group_id,
            "total": len(group_items),
            "done": done,
            "pending": pending,
            "notDone": not_done,
            "satisfied": satisfied,
            "items": [
                {
                    "id": item.get("id"),
                    "text": item.get("text"),
                    "status": item.get("status"),
                }
                for item in group_items
            ],
        })

    final_ready = (non_group_ready and groups_ready) if items else True
    summary = {
        "required": bool(payload.get("required")),
        "sourceFile": payload.get("sourceFile"),
        "reviewFile": str(review_path) if review_path else payload.get("reviewFile"),
        "counts": counts,
        "alternativeGroups": alternative_groups,
        "finalReady": final_ready,
    }
    return summary


def sync_review_run(review_path: pathlib.Path, payload: dict[str, Any]) -> None:
    name = review_path.name
    if not name.endswith("-objective-review.json"):
        return
    review_run = review_path.with_name(name.replace("-objective-review.json", "-review-run.json"))
    if not review_run.exists():
        return
    try:
        review_payload = json.loads(review_run.read_text())
    except Exception:
        review_payload = {}
    summary = build_summary(payload, review_path)
    ship_ready = review_payload.get("shipDecisionReady")
    if ship_ready is None:
        ship_guard = review_payload.get("shipDecisionGuard") if isinstance(review_payload.get("shipDecisionGuard"), dict) else {}
        ship_ready = ship_guard.get("ready", False)
    review_payload.update({
        "objectiveReviewFile": str(review_path),
        "objectiveGuard": summary,
        "objectiveFinalReady": bool(summary.get("finalReady")),
        "finalReady": bool(summary.get("finalReady")) and bool(ship_ready),
    })
    review_run.write_text(json.dumps(review_payload, ensure_ascii=False, indent=2) + "\n")


def load_source_payload(state_file: str, objective_file: str) -> dict[str, Any]:
    if state_file:
        state_path = pathlib.Path(state_file)
        if state_path.exists():
            try:
                state_payload = json.loads(state_path.read_text())
            except Exception:
                state_payload = {}
            items = state_payload.get("objectiveItems")
            if isinstance(items, list):
                normalized = []
                for raw in items:
                    if not isinstance(raw, dict):
                        continue
                    entry = {
                        "id": raw.get("id") or f"obj-{len(normalized)+1}",
                        "text": raw.get("text"),
                        "sourceLine": raw.get("sourceLine"),
                        "section": raw.get("section") or "state",
                    }
                    if raw.get("alternativeGroup"):
                        entry["alternativeGroup"] = raw.get("alternativeGroup")
                    normalized.append(entry)
                return {
                    "sourceFile": state_payload.get("objectiveSourceFile"),
                    "items": normalized,
                    "required": bool(normalized),
                }
    if objective_file:
        return extract_objectives(objective_file)
    return {"sourceFile": None, "items": [], "required": False}


def init_review(review_file: str, state_file: str, objective_file: str) -> dict[str, Any]:
    review_path = pathlib.Path(review_file)
    review_path.parent.mkdir(parents=True, exist_ok=True)
    source_payload = load_source_payload(state_file, objective_file)

    existing = {}
    if review_path.exists():
        try:
            existing = json.loads(review_path.read_text())
        except Exception:
            existing = {}

    previous_items = {}
    for item in existing.get("items", []) if isinstance(existing.get("items"), list) else []:
        key = item.get("id") or item.get("text")
        if key:
            previous_items[str(key)] = item

    items = []
    for index, item in enumerate(source_payload.get("items") or [], start=1):
        item_id = item.get("id") or f"obj-{index}"
        prev = previous_items.get(str(item_id)) or previous_items.get(str(item.get("text"))) or {}
        status = prev.get("status") if prev.get("status") in VALID_STATUSES else "pending"
        entry = {
            "id": item_id,
            "text": item.get("text"),
            "status": status,
            "evidence": prev.get("evidence"),
            "sourceLine": item.get("sourceLine"),
            "section": item.get("section"),
            "lastUpdatedAt": prev.get("lastUpdatedAt"),
        }
        if item.get("alternativeGroup"):
            entry["alternativeGroup"] = item.get("alternativeGroup")
        items.append(entry)

    payload = {
        "sourceFile": source_payload.get("sourceFile"),
        "required": bool(source_payload.get("required")),
        "items": items,
    }
    payload.update(build_summary(payload, review_path))
    review_path.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + "\n")
    sync_review_run(review_path, payload)
    return payload


def mark_review(review_file: str, objective_id: str, status_value: str, evidence: str) -> dict[str, Any]:
    if status_value not in VALID_STATUSES:
        raise SystemExit(f"unsupported status: {status_value}")
    review_path = pathlib.Path(review_file)
    if not review_path.exists():
        raise SystemExit(f"review file not found: {review_path}")
    payload = json.loads(review_path.read_text())
    items = payload.get("items") or []
    matched = False
    now_iso = datetime.datetime.now(datetime.timezone.utc).astimezone().isoformat(timespec="seconds")
    for item in items:
        if item.get("id") == objective_id:
            item["status"] = status_value
            item["evidence"] = evidence or None
            item["lastUpdatedAt"] = now_iso
            matched = True
            break
    if not matched:
        raise SystemExit(f"objective id not found: {objective_id}")
    payload["items"] = items
    payload.update(build_summary(payload, review_path))
    review_path.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + "\n")
    sync_review_run(review_path, payload)
    return payload


def summary_review(review_file: str) -> dict[str, Any]:
    review_path = pathlib.Path(review_file)
    if not review_path.exists():
        raise SystemExit(f"review file not found: {review_path}")
    payload = json.loads(review_path.read_text())
    return build_summary(payload, review_path)


if ACTION == "extract":
    print(json.dumps(extract_objectives(OBJECTIVE_FILE), ensure_ascii=False, indent=2))
elif ACTION == "init":
    print(json.dumps(init_review(REVIEW_FILE, STATE_FILE, OBJECTIVE_FILE), ensure_ascii=False, indent=2))
elif ACTION == "mark":
    print(json.dumps(mark_review(REVIEW_FILE, OBJECTIVE_ID, STATUS_VALUE, EVIDENCE), ensure_ascii=False, indent=2))
elif ACTION == "summary":
    print(json.dumps(summary_review(REVIEW_FILE), ensure_ascii=False, indent=2))
else:
    raise SystemExit(f"unsupported action: {ACTION}")
PY

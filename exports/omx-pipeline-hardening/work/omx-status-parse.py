#!/usr/bin/env python3
"""Shared OMX status/reason-code normalization helpers."""
from __future__ import annotations

import argparse
import json
import re
import sys
from typing import Any, Iterable

CANONICAL_REASON_CODES = [
    "leader_pane_missing",
    "leader_pane_unresolved",
    "leader_shell_idle",
    "repeated_deferred_leader_nudge",
    "worker_dead",
    "worker_non_reporting_persistent",
    "review_not_started",
    "review_stuck",
    "review_stale_lock",
    "parse_error",
    "epoch_mismatch",
    "state_transition_rejected",
    "not_found_ambiguous",
]

REASON_CODE_ALIASES = {
    "dead_workers": "worker_dead",
    "leader_pane_shell_idle": "leader_shell_idle",
    "leader_shell_idle": "leader_shell_idle",
    "team_missing_no_progress": "not_found_ambiguous",
    "watchdog_leader_pane_missing_recovery": "leader_pane_missing",
}

NOT_FOUND_PATTERNS = (
    re.compile(r"\bnot found\b", re.IGNORECASE),
    re.compile(r"\bno team\b", re.IGNORECASE),
    re.compile(r"\bdoes not exist\b", re.IGNORECASE),
    re.compile(r"\bteam .*missing\b", re.IGNORECASE),
)

TASKS_RE = re.compile(
    r"tasks:\s+total=(?P<total>\d+)\s+pending=(?P<pending>\d+)\s+blocked=(?P<blocked>\d+)\s+in_progress=(?P<in_progress>\d+)\s+completed=(?P<completed>\d+)\s+failed=(?P<failed>\d+)",
    re.IGNORECASE,
)
WORKERS_RE = re.compile(
    r"workers:\s+total=(?P<total>\d+)\s+dead=(?P<dead>\d+)\s+non_reporting=(?P<non_reporting>\d+)",
    re.IGNORECASE,
)
WORKER_PANE_RE = re.compile(r"(worker-\d+)=(%\d+)")
LEADER_PANE_RE = re.compile(r"(?:leader_pane_id|leader_pane|leader)=(%\d+)")
STAFFING_ROLE_RE = re.compile(r"([a-zA-Z0-9_-]+)\s+x\d+")


def canonical_reason(reason: str | None) -> str | None:
    if reason is None:
        return None
    value = str(reason).strip()
    if not value:
        return None
    return REASON_CODE_ALIASES.get(value, value)


def walk(obj: Any) -> Iterable[Any]:
    yield obj
    if isinstance(obj, dict):
        for value in obj.values():
            yield from walk(value)
    elif isinstance(obj, list):
        for value in obj:
            yield from walk(value)


def find_first(obj: Any, keys: set[str]) -> Any:
    lowered = {key.lower() for key in keys}
    for node in walk(obj):
        if isinstance(node, dict):
            for key, value in node.items():
                if str(key).lower() in lowered:
                    return value
    return None


def to_int(value: Any, default: int = 0) -> int:
    if value is None:
        return default
    if isinstance(value, bool):
        return int(value)
    if isinstance(value, (int, float)):
        return int(value)
    text = str(value).strip()
    digits = "".join(ch for ch in text if ch.isdigit() or ch == "-")
    if digits in {"", "-"}:
        return default
    try:
        return int(digits)
    except ValueError:
        return default


def direct_get(obj: Any, keys: set[str]) -> Any:
    if not isinstance(obj, dict):
        return None
    lowered = {str(key).lower(): value for key, value in obj.items()}
    for key in keys:
        value = lowered.get(str(key).lower())
        if value is not None:
            return value
    return None


def has_direct_key(obj: Any, keys: set[str]) -> bool:
    if not isinstance(obj, dict):
        return False
    lowered = {str(key).lower() for key in obj.keys()}
    return any(str(key).lower() in lowered for key in keys)


def direct_dict(obj: Any, keys: set[str]) -> dict[str, Any]:
    value = direct_get(obj, keys)
    return value if isinstance(value, dict) else {}


def find_int(obj: Any, keys: set[str], default: int = 0) -> int:
    return to_int(find_first(obj, keys), default)


def find_int_in_nodes(nodes: Iterable[Any], keys: set[str], default: int = 0) -> int:
    for node in nodes:
        value = direct_get(node, keys)
        if value is not None:
            return to_int(value, default)
    return default


def normalize_roles(text: str) -> list[str]:
    staffing_match = re.search(r"staffing_plan:\s*(.+)", text)
    if staffing_match:
        parts = [part.strip() for part in staffing_match.group(1).split(";") if part.strip()]
        roles = []
        for part in parts:
            match = STAFFING_ROLE_RE.match(part)
            if match:
                roles.append(match.group(1))
        if roles:
            return roles
    roles = []
    for match in re.finditer(
        r"(quality-reviewer|test-engineer|executor|analyst|architect|debugger|verifier|researcher|security-reviewer|style-reviewer)",
        text,
    ):
        roles.append(match.group(1))
    return roles


def finalize_payload(payload: dict[str, Any]) -> dict[str, Any]:
    pending = int(payload.get("pending") or 0)
    in_progress = int(payload.get("in_progress") or 0)
    completed = int(payload.get("completed") or 0)
    failed = int(payload.get("failed") or 0)
    total = int(payload.get("total") or 0)
    dead_workers = int(payload.get("dead_workers") or 0)
    non_reporting_workers = int(payload.get("non_reporting_workers") or 0)
    worker_panes = list(payload.get("worker_panes") or [])
    worker_pane_ids = {
        str(item.get("name")): str(item.get("pane")).strip()
        for item in worker_panes
        if isinstance(item, dict) and str(item.get("name", "")).strip() and str(item.get("pane", "")).strip()
    }
    leader_pane_id = payload.get("leader_pane_id")
    has_work_remaining = pending > 0 or in_progress > 0
    leader_pane_unresolved = bool(payload.get("leader_panes_seen")) and not leader_pane_id and has_work_remaining

    reasons: list[str] = []
    if dead_workers > 0 and has_work_remaining:
        reasons.append("worker_dead")
    if non_reporting_workers > 0 and has_work_remaining:
        reasons.append("worker_non_reporting_persistent")
    if leader_pane_unresolved:
        reasons.append("leader_pane_unresolved")

    raw_status = str(payload.get("raw_status") or "").strip().lower()
    normalized_status = "unknown"
    if raw_status in {"missing", "not_found", "notfound", "absent"}:
        normalized_status = "not_found"
    elif failed > 0:
        normalized_status = "failed"
    elif in_progress > 0 or (pending > 0 and completed > 0):
        normalized_status = "in_progress"
    elif pending > 0 and completed == 0:
        normalized_status = "pending"
    elif pending == 0 and (total > 0 or completed > 0):
        normalized_status = "completed"
    elif raw_status in {"completed", "complete", "done", "succeeded"}:
        normalized_status = "completed"
    elif raw_status in {"running", "progressing", "active"}:
        normalized_status = "in_progress" if has_work_remaining or completed > 0 else "pending"
    elif raw_status in {"failed", "error"}:
        normalized_status = "failed"

    if normalized_status == "not_found":
        reasons = ["not_found_ambiguous", *[reason for reason in reasons if reason != "not_found_ambiguous"]]

    progress_pct = round(completed / total * 100) if total > 0 else 0
    return {
        "ok": normalized_status not in {"parse_error", "unknown"},
        "format": payload.get("format") or "unknown",
        "status": normalized_status,
        "primary_reason": reasons[0] if reasons else None,
        "reason_codes": reasons,
        "raw_status": raw_status,
        "phase": payload.get("phase") or "",
        "total": total,
        "pending": pending,
        "in_progress": in_progress,
        "completed": completed,
        "failed": failed,
        "dead_workers": dead_workers,
        "non_reporting_workers": non_reporting_workers,
        "progress_pct": progress_pct,
        "leader_pane_id": leader_pane_id,
        "leader_pane_unresolved": leader_pane_unresolved,
        "worker_panes": worker_panes,
        "worker_pane_ids": worker_pane_ids,
        "counts": {
            "total": total,
            "pending": pending,
            "in_progress": in_progress,
            "completed": completed,
            "failed": failed,
        },
        "workers": {
            "dead": dead_workers,
            "non_reporting": non_reporting_workers,
        },
        "panes": {
            "leader_pane_id": leader_pane_id,
            "leader_pane_unresolved": leader_pane_unresolved,
            "worker_panes": worker_panes,
            "worker_pane_ids": worker_pane_ids,
        },
    }


def parse_json_payload(data: dict[str, Any]) -> dict[str, Any]:
    summary = direct_dict(data, {"summary"})
    panes = direct_dict(data, {"panes"})
    panes_present = has_direct_key(data, {"panes"})
    leader_pane_id = str(direct_get(panes, {"leader_pane_id", "leader_pane", "leader"}) or "").strip() or None
    worker_panes_payload = direct_get(panes, {"worker_panes"})
    worker_panes: list[dict[str, str]] = []
    if isinstance(worker_panes_payload, dict):
        for name, pane in worker_panes_payload.items():
            pane_id = str(pane).strip()
            if pane_id:
                worker_panes.append({"name": str(name), "pane": pane_id})
    elif isinstance(worker_panes_payload, list):
        for item in worker_panes_payload:
            if not isinstance(item, dict):
                continue
            name = str(item.get("name") or "").strip()
            pane_id = str(item.get("pane") or item.get("pane_id") or "").strip()
            if name and pane_id:
                worker_panes.append({"name": name, "pane": pane_id, **({"role": str(item.get("role"))} if item.get("role") else {})})
    task_nodes = [
        direct_dict(summary, {"tasks"}),
        direct_dict(summary, {"counts"}),
        summary,
        direct_dict(data, {"tasks"}),
        direct_dict(data, {"counts"}),
        data,
    ]
    worker_nodes = [
        direct_dict(summary, {"workers"}),
        direct_dict(data, {"workers"}),
        data,
    ]
    leader_metadata_present = has_direct_key(
        panes,
        {"leader_pane_id", "leader_pane", "leader", "leader_pane_missing", "leader_pane_unresolved"},
    )
    payload = {
        "format": "json",
        "raw_status": direct_get(data, {"status"}) or direct_get(summary, {"status"}) or "",
        "phase": direct_get(data, {"phase"}) or direct_get(summary, {"phase"}) or "",
        "total": find_int_in_nodes(task_nodes, {"total"}, 0),
        "pending": find_int_in_nodes(task_nodes, {"pending"}, 0),
        "in_progress": find_int_in_nodes(task_nodes, {"in_progress", "inprogress", "inProgress"}, 0),
        "completed": find_int_in_nodes(task_nodes, {"completed"}, 0),
        "failed": find_int_in_nodes(task_nodes, {"failed"}, 0),
        "dead_workers": find_int_in_nodes(worker_nodes, {"dead", "dead_workers", "deadWorkers"}, 0),
        "non_reporting_workers": find_int_in_nodes(worker_nodes, {"non_reporting", "nonReporting", "non_reporting_workers"}, 0),
        "leader_pane_id": leader_pane_id,
        "leader_panes_seen": leader_metadata_present or (panes_present and not panes),
        "worker_panes": worker_panes,
    }
    count_total = payload["pending"] + payload["in_progress"] + payload["completed"] + payload["failed"]
    if payload["total"] == 0 or payload["total"] < count_total:
        payload["total"] = count_total
    return finalize_payload(payload)


def parse_text_payload(text: str, status_rc: int) -> dict[str, Any]:
    tasks_match = TASKS_RE.search(text)
    workers_match = WORKERS_RE.search(text)
    if not tasks_match:
        if any(pattern.search(text) for pattern in NOT_FOUND_PATTERNS):
            return {
                "ok": False,
                "format": "text",
                "status": "not_found",
                "primary_reason": "not_found_ambiguous",
                "reason_codes": ["not_found_ambiguous"],
                "raw_status": "not_found",
                "phase": "",
                "total": 0,
                "pending": 0,
                "in_progress": 0,
                "completed": 0,
                "failed": 0,
                "dead_workers": 0,
                "non_reporting_workers": 0,
                "progress_pct": 0,
                "leader_pane_id": None,
                "leader_pane_unresolved": False,
                "worker_panes": [],
                "worker_pane_ids": {},
                "counts": {"total": 0, "pending": 0, "in_progress": 0, "completed": 0, "failed": 0},
                "workers": {"dead": 0, "non_reporting": 0},
                "panes": {"leader_pane_id": None, "leader_pane_unresolved": False, "worker_panes": [], "worker_pane_ids": {}},
            }
        return {
            "ok": False,
            "format": "text",
            "status": "parse_error",
            "primary_reason": "parse_error",
            "reason_codes": ["parse_error"],
            "raw_status": "",
            "phase": "",
            "total": 0,
            "pending": 0,
            "in_progress": 0,
            "completed": 0,
            "failed": 0,
            "dead_workers": 0,
            "non_reporting_workers": 0,
            "progress_pct": 0,
            "leader_pane_id": None,
            "leader_pane_unresolved": False,
            "worker_panes": [],
            "worker_pane_ids": {},
            "counts": {"total": 0, "pending": 0, "in_progress": 0, "completed": 0, "failed": 0},
            "workers": {"dead": 0, "non_reporting": 0},
            "panes": {"leader_pane_id": None, "leader_pane_unresolved": False, "worker_panes": [], "worker_pane_ids": {}},
            "error": "no tasks line found",
        }

    roles = normalize_roles(text)
    worker_panes = []
    for index, match in enumerate(WORKER_PANE_RE.finditer(text)):
        pane_record = {"name": match.group(1), "pane": match.group(2)}
        if index < len(roles):
            pane_record["role"] = roles[index]
        worker_panes.append(pane_record)
    leader_match = LEADER_PANE_RE.search(text)
    payload = {
        "format": "text",
        "raw_status": "",
        "phase": "",
        "total": int(tasks_match.group("total")),
        "pending": int(tasks_match.group("pending")),
        "in_progress": int(tasks_match.group("in_progress")),
        "completed": int(tasks_match.group("completed")),
        "failed": int(tasks_match.group("failed")),
        "dead_workers": int(workers_match.group("dead")) if workers_match else 0,
        "non_reporting_workers": int(workers_match.group("non_reporting")) if workers_match else 0,
        "leader_pane_id": leader_match.group(1) if leader_match else None,
        "leader_panes_seen": bool(leader_match),
        "worker_panes": worker_panes,
    }
    return finalize_payload(payload)


def parse_team_status(raw: str, status_rc: int) -> dict[str, Any]:
    text = raw.strip()
    if not text:
        if status_rc != 0:
            return {
                "ok": False,
                "format": "empty",
                "status": "not_found",
                "primary_reason": "not_found_ambiguous",
                "reason_codes": ["not_found_ambiguous"],
                "raw_status": "not_found",
                "phase": "",
                "total": 0,
                "pending": 0,
                "in_progress": 0,
                "completed": 0,
                "failed": 0,
                "dead_workers": 0,
                "non_reporting_workers": 0,
                "progress_pct": 0,
                "leader_pane_id": None,
                "leader_pane_unresolved": False,
                "worker_panes": [],
                "worker_pane_ids": {},
                "counts": {"total": 0, "pending": 0, "in_progress": 0, "completed": 0, "failed": 0},
                "workers": {"dead": 0, "non_reporting": 0},
                "panes": {"leader_pane_id": None, "leader_pane_unresolved": False, "worker_panes": [], "worker_pane_ids": {}},
            }
        return parse_text_payload(text, status_rc)
    try:
        parsed = json.loads(text)
    except json.JSONDecodeError:
        return parse_text_payload(text, status_rc)
    if isinstance(parsed, dict):
        return parse_json_payload(parsed)
    return parse_text_payload(text, status_rc)


def read_input(input_file: str | None) -> str:
    if input_file:
        with open(input_file, "r", encoding="utf-8") as handle:
            return handle.read()
    return sys.stdin.read()


def main() -> int:
    parser = argparse.ArgumentParser()
    subparsers = parser.add_subparsers(dest="command", required=True)

    parse_cmd = subparsers.add_parser("parse-team-status")
    parse_cmd.add_argument("--input-file")
    parse_cmd.add_argument("--status-rc", type=int, default=0)

    normalize_cmd = subparsers.add_parser("normalize-reason")
    normalize_cmd.add_argument("--reason", required=True)

    subparsers.add_parser("list-reasons")

    args = parser.parse_args()

    if args.command == "parse-team-status":
        print(json.dumps(parse_team_status(read_input(args.input_file), args.status_rc), ensure_ascii=False))
        return 0
    if args.command == "normalize-reason":
        print(canonical_reason(args.reason) or "")
        return 0
    if args.command == "list-reasons":
        print(json.dumps(CANONICAL_REASON_CODES, ensure_ascii=False))
        return 0
    raise SystemExit(f"unknown command: {args.command}")


if __name__ == "__main__":
    raise SystemExit(main())

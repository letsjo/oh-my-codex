#!/usr/bin/env python3
"""Atomic JSON state updates for OMX packet hardening.

Packet A scope:
- file lock via `<state>.lock/`
- writer provenance (`updatedAt*`, `updatedBy`, `updateReason`)
- monotonic status transition guard
- epoch compare-and-set guards
- atomic notification event append (`event-once`)

This helper is intentionally conservative: ambiguity should fail closed.
"""
from __future__ import annotations

import argparse
import json
import os
import shutil
import socket
import sys
import time
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

FINAL_STATUSES = {
    "reported",
    "aborted",
}

FINAL_ADJACENT_STATUSES = {
    "completed-awaiting-report",
    "escalated-awaiting-report",
    "reported",
    "aborting",
    "aborted",
    "timeout",
}

ALLOWED_TRANSITIONS: dict[str, set[str]] = {
    "launching": {"monitoring", "failed", "aborting"},
    "monitoring": {"blocked", "reviewing", "timeout", "failed", "aborting"},
    "blocked": {"aborting"},
    "reviewing": {"awaiting_supervisor_review", "blocked", "timeout", "failed", "aborting"},
    "awaiting_supervisor_review": {
        "completed-awaiting-report",
        "escalated-awaiting-report",
        "retrying",
        "awaiting_supervisor_review_timeout",
        "aborting",
    },
    "awaiting_supervisor_review_timeout": {"aborting"},
    "retrying": {"retry_launching", "aborting"},
    "retry_launching": {"retry_launch_pending_detection", "retry_launch_failed", "failed", "aborting"},
    "retry_launch_pending_detection": {"monitoring", "retry_launch_failed", "failed", "aborting"},
    "retry_launch_failed": {"aborting"},
    "completed-awaiting-report": {"reported"},
    "escalated-awaiting-report": {"reported"},
    "aborting": {"aborted"},
    "failed": {"aborting"},
    "timeout": set(),
    "reported": set(),
    "aborted": set(),
}

TRANSITION_LOG_LIMIT = 20
DEFAULT_LOCK_TIMEOUT_SECONDS = 8.0
DEFAULT_LOCK_POLL_SECONDS = 0.05


class StateUpdateError(RuntimeError):
    pass


@dataclass
class LockHandle:
    path: Path
    owner_file: Path

    def release(self) -> None:
        try:
            if self.owner_file.exists():
                self.owner_file.unlink()
        finally:
            try:
                self.path.rmdir()
            except FileNotFoundError:
                pass
            except OSError:
                # best effort; keep fail-closed for caller-visible state writes
                pass


def now_utc() -> datetime:
    return datetime.now(timezone.utc)


def isoformat_z(dt: datetime) -> str:
    return dt.isoformat().replace("+00:00", "Z")


def epoch_ms(dt: datetime | None = None) -> int:
    dt = dt or now_utc()
    return int(dt.timestamp() * 1000)


def load_json(path: Path) -> dict[str, Any]:
    if not path.exists():
        return {}
    text = path.read_text()
    if not text.strip():
        return {}
    data = json.loads(text)
    if not isinstance(data, dict):
        raise StateUpdateError(f"state file must contain JSON object: {path}")
    return data


def parse_json_arg(text: str | None) -> dict[str, Any]:
    if not text:
        return {}
    data = json.loads(text)
    if not isinstance(data, dict):
        raise StateUpdateError("patch/event payload must be a JSON object")
    return data


def ensure_dir(path: Path) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)


def acquire_lock(lock_path: Path, writer: str, reason: str, timeout_seconds: float = DEFAULT_LOCK_TIMEOUT_SECONDS) -> LockHandle:
    deadline = time.monotonic() + timeout_seconds
    owner_file = lock_path / "owner.json"
    while True:
        try:
            lock_path.mkdir(parents=False)
            owner_payload = {
                "writer": writer,
                "pid": os.getpid(),
                "host": socket.gethostname(),
                "reason": reason,
                "startedAtMs": epoch_ms(),
                "startedAt": isoformat_z(now_utc()),
            }
            owner_file.write_text(json.dumps(owner_payload, ensure_ascii=False, indent=2) + "\n")
            return LockHandle(path=lock_path, owner_file=owner_file)
        except FileExistsError:
            if time.monotonic() >= deadline:
                raise StateUpdateError(f"lock timeout waiting for {lock_path}")
            time.sleep(DEFAULT_LOCK_POLL_SECONDS)


def merge_patch(base: dict[str, Any], patch: dict[str, Any]) -> dict[str, Any]:
    result = dict(base)
    for key, value in patch.items():
        if isinstance(value, dict) and isinstance(result.get(key), dict):
            result[key] = merge_patch(result[key], value)
        else:
            result[key] = value
    return result


def normalize_status(value: Any) -> str:
    return str(value).strip() if value is not None else ""


def transition_allowed(current: str, target: str) -> bool:
    if not target:
        return True
    if current == target:
        return True
    if current in FINAL_STATUSES:
        return False
    if current in ALLOWED_TRANSITIONS:
        return target in ALLOWED_TRANSITIONS[current]
    # Unknown current states fail closed unless moving into aborting.
    return target == "aborting"


def append_transition_log(meta: dict[str, Any], *, previous_status: str, new_status: str, writer: str, reason: str, at_ms: int, at_iso: str) -> None:
    if previous_status == new_status:
        return
    entry = {
        "from": previous_status or None,
        "to": new_status,
        "atMs": at_ms,
        "at": at_iso,
        "writer": writer,
        "reason": reason,
    }
    tail = meta.get("transitionLogTail")
    if not isinstance(tail, list):
        tail = []
    tail.append(entry)
    meta["transitionLogTail"] = tail[-TRANSITION_LOG_LIMIT:]
    meta["lastTransition"] = entry
    meta["transitionCount"] = int(meta.get("transitionCount", 0)) + 1


def apply_common_metadata(meta: dict[str, Any], *, writer: str, reason: str, at_ms: int, at_iso: str) -> None:
    meta["updatedAtMs"] = at_ms
    meta["updatedAt"] = at_iso
    meta["updatedBy"] = writer
    meta["updateReason"] = reason
    meta["stateVersion"] = int(meta.get("stateVersion", 0)) + 1


def enforce_expectations(meta: dict[str, Any], args: argparse.Namespace) -> str | None:
    status = normalize_status(meta.get("status"))
    if args.expect_status:
        allowed = {s.strip() for s in args.expect_status.split(",") if s.strip()}
        if status not in allowed:
            return f"expect-status failed: current={status or '<empty>'} allowed={sorted(allowed)}"

    for field_name, flag_name in (
        ("attemptEpoch", "expect_attempt_epoch"),
        ("reviewEpoch", "expect_review_epoch"),
        ("supervisorEpoch", "expect_supervisor_epoch"),
        ("monitorEpoch", "expect_monitor_epoch"),
    ):
        expected = getattr(args, flag_name)
        if expected is None:
            continue
        actual = int(meta.get(field_name, 0) or 0)
        if actual != expected:
            return f"{field_name} mismatch: current={actual} expected={expected}"
    return None


def write_json(path: Path, payload: dict[str, Any]) -> None:
    tmp_path = path.with_suffix(path.suffix + ".tmp")
    tmp_path.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + "\n")
    tmp_path.replace(path)


def action_get(path: Path) -> int:
    print(json.dumps(load_json(path), ensure_ascii=False, indent=2))
    return 0


def action_merge(path: Path, args: argparse.Namespace) -> int:
    ensure_dir(path)
    lock = acquire_lock(Path(f"{path}.lock"), args.writer, args.reason)
    try:
        meta = load_json(path)
        expectation_error = enforce_expectations(meta, args)
        if expectation_error:
            if getattr(args, "noop_on_expect_mismatch", False):
                print(json.dumps({"ok": True, "changed": False, "reason": expectation_error, "file": str(path)}, ensure_ascii=False))
                return 0
            raise StateUpdateError(expectation_error)
        before_status = normalize_status(meta.get("status"))
        patch = parse_json_arg(args.patch_json)
        next_meta = merge_patch(meta, patch)
        after_status = normalize_status(next_meta.get("status"))
        if not getattr(args, "skip_transition_guard", False) and not transition_allowed(before_status, after_status):
            transition_error = f"transition rejected: {before_status or '<empty>'} -> {after_status}"
            if getattr(args, "noop_on_transition_reject", False):
                print(json.dumps({"ok": True, "changed": False, "reason": transition_error, "file": str(path)}, ensure_ascii=False))
                return 0
            raise StateUpdateError(transition_error)
        at = now_utc()
        at_ms = epoch_ms(at)
        at_iso = isoformat_z(at)
        append_transition_log(next_meta, previous_status=before_status, new_status=after_status, writer=args.writer, reason=args.reason, at_ms=at_ms, at_iso=at_iso)
        apply_common_metadata(next_meta, writer=args.writer, reason=args.reason, at_ms=at_ms, at_iso=at_iso)
        write_json(path, next_meta)
        print(json.dumps({"ok": True, "changed": True, "status": after_status, "file": str(path)}, ensure_ascii=False))
        return 0
    finally:
        lock.release()


def action_transition(path: Path, args: argparse.Namespace) -> int:
    ensure_dir(path)
    lock = acquire_lock(Path(f"{path}.lock"), args.writer, args.reason)
    try:
        meta = load_json(path)
        expectation_error = enforce_expectations(meta, args)
        if expectation_error:
            if getattr(args, "noop_on_expect_mismatch", False):
                print(json.dumps({"ok": True, "changed": False, "reason": expectation_error, "file": str(path)}, ensure_ascii=False))
                return 0
            raise StateUpdateError(expectation_error)
        current = normalize_status(meta.get("status"))
        target = normalize_status(args.to_status)
        if not getattr(args, "skip_transition_guard", False) and not transition_allowed(current, target):
            transition_error = f"transition rejected: {current or '<empty>'} -> {target}"
            if getattr(args, "noop_on_transition_reject", False):
                print(json.dumps({"ok": True, "changed": False, "reason": transition_error, "file": str(path)}, ensure_ascii=False))
                return 0
            raise StateUpdateError(transition_error)
        patch = parse_json_arg(args.patch_json)
        next_meta = merge_patch(meta, patch)
        next_meta["status"] = target
        if args.status_owner:
            next_meta["statusOwner"] = args.status_owner
        if args.status_reason:
            next_meta["statusReason"] = args.status_reason
        at = now_utc()
        at_ms = epoch_ms(at)
        at_iso = isoformat_z(at)
        append_transition_log(next_meta, previous_status=current, new_status=target, writer=args.writer, reason=args.reason, at_ms=at_ms, at_iso=at_iso)
        apply_common_metadata(next_meta, writer=args.writer, reason=args.reason, at_ms=at_ms, at_iso=at_iso)
        write_json(path, next_meta)
        print(json.dumps({"ok": True, "changed": True, "status": target, "file": str(path)}, ensure_ascii=False))
        return 0
    finally:
        lock.release()


def action_event_once(path: Path, args: argparse.Namespace) -> int:
    ensure_dir(path)
    lock = acquire_lock(Path(f"{path}.lock"), args.writer, args.reason)
    try:
        meta = load_json(path)
        expectation_error = enforce_expectations(meta, args)
        if expectation_error:
            if getattr(args, "noop_on_expect_mismatch", False):
                print(json.dumps({"ok": True, "changed": False, "reason": expectation_error, "file": str(path)}, ensure_ascii=False))
                return 0
            raise StateUpdateError(expectation_error)
        notification_state = meta.setdefault("notificationState", {})
        if not isinstance(notification_state, dict):
            raise StateUpdateError("notificationState must be an object")
        events = notification_state.setdefault("events", {})
        if not isinstance(events, dict):
            raise StateUpdateError("notificationState.events must be an object")
        if args.event_key in events:
            print(json.dumps({"ok": True, "changed": False, "eventKey": args.event_key, "reason": "already-exists"}, ensure_ascii=False))
            return 0
        at = now_utc()
        at_ms = epoch_ms(at)
        at_iso = isoformat_z(at)
        payload = parse_json_arg(args.event_payload_json)
        event_value = {"notifiedAt": at_iso, "notifiedAtMs": at_ms}
        event_value.update(payload)
        events[args.event_key] = event_value
        apply_common_metadata(meta, writer=args.writer, reason=args.reason, at_ms=at_ms, at_iso=at_iso)
        write_json(path, meta)
        print(json.dumps({"ok": True, "changed": True, "eventKey": args.event_key}, ensure_ascii=False))
        return 0
    finally:
        lock.release()


def action_bump_epoch(path: Path, args: argparse.Namespace) -> int:
    ensure_dir(path)
    lock = acquire_lock(Path(f"{path}.lock"), args.writer, args.reason)
    try:
        meta = load_json(path)
        expectation_error = enforce_expectations(meta, args)
        if expectation_error:
            if getattr(args, "noop_on_expect_mismatch", False):
                print(json.dumps({"ok": True, "changed": False, "reason": expectation_error, "file": str(path)}, ensure_ascii=False))
                return 0
            raise StateUpdateError(expectation_error)
        field = args.epoch_field
        current = int(meta.get(field, 0) or 0)
        new_value = current + 1
        meta[field] = new_value
        at = now_utc()
        at_ms = epoch_ms(at)
        at_iso = isoformat_z(at)
        apply_common_metadata(meta, writer=args.writer, reason=args.reason, at_ms=at_ms, at_iso=at_iso)
        write_json(path, meta)
        print(json.dumps({"ok": True, "changed": True, "epochField": field, "value": new_value}, ensure_ascii=False))
        return 0
    finally:
        lock.release()


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Atomic OMX state updates")
    subparsers = parser.add_subparsers(dest="action", required=True)

    def add_common(sub: argparse.ArgumentParser, *, needs_writer: bool = True) -> None:
        sub.add_argument("--file", required=True)
        if needs_writer:
            sub.add_argument("--writer", required=True)
            sub.add_argument("--reason", required=True)
            sub.add_argument("--expect-status")
            sub.add_argument("--expect-attempt-epoch", type=int)
            sub.add_argument("--expect-review-epoch", type=int)
            sub.add_argument("--expect-supervisor-epoch", type=int)
            sub.add_argument("--expect-monitor-epoch", type=int)
            sub.add_argument("--noop-on-expect-mismatch", action="store_true")
            sub.add_argument("--noop-on-transition-reject", action="store_true")
            sub.add_argument("--skip-transition-guard", action="store_true")

    get_parser = subparsers.add_parser("get")
    add_common(get_parser, needs_writer=False)

    merge_parser = subparsers.add_parser("merge")
    add_common(merge_parser)
    merge_parser.add_argument("--patch-json", default="{}")

    cas_parser = subparsers.add_parser("cas")
    add_common(cas_parser)
    cas_parser.add_argument("--patch-json", default="{}")

    transition_parser = subparsers.add_parser("transition")
    add_common(transition_parser)
    transition_parser.add_argument("--to-status", required=True)
    transition_parser.add_argument("--status-owner")
    transition_parser.add_argument("--status-reason")
    transition_parser.add_argument("--patch-json", default="{}")

    event_parser = subparsers.add_parser("event-once")
    add_common(event_parser)
    event_parser.add_argument("--event-key", required=True)
    event_parser.add_argument("--event-payload-json", default="{}")

    epoch_parser = subparsers.add_parser("bump-epoch")
    add_common(epoch_parser)
    epoch_parser.add_argument("--epoch-field", required=True, choices=["attemptEpoch", "reviewEpoch", "supervisorEpoch", "monitorEpoch"])

    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    path = Path(args.file)
    try:
        if args.action == "get":
            return action_get(path)
        if args.action == "merge":
            return action_merge(path, args)
        if args.action == "cas":
            return action_merge(path, args)
        if args.action == "transition":
            return action_transition(path, args)
        if args.action == "event-once":
            return action_event_once(path, args)
        if args.action == "bump-epoch":
            return action_bump_epoch(path, args)
        raise StateUpdateError(f"unknown action: {args.action}")
    except StateUpdateError as exc:
        print(json.dumps({"ok": False, "error": str(exc), "action": args.action, "file": str(path)}, ensure_ascii=False), file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())

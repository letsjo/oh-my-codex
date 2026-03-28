#!/usr/bin/env python3
"""Shared monitor state helpers for OMX pipeline."""
from __future__ import annotations

import argparse
import json
from pathlib import Path
from typing import Any

TERMINAL_STATUSES = {
    "completed",
    "failed",
    "aborted",
    "timeout",
    "reviewing",
    "awaiting_supervisor_review",
    "escalated",
    "completed-awaiting-report",
    "escalated-awaiting-report",
    "reported",
}

TRANSITION_WAIT_STATUSES = {
    "retrying",
    "retry_launching",
    "retry_launch_failed",
}


def load(path: str) -> dict[str, Any]:
    return json.loads(Path(path).read_text())


def monitor_decision(status: str) -> str:
    if status in TERMINAL_STATUSES:
        return "REMOVE"
    if status in TRANSITION_WAIT_STATUSES:
        return "WAIT"
    return "CONTINUE"


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=["decision"])
    parser.add_argument("--loop-meta", required=True)
    args = parser.parse_args()

    meta = load(args.loop_meta)
    if args.action == "decision":
        print(monitor_decision(str(meta.get("status", "unknown"))))
        return 0
    raise SystemExit(f"unknown action: {args.action}")


if __name__ == "__main__":
    raise SystemExit(main())

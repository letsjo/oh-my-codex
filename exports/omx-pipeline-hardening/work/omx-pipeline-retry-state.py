#!/usr/bin/env python3
"""Shared retry state helpers for OMX pipeline.

This module centralizes retry state transitions + alert dedupe/recovery bookkeeping
so production scripts and self-tests can exercise the same logic.
"""
from __future__ import annotations

import argparse
import json
from datetime import datetime, timezone
from pathlib import Path
from typing import Any


def now_iso() -> str:
    return datetime.now(timezone.utc).isoformat()


def load(path: str) -> dict[str, Any]:
    return json.loads(Path(path).read_text())


def save(path: str, data: dict[str, Any]) -> None:
    Path(path).write_text(json.dumps(data, indent=2))


def ensure_retry_state(meta: dict[str, Any]) -> dict[str, Any]:
    state = meta.get("retryAlertState")
    if not isinstance(state, dict):
        state = {}
        meta["retryAlertState"] = state
    return state


def mark_launching(meta: dict[str, Any], attempt: int) -> dict[str, Any]:
    started_at = now_iso()
    launch_epoch_ms = int(datetime.now(timezone.utc).timestamp() * 1000)
    meta["currentAttempt"] = attempt
    meta["status"] = "retry_launching"
    meta["retryStartedAt"] = started_at
    meta["retryPhase"] = "launching"
    previous_team = meta.get("currentTeam")
    for key in ("failReason", "blockReason", "retryLaunchOutputTail"):
        meta.pop(key, None)
    state = ensure_retry_state(meta)
    state["activeFailure"] = False
    state["activeFailureAttempt"] = None
    state["activeFailureReason"] = None
    state["launchingAttempt"] = attempt
    meta["retryLaunchDetection"] = {
        "status": "launching",
        "source": "none",
        "attempts": 0,
        "startedAt": started_at,
        "resolvedAt": None,
        "graceWindowSeconds": 15,
        "launchEpochMs": launch_epoch_ms,
        "candidateTeam": None,
        "candidateScore": None,
        "candidateReasons": [],
        "failureReason": None,
        "previousTeam": previous_team,
    }
    return meta


def mark_launch_failed(meta: dict[str, Any], reason: str, phase: str, output_tail: str | None = None) -> dict[str, Any]:
    meta["status"] = "retry_launch_failed"
    meta["retryPhase"] = phase
    meta["failReason"] = reason
    detection = meta.setdefault("retryLaunchDetection", {})
    detection["status"] = "failed"
    detection["resolvedAt"] = now_iso()
    detection["failureReason"] = reason
    if output_tail:
        meta["retryLaunchOutputTail"] = output_tail
    return meta


def notify_failure(meta: dict[str, Any], reason: str) -> bool:
    state = ensure_retry_state(meta)
    attempt = meta.get("currentAttempt")
    key = (attempt, reason)
    prev = (state.get("lastFailureAttempt"), state.get("lastFailureReason"))
    if prev == key and state.get("failureNotifiedAt"):
        return False
    state["lastFailureAttempt"] = attempt
    state["lastFailureReason"] = reason
    state["failureNotifiedAt"] = now_iso()
    state["activeFailure"] = True
    state["activeFailureAttempt"] = attempt
    state["activeFailureReason"] = reason
    return True


def mark_recovered(meta: dict[str, Any], team_name: str, detection_source: str) -> dict[str, Any]:
    meta["status"] = "monitoring"
    meta["retryPhase"] = "monitoring_recovered"
    meta["currentTeam"] = team_name
    meta["retryLaunchDetectionSource"] = detection_source
    meta["retryRecoveredAt"] = now_iso()
    detection = meta.setdefault("retryLaunchDetection", {})
    detection["status"] = "resolved"
    detection["source"] = detection_source
    detection["resolvedAt"] = now_iso()
    detection["candidateTeam"] = team_name
    for key in ("supervisorDecision", "supervisorReviewedAt", "manualSupervisorNotifiedAt", "failReason", "retryLaunchOutputTail"):
        meta.pop(key, None)
    state = ensure_retry_state(meta)
    state["activeFailure"] = False
    state["lastRecoveredAttempt"] = meta.get("currentAttempt")
    state["lastRecoveredFromReason"] = state.get("activeFailureReason")
    state["activeFailureAttempt"] = None
    state["activeFailureReason"] = None
    return meta


def notify_recovered(meta: dict[str, Any]) -> bool:
    state = ensure_retry_state(meta)
    attempt = meta.get("currentAttempt")
    if state.get("recoveredAttempt") == attempt and state.get("recoveredNotifiedAt"):
        return False
    had_failure_for_attempt = (
        state.get("lastFailureAttempt") == attempt and bool(state.get("failureNotifiedAt"))
    )
    state["recoveredAttempt"] = attempt
    state["recoveredNotifiedAt"] = now_iso()
    state["activeFailure"] = False
    return had_failure_for_attempt


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=["mark-launching", "mark-launch-detecting", "mark-launch-failed", "notify-failure", "mark-recovered", "notify-recovered"])
    parser.add_argument("--loop-meta", required=True)
    parser.add_argument("--attempt", type=int)
    parser.add_argument("--reason")
    parser.add_argument("--phase")
    parser.add_argument("--output-tail")
    parser.add_argument("--team-name")
    parser.add_argument("--detection-source")
    args = parser.parse_args()

    meta = load(args.loop_meta)

    if args.action == "mark-launching":
      if args.attempt is None:
          raise SystemExit("--attempt required")
      mark_launching(meta, args.attempt)
      save(args.loop_meta, meta)
      return 0

    if args.action == "mark-launch-detecting":
      meta["status"] = "retry_launch_pending_detection"
      meta["retryPhase"] = "detecting_team"
      detection = meta.setdefault("retryLaunchDetection", {})
      detection["status"] = "pending_detection"
      detection["attempts"] = int(detection.get("attempts", 0)) + 1
      save(args.loop_meta, meta)
      return 0

    if args.action == "mark-launch-failed":
      if not args.reason or not args.phase:
          raise SystemExit("--reason and --phase required")
      mark_launch_failed(meta, args.reason, args.phase, args.output_tail)
      save(args.loop_meta, meta)
      return 0

    if args.action == "notify-failure":
      if not args.reason:
          raise SystemExit("--reason required")
      should_send = notify_failure(meta, args.reason)
      save(args.loop_meta, meta)
      print("SEND" if should_send else "SKIP")
      return 0

    if args.action == "mark-recovered":
      if not args.team_name or not args.detection_source:
          raise SystemExit("--team-name and --detection-source required")
      mark_recovered(meta, args.team_name, args.detection_source)
      save(args.loop_meta, meta)
      return 0

    if args.action == "notify-recovered":
      should_send = notify_recovered(meta)
      save(args.loop_meta, meta)
      print("SEND" if should_send else "SKIP")
      return 0

    raise SystemExit(f"unknown action: {args.action}")


if __name__ == "__main__":
    raise SystemExit(main())

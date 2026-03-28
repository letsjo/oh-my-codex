# OMX Pipeline Hardening Export (Sanitized)

This directory is a sanitized export snapshot of a local OMX pipeline hardening workspace, staged for review on a branch inside the `letsjo/oh-my-codex` fork.

## Included
- OMX monitor / watchdog / pipeline / review scripts
- Packet D parser + reason-code unification work
- supporting selftests and Packet D docs

## Sanitization
- Local absolute workspace paths were replaced with configurable env-based paths.
- Real Telegram chat routing ids were replaced with dummy placeholders.
- The bundle lives under `exports/omx-pipeline-hardening/` so it does not interfere with the upstream repo tree.

## Recommended env vars when experimenting locally
- `OMX_WORKSPACE_ROOT` (defaults to `$HOME/.openclaw/workspace`)
- `OPENCLAW_CONFIG` (defaults to `$HOME/.openclaw/openclaw.json`)
- `TELEGRAM_CHAT_ID` / `TELEGRAM_TOPIC_ID` if you wire alerts

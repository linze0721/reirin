#!/usr/bin/env python3
"""Generate session metadata and discovery projections for large sparse event logs."""

import argparse
import json
import os
from pathlib import Path


def write_private_json(path: Path, value: object) -> None:
    path.write_text(json.dumps(value, separators=(",", ":")) + "\n", encoding="utf-8")
    path.chmod(0o600)


def generate(home: Path, workspace: Path, count: int, log_size: int, deny_event_read: bool) -> None:
    sessions_root = home / ".reirin" / "sessions"
    sessions_root.mkdir(parents=True, mode=0o700, exist_ok=True)
    (home / ".reirin").chmod(0o700)
    sessions_root.chmod(0o700)

    for index in range(count):
        session_id = f"benchmark-session-{index:02d}"
        updated_at_ms = 2000 + index
        session_dir = sessions_root / session_id
        session_dir.mkdir(mode=0o700)

        # Intentionally not replayable: a benchmark must exercise discovery,
        # not parse a transcript to obtain the synthetic history length.
        event_log = session_dir / "events.jsonl"
        with event_log.open("wb") as file:
            file.truncate(log_size)
        event_log.chmod(0o000 if deny_event_read else 0o600)
        mtime_ns = updated_at_ms * 1_000_000
        os.utime(event_log, ns=(mtime_ns, mtime_ns))
        event_stat = event_log.stat()

        write_private_json(
            session_dir / "session.json",
            {
                "schema_version": 4,
                "id": session_id,
                "created_at_ms": 1000 + index,
                "updated_at_ms": updated_at_ms,
                "origin_workspace_root": str(workspace),
                "workspace_root": str(workspace),
                "conversation_language": "en",
                "model": "anthropic/claude-opus-4.7",
                "effort": "auto",
                "fast_mode": False,
                "title": f"Benchmark session {index:02d}",
            },
        )
        write_private_json(
            session_dir / "discovery.json",
            {
                "schema_version": 1,
                "log": {
                    "revision": None,
                    "inode": event_stat.st_ino,
                    "size": event_stat.st_size,
                    "mtime_ns": event_stat.st_mtime_ns,
                },
                "last_seq": index * 3,
                "history_len": index,
                "has_checkpoint": False,
                "preview": f"Benchmark session {index:02d} preview",
            },
        )


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--home", required=True, type=Path)
    parser.add_argument("--workspace", required=True, type=Path)
    parser.add_argument("--sessions", type=int, default=8)
    parser.add_argument("--log-size", type=int, default=256 * 1024 * 1024)
    parser.add_argument("--deny-event-read", action="store_true")
    args = parser.parse_args()
    generate(
        args.home.resolve(),
        args.workspace.resolve(),
        args.sessions,
        args.log_size,
        args.deny_event_read,
    )


if __name__ == "__main__":
    main()

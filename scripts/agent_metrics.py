#!/usr/bin/env python3
"""Offline baseline for architecture entropy and human rework.

Reads saved reirin sessions (~/.reirin/sessions/*/events.jsonl) and the
current state of the files they edited. Read-only: never writes to sessions
or repositories. Only files inside the turn's workspace count; edits under
/, /tmp, or the home directory as workspace are scratch work and skipped.

Metrics
- Line survival: nontrivial lines the agent added through edit_file/write_file
  that still exist (whitespace-insensitive) in the current file, bucketed by
  edit age. A missing line is attributed to a later agent edit when a later
  edit_file old_string or a later write_file to the same path in any session
  removed it; otherwise to "outside the edit tools" (human, shell, formatter,
  or branch switch), or "file missing" when the file no longer exists.
- Turn structure: per root turn with edits, net added lines, new files (from
  the host's committed_file_presentation), new public symbols, and distinct
  top-level workspace directories touched.
- Correction candidates (--pairs): every user message or user steering that
  follows a turn with edits, exported as JSONL for classification.
"""

import argparse
import json
import os
import re
import statistics
import sys
from collections import Counter, defaultdict

DAY_MS = 86_400_000
BUCKETS = ((0, 1, "<1d"), (1, 7, "1-7d"), (7, 30, "7-30d"), (30, 10_000, ">=30d"))
PUBLIC = (
    (".zig", re.compile(r"^\s*pub\s+(fn|const|var)\s")),
    (".go", re.compile(r"^(func\s+(\([^)]*\)\s*)?[A-Z]|type\s+[A-Z]|var\s+[A-Z]|const\s+[A-Z])")),
    (".py", re.compile(r"^(def|class|async\s+def)\s+[A-Za-z]")),
    (".ts", re.compile(r"^\s*export\s")),
    (".tsx", re.compile(r"^\s*export\s")),
    (".js", re.compile(r"^\s*export\s")),
    (".rs", re.compile(r"^\s*pub(\([^)]*\))?\s+(fn|struct|enum|trait|const|mod|type)\s")),
)
CONTEXT_RE = re.compile(r"^(workspace_root|current_directory): (.*)$", re.M)


def norm(line):
    return " ".join(line.split())


def meaningful(line):
    text = norm(line)
    return len(text) >= 8 and any(ch.isalnum() for ch in text)


def public_pattern(path):
    for suffix, pattern in PUBLIC:
        if path.endswith(suffix):
            return pattern
    return None


def load_sessions(base):
    for name in sorted(os.listdir(base)):
        directory = os.path.join(base, name)
        events_path = os.path.join(directory, "events.jsonl")
        if not os.path.isfile(events_path):
            continue
        try:
            meta = json.load(open(os.path.join(directory, "session.json")))
        except (OSError, ValueError):
            meta = {}
        if meta.get("subagent_child"):
            continue
        events = []
        with open(events_path, encoding="utf-8", errors="replace") as handle:
            for line in handle:
                try:
                    record = json.loads(line)
                    kind = next(iter(record["event"]))
                except (ValueError, KeyError, StopIteration):
                    continue
                events.append((record.get("timestamp_ms", 0), kind, record["event"][kind]))
        yield name, meta, events


def project_workspace(path):
    """Return the normalized workspace, or None for scratch roots."""
    workspace = (path or "").rstrip(os.sep)
    if not workspace or workspace in ("/", "/tmp", os.path.expanduser("~")) or workspace.startswith("/tmp/"):
        return None
    return workspace


def collect(base):
    """Return edits, turns and correction pairs from every root session."""
    edits = []
    turns = []
    pairs = []
    for session_id, meta, events in load_sessions(base):
        cwd = meta.get("workspace_root") or "/"
        calls = {}
        turn = None
        last_assistant = ""
        previous_turn = None

        def close_turn():
            nonlocal turn, previous_turn
            if turn is not None and turn["edits"]:
                turns.append(turn)
                previous_turn = {"files": sorted(turn["files"]), "assistant": last_assistant[-1500:]}
            elif turn is not None:
                previous_turn = None
            turn = None

        for ts, kind, value in events:
            if kind == "user":
                close_turn()
                context = dict(CONTEXT_RE.findall(value.get("runtime_context") or ""))
                cwd = context.get("current_directory") or context.get("workspace_root") or cwd
                if previous_turn:
                    pairs.append({"session": session_id, "ts": ts, "kind": "message", "user": (value.get("text") or "")[:1500], **previous_turn})
                turn = {"session": session_id, "ts": ts, "workspace": project_workspace(context.get("workspace_root") or meta.get("workspace_root")), "edits": 0, "files": set(), "paths": []}
            elif kind == "steering" and not value.get("host_reminder"):
                text = value.get("text") or ""
                if previous_turn is None and turn is not None and turn["edits"]:
                    candidate = {"files": sorted(turn["files"]), "assistant": last_assistant[-1500:]}
                else:
                    candidate = previous_turn
                if candidate and not text.startswith(("parent-agent feedback", "<system-reminder>")):
                    pairs.append({"session": session_id, "ts": ts, "kind": "steering", "user": text[:1500], **candidate})
            elif kind == "assistant" and value.get("text"):
                last_assistant = value["text"]
            elif kind == "tool_call" and value.get("tool_name") in ("edit_file", "write_file"):
                calls[value["call_id"]] = (ts, value)
            elif kind == "tool_result" and value.get("call_id") in calls and value.get("status") == "success":
                call_ts, call = calls.pop(value["call_id"])
                try:
                    args = json.loads(call["arguments_json"])
                except ValueError:
                    continue
                path = args.get("path")
                if not path:
                    continue
                path = os.path.normpath(path if os.path.isabs(path) else os.path.join(cwd, path))
                if call["tool_name"] == "edit_file":
                    old, new = args.get("old_string") or "", args.get("new_string") or ""
                else:
                    old, new = None, args.get("content") or ""
                presentation = value.get("committed_file_presentation") or {}
                created = call["tool_name"] == "write_file" and presentation.get("kind") == "added" and presentation.get("previous_content") is None and not presentation.get("deletions")
                workspace = turn["workspace"] if turn is not None else project_workspace(meta.get("workspace_root"))
                if not workspace or not path.startswith(workspace + os.sep):
                    continue
                edit = {"session": session_id, "ts": call_ts, "tool": call["tool_name"], "path": path, "old": old, "new": new, "created": created, "workspace": workspace}
                edits.append(edit)
                if turn is not None:
                    turn["edits"] += 1
                    turn["files"].add(path)
                    turn["paths"].append(edit)
        close_turn()
    return edits, turns, pairs


def removed_by_agent_index(edits):
    """path -> sorted [(ts, normalized lines removed by that agent edit)]."""
    index = defaultdict(list)
    for edit in edits:
        if edit["tool"] == "edit_file":
            gone = {norm(l) for l in edit["old"].splitlines()} - {norm(l) for l in edit["new"].splitlines()}
            index[edit["path"]].append((edit["ts"], gone, False))
        else:
            index[edit["path"]].append((edit["ts"], {norm(l) for l in edit["new"].splitlines()}, True))
    for entries in index.values():
        entries.sort(key=lambda item: item[0])
    return index


def survival(edits, now_ms):
    removal = removed_by_agent_index(edits)
    current = {}
    stats = defaultdict(Counter)
    by_workspace = defaultdict(Counter)
    for edit in edits:
        before = {norm(l) for l in (edit["old"] or "").splitlines()}
        added = [norm(l) for l in edit["new"].splitlines() if meaningful(l) and norm(l) not in before]
        if not added:
            continue
        if edit["path"] not in current:
            try:
                with open(edit["path"], encoding="utf-8", errors="replace") as handle:
                    current[edit["path"]] = {norm(l) for l in handle}
            except OSError:
                current[edit["path"]] = None
        present = current[edit["path"]]
        age_days = (now_ms - edit["ts"]) / DAY_MS
        bucket = next(label for low, high, label in BUCKETS if low <= age_days < high)
        later = [entry for entry in removal[edit["path"]] if entry[0] > edit["ts"]]
        for line in added:
            if present is not None and line in present:
                outcome = "survived"
            elif any((line not in entry[1]) if entry[2] else (line in entry[1]) for entry in later):
                outcome = "removed_by_later_agent_edit"
            else:
                outcome = "removed_outside_edit_tools" if present is not None else "file_missing"
            stats[bucket][outcome] += 1
            by_workspace[edit["workspace"]][outcome] += 1
    return stats, by_workspace


def structure(turns):
    """Per-turn structural change inside the turn workspace."""
    rows = []
    for turn in turns:
        workspace = turn["workspace"]
        net = public = new_files = 0
        files = set()
        for edit in turn["paths"]:
            files.add(edit["path"])
            pattern = public_pattern(edit["path"])
            new_lines = edit["new"].splitlines()
            if edit["tool"] == "edit_file":
                old_lines = edit["old"].splitlines()
            elif edit["created"]:
                old_lines = []
                new_files += 1
            else:
                continue  # overwrite: prior content is not recorded in arguments
            net += len(new_lines) - len(old_lines)
            if pattern:
                old_public = Counter(norm(l) for l in old_lines if pattern.match(l))
                new_public = Counter(norm(l) for l in new_lines if pattern.match(l))
                public += sum((new_public - old_public).values())
        dirs = {os.path.relpath(path, workspace).split(os.sep)[0] for path in files}
        rows.append({"session": turn["session"], "ts": turn["ts"], "workspace": workspace, "files": len(files), "net_lines": net, "new_files": new_files, "new_public": public, "top_dirs": len(dirs)})
    return rows


def quantiles(values):
    if not values:
        return "n/a"
    values = sorted(values)
    pick = lambda q: values[min(len(values) - 1, int(q * (len(values) - 1) + 0.5))]
    return f"median {statistics.median(values):g}, p90 {pick(0.9):g}, max {values[-1]:g}"


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--sessions", default=os.path.expanduser("~/.reirin/sessions"))
    parser.add_argument("--now-ms", type=int, default=None, help="reference time; defaults to the newest event")
    parser.add_argument("--json", help="write full metrics JSON here")
    parser.add_argument("--pairs", help="write correction-candidate JSONL here")
    args = parser.parse_args()

    edits, turns, pairs = collect(args.sessions)
    if not edits:
        sys.exit("no successful edit_file/write_file calls found")
    now_ms = args.now_ms or max(edit["ts"] for edit in edits)
    stats, by_workspace = survival(edits, now_ms)
    rows = structure(turns)

    print(f"edits {len(edits)}, root turns with edits {len(turns)}, correction candidates {len(pairs)}")
    print("\nLine survival by edit age (agent-added nontrivial lines)")
    print("| age | lines | survived | later agent edit | outside edit tools | file missing |")
    print("|---|---|---|---|---|---|")
    for _, _, label in BUCKETS:
        c = stats.get(label)
        if not c:
            continue
        total = sum(c.values())
        pct = lambda key: f"{c[key] / total * 100:.1f}%"
        print(f"| {label} | {total} | {pct('survived')} | {pct('removed_by_later_agent_edit')} | {pct('removed_outside_edit_tools')} | {pct('file_missing')} |")
    print("\nLine survival by workspace (top 10 by lines)")
    for name, c in sorted(by_workspace.items(), key=lambda item: -sum(item[1].values()))[:10]:
        total = sum(c.values())
        print(f"  {name:24} lines {total:6}  survived {c['survived'] / total * 100:5.1f}%  outside {c['removed_outside_edit_tools'] / total * 100:5.1f}%  missing {c['file_missing'] / total * 100:5.1f}%")
    print("\nPer-turn structure (root turns with edits)")
    for key in ("files", "net_lines", "new_files", "new_public", "top_dirs"):
        print(f"  {key:10} {quantiles([row[key] for row in rows])}")
    print(f"  turns adding a file: {sum(1 for row in rows if row['new_files']) / len(rows) * 100:.1f}%; adding public symbols: {sum(1 for row in rows if row['new_public']) / len(rows) * 100:.1f}%")

    if args.json:
        with open(args.json, "w") as handle:
            json.dump({"now_ms": now_ms, "survival": {k: dict(v) for k, v in stats.items()}, "by_workspace": {k: dict(v) for k, v in by_workspace.items()}, "turns": rows}, handle, indent=1)
    if args.pairs:
        with open(args.pairs, "w") as handle:
            for pair in pairs:
                handle.write(json.dumps(pair, ensure_ascii=False) + "\n")


if __name__ == "__main__":
    main()

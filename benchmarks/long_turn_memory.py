#!/usr/bin/env python3
"""Bounded Linux RSS measurement of a saved reirin turn against a local provider fixture.

Only reirin is measured. The fixture never retains requests; changing file contents
make each read useful.
Artifacts include RSS samples, stdout/stderr and the private session directory.
"""
import argparse
import hashlib
import http.server
import json
import os
from pathlib import Path
import resource
import signal
import subprocess
import sys
import threading
import time


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", default="./zig-out/bin/reirin")
    parser.add_argument("--output", required=True)
    parser.add_argument("--steps", type=int, default=1000)
    parser.add_argument("--bytes", type=int, default=1024)
    parser.add_argument("--limit-mib", type=int, default=2048)
    parser.add_argument("--timeout", type=int, default=600)
    args = parser.parse_args()
    if not sys.platform.startswith("linux"):
        parser.error("RSS measurement requires Linux /proc")
    binary = str(Path(args.binary).resolve())
    binary_sha256 = hashlib.sha256(Path(binary).read_bytes()).hexdigest()
    root = Path(args.output).resolve()
    root.mkdir(mode=0o700, parents=True, exist_ok=False)
    home, workspace = root / "home", root / "workspace"
    (home / ".reirin").mkdir(parents=True, mode=0o700)
    workspace.mkdir()
    count = 0
    request_bytes = 0

    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *_):
            pass

        def reply(self, data, content_type):
            self.send_response(200)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_POST(self):
            nonlocal count, request_bytes
            size = int(self.headers["Content-Length"])
            self.rfile.read(size)
            request_bytes = size
            count += 1
            if count <= args.steps:
                text = str(count)
                filename = f"evidence-{count:04d}.txt"
                # Match the measured workload without hitting read_file's
                # per-line display limit before large-result storage.
                (workspace / filename).write_text(text + "\n" + ("x" * 127 + "\n") * (args.bytes // 128) + "x" * (args.bytes % 128) + "\n")
                call = f"read_{count}"
                delta = {"tool_calls": [{"index": 0, "id": call, "type": "function", "function": {"name": "read_file", "arguments": json.dumps({"path": filename})}}]}
                reason = "tool_calls"
            else:
                delta = {"role": "assistant", "content": "LONG_TURN_COMPLETE"}
                reason = "stop"
            events = [
                {"id": "chat-fixture", "model": "openai/gpt-5.5", "choices": [{"index": 0, "delta": delta, "finish_reason": None}]},
                {"id": "chat-fixture", "model": "openai/gpt-5.5", "choices": [{"index": 0, "delta": {}, "finish_reason": reason}]},
                {"id": "chat-fixture", "model": "openai/gpt-5.5", "choices": [], "usage": {"prompt_tokens": 3, "completion_tokens": 5, "total_tokens": 8}},
            ]
            self.reply(("".join("data: " + json.dumps(e) + "\n\n" for e in events) + "data: [DONE]\n\n").encode(), "text/event-stream")

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    env = {k: os.environ[k] for k in ("PATH", "LANG", "LC_ALL", "LC_MESSAGES", "TERM", "TMPDIR") if k in os.environ}
    env["HOME"] = str(home)
    base_url = f"http://127.0.0.1:{server.server_port}"
    # Keep background titles and automatic compaction out of step accounting.
    (home / ".reirin/settings.json").write_text(json.dumps({
        "model": "local/openai/gpt-5.5",
        "providers": {"local": {
            "protocol": "openai-chat-completions", "base_url": base_url + "/v1",
            "auth": {"type": "none"},
            "model_metadata": {"openai/gpt-5.5": {"context_window": 100000000, "max_output_tokens": 8192, "supports_tool_use": True}},
        }},
        "max_agent_steps": 0, "session_titles": False, "file_snapshots": False,
        "auto_compaction": False,
        "notifications": {"turn_end": False, "attention_required": False, "max": False},
        "telemetry": {"enabled": False},
    }))
    (home / ".reirin/test.json").write_text(json.dumps({
        "skip_onboarding": True, "disable_keychain": True, "no_update_check": True,
        "models_dev_url": "http://127.0.0.1:9/api.json",
    }))

    def limits():
        resource.setrlimit(resource.RLIMIT_AS, (args.limit_mib * 1024**2,) * 2)
        resource.setrlimit(resource.RLIMIT_CORE, (0, 0))

    started = time.monotonic()
    samples = []
    with (root / "stdout.json").open("w") as out, (root / "stderr.log").open("w") as err:
        proc = subprocess.Popen([binary, "ask", "--json", "--full-access", "Read the changing evidence file until the fixture finishes."], cwd=workspace, env=env, stdout=out, stderr=err, preexec_fn=limits, start_new_session=True)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        while proc.poll() is None:
            try:
                status = dict(line.split(":", 1) for line in Path(f"/proc/{proc.pid}/status").read_text().splitlines() if ":" in line)
                rss = int(status.get("VmRSS", "0 kB").split()[0])
                samples.append({"seconds": round(time.monotonic() - started, 3), "requests": count, "rss_kib": rss, "request_bytes": request_bytes})
            except FileNotFoundError:
                break
            if time.monotonic() - started > args.timeout:
                os.killpg(proc.pid, signal.SIGKILL)
                break
            time.sleep(0.1)
        code = proc.wait()
    server.shutdown()
    retained = {"execution_json_bytes": 0, "tool_output_bytes": 0, "tool_steps": 0, "conversation_json_bytes": 0}

    def measure(value):
        if isinstance(value, dict):
            if isinstance(value.get("tool_steps"), list):
                size = len(json.dumps(value, separators=(",", ":")).encode())
                if size > retained["execution_json_bytes"]:
                    retained.update(execution_json_bytes=size, tool_steps=len(value["tool_steps"]), tool_output_bytes=sum(result.get("output_bytes", 0) for step in value["tool_steps"] for result in step.get("tool_results", [])))
            for child in value.values():
                measure(child)
        elif isinstance(value, list):
            for child in value:
                measure(child)

    for checkpoint in list((home / ".reirin/sessions").glob("*/checkpoint.json")) + list((home / ".reirin/sessions").glob("*/recovery.json")):
        measure(json.loads(checkpoint.read_text()))
    for event_log in (home / ".reirin/sessions").glob("*/events.jsonl"):
        retained["conversation_json_bytes"] += event_log.stat().st_size
        result_count = 0
        output_bytes = 0
        for line in event_log.open():
            value = json.loads(line)
            measure(value)
            result = value.get("event", {}).get("tool_result")
            if isinstance(result, dict):
                result_count += 1
                output_bytes += result.get("output_bytes", 0)
        # This workload has one read per step. Completed v4 turns use normalized
        # conversation events instead of an embedded execution snapshot.
        if result_count > retained["tool_steps"]:
            retained.update(tool_steps=result_count, tool_output_bytes=output_bytes)
    try:
        result = json.loads((root / "stdout.json").read_text())
    except json.JSONDecodeError:
        result = {}
    calls = result.get("tool_calls", [])
    expected = (
        code == 0
        and count == args.steps + 1
        and result.get("final_output") == "LONG_TURN_COMPLETE"
        and len(calls) == args.steps
        and all(call.get("name") == "read_file" and call.get("status") == "success" for call in calls)
        and retained["tool_steps"] == args.steps
    )
    report = {"binary": binary, "binary_sha256": binary_sha256, "steps_requested": args.steps, "requests": count, "code": code, "completed": expected, "elapsed_seconds": round(time.monotonic() - started, 3), "peak_rss_kib": max((s["rss_kib"] for s in samples), default=0), "limit_mib": args.limit_mib, "retained": retained, "samples": samples}
    (root / "measurements.json").write_text(json.dumps(report, indent=2))
    print(json.dumps({k: v for k, v in report.items() if k != "samples"}, indent=2))
    return 0 if expected else 1


if __name__ == "__main__":
    raise SystemExit(main())

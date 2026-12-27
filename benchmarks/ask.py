#!/usr/bin/env python3
"""Measure Badger ask against a zero-delay localhost model (no credentials needed)."""

import argparse
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import math
import os
from pathlib import Path
import select
import statistics
import subprocess
import tempfile
import threading
import time


ANSWER = "benchmark-complete"
FIXTURE = "badger-benchmark-file-content"
PROMPTS = {False: "Return the fixed response.", True: "Read fixture.txt."}


class MockModel(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        last = request["messages"][-1]
        if self.path != "/v1/chat/completions" or not request.get("stream"):
            self.send_error(400, "Expected streaming chat completions")
            return
        if last["role"] == "tool" and last.get("tool_call_id") == "mock-read" and FIXTURE in last["content"]:
            delta, reason = {"content": ANSWER}, "stop"
        elif last == {"role": "user", "content": PROMPTS[False]}:
            delta, reason = {"content": ANSWER}, "stop"
        elif last == {"role": "user", "content": PROMPTS[True]}:
            delta = {"tool_calls": [{
                "index": 0, "id": "mock-read", "type": "function",
                "function": {"name": "read_file", "arguments": '{"path":"fixture.txt"}'},
            }]}
            reason = "tool_calls"
        else:
            self.send_error(400, "Unexpected prompt or tool result")
            return
        frames = [{"choices": [{"index": 0, "delta": d, "finish_reason": why}]}
                  for d, why in ((delta, None), ({}, reason))]
        body = ("".join(f"data: {json.dumps(frame)}\n\n" for frame in frames) + "data: [DONE]\n\n").encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def measure(binary, tool, port, root, env):
    with tempfile.TemporaryDirectory(dir=root) as work, tempfile.TemporaryFile() as stderr:
        (Path(work) / "fixture.txt").write_text(FIXTURE, encoding="utf-8")
        cmd = [binary, "ask", "--stream-json", "--provider", "custom", "--model", "local-mock",
               "--base-url", f"http://127.0.0.1:{port}/v1", "--api-key", "unused", PROMPTS[tool]]
        start = time.perf_counter()
        with subprocess.Popen(cmd, cwd=work, env=env, stdout=subprocess.PIPE, stderr=stderr) as proc:
            try:
                events, pending = [], b""
                while select.select([proc.stdout], [], [], max(0, start + 10 - time.perf_counter()))[0]:
                    chunk = os.read(proc.stdout.fileno(), 65536)
                    now = time.perf_counter()
                    if not chunk:
                        break
                    *lines, pending = (pending + chunk).split(b"\n")
                    events.extend((now, json.loads(line)) for line in lines)
                else:
                    raise TimeoutError("Timed out waiting for Badger stdout")
                status = proc.wait(timeout=max(0, start + 10 - time.perf_counter()))
                end = time.perf_counter()
            except BaseException:
                proc.kill()
                raise
        expected = ["tool", "delta", "done"] if tool else ["delta", "done"]
        if (status or pending or [event.get("type") for _, event in events] != expected
                or events[-2][1].get("text") != ANSWER or events[-1][1].get("response") != ANSWER):
            stderr.seek(0)
            raise RuntimeError(f"Badger exited {status}; events={events!r}; stderr={stderr.read()!r}")
        delta, done = events[-2][0], events[-1][0]
        return [(stamp - start) * 1000 for stamp in (delta, done, end)] + [(end - done) * 1000]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", nargs="+", type=Path, help="Path(s) to Badger binaries; runs are interleaved")
    parser.add_argument("--samples", type=int, default=50, help="Measured runs per binary and workload")
    args = parser.parse_args()
    if args.samples < 1:
        parser.error("--samples must be positive")
    cases = {(str(binary.resolve()), tool): [] for binary in args.binary for tool in PROMPTS}
    with tempfile.TemporaryDirectory(prefix="badger-bench-") as root, HTTPServer(("127.0.0.1", 0), MockModel) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        home = Path(root) / "home"
        home.mkdir()
        env = {"HOME": str(home), "PATH": os.defpath, "LC_ALL": "C", "TERM": "dumb", "NO_PROXY": "127.0.0.1"}
        try:
            for i in range(5 + args.samples):
                for binary, tool in (cases if i % 2 == 0 else reversed(cases)):
                    result = measure(binary, tool, server.server_port, root, env)
                    if i >= 5:
                        cases[binary, tool].append(result)
        finally:
            server.shutdown()
    for (binary, tool), runs in cases.items():
        print(f"{binary} ({'read_file' if tool else 'response only'}, n={len(runs)})")
        for label, column in zip(("first text", "done", "exit", "done to exit"), zip(*runs)):
            p95 = sorted(column)[math.ceil(len(column) * 0.95) - 1]
            print(f"  {label:12} {statistics.median(column):7.2f} ms p50  {p95:7.2f} ms p95")


if __name__ == "__main__":
    main()

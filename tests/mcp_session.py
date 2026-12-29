#!/usr/bin/env python3
"""MCP session regression: python3 -B tests/mcp_session.py zig-out/bin/badger."""

import argparse
from contextlib import contextmanager
import errno
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import pty
import re
import select
import signal
import tempfile
import threading
import time

from idle_composer_resize import FRAME_END, resize


TEMP_TOOL = "mcp__temporary__ping"
PERSISTENT_TOOLS = {"mcp__project__ping", "mcp__global__ping"}
PROMPT = "Call the temporary server's ping tool."
PROBE = "Check the tools in this session."
PONG = "fixture-mcp-pong"
DONE = "Fixture turn complete."
MISSING = "Temporary MCP tool was not offered to the model."
LEAKED = "Temporary MCP tool was offered in a different session."
PERSISTENT = "Only the persistent MCP tools were offered."


class Fixture(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path == "/mcp":
            method = request["method"]
            if method == "notifications/initialized":
                self.send_response(202)
                self.end_headers()
                return
            result = {
                "initialize": {"protocolVersion": "2025-03-26", "capabilities": {"tools": {}},
                               "serverInfo": {"name": "fixture", "version": "1"}},
                "tools/list": {"tools": [{"name": "ping", "description": "Return a fixture value",
                                          "inputSchema": {"type": "object", "properties": {}}}]},
                "resources/list": {"resources": []},
                "prompts/list": {"prompts": []},
                "tools/call": {"content": [{"type": "text", "text": PONG}]},
            }.get(method)
            if result is None or (method == "tools/call" and request["params"]["name"] != "ping"):
                self.send_error(400, "Unexpected MCP request")
                return
            self.reply("application/json", json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}))
            return

        if self.path != "/v1/chat/completions" or not request.get("stream"):
            self.send_error(400, "Expected streaming chat completions")
            return
        last = request["messages"][-1]
        reason = "stop"
        offered = {tool["function"]["name"] for tool in request.get("tools", [])}
        if last["role"] == "user" and last["content"] == PROMPT:
            if TEMP_TOOL not in offered:
                delta = {"content": MISSING}
            else:
                delta = {"tool_calls": [{"index": 0, "id": "mcp-fixture", "type": "function",
                                         "function": {"name": TEMP_TOOL, "arguments": "{}"}}]}
                reason = "tool_calls"
        elif last["role"] == "user" and last["content"] == PROBE:
            if TEMP_TOOL in offered:
                delta = {"content": LEAKED}
            elif PERSISTENT_TOOLS <= offered:
                delta = {"content": PERSISTENT}
            else:
                delta = {"content": "A persistent MCP tool is missing."}
        elif last["role"] == "tool" and PONG in last["content"]:
            delta = {"content": DONE}
        else:
            delta = {"content": "The model did not receive the fixture MCP result."}
        frames = [{"choices": [{"index": 0, "delta": value, "finish_reason": end}]}
                  for value, end in ((delta, None), ({}, reason))]
        self.reply("text/event-stream", "".join(f"data: {json.dumps(frame)}\n\n" for frame in frames) + "data: [DONE]\n\n")

    def reply(self, content_type, body):
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body.encode())))
        self.end_headers()
        self.wfile.write(body.encode())


class Terminal:
    def __init__(self, fd):
        self.fd = fd
        self.pending = bytearray()

    def read(self):
        try:
            return os.read(self.fd, 65536)
        except OSError as exc:
            if exc.errno != errno.EIO:
                raise
            return b""

    def expect(self, *alternatives):
        pattern = re.compile(b"|".join(re.escape(item.encode()) if isinstance(item, str) else item.pattern
                                       for item in alternatives))
        deadline = time.monotonic() + 5
        while not (match := pattern.search(self.pending)):
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not select.select([self.fd], [], [], remaining)[0]:
                break
            chunk = self.read()
            if not chunk:
                break
            self.pending.extend(chunk)
        assert match, f"Expected {alternatives!r}; recent PTY output: {self.pending[-2048:]!r}"
        self.pending = self.pending[match.end():]
        return match.group().decode()

    def send(self, text):
        os.write(self.fd, (text + "\r").encode())

    def command(self, text, *expected):
        self.send(text)
        result = self.expect(*expected)
        self.expect(FRAME_END)
        return result


@contextmanager
def interactive(binary, root, base_url, session):
    # Do not inherit user config, proxies, or credentials.
    env = {"HOME": str(root / "home"), "TMPDIR": str(root), "PATH": os.defpath, "TERM": "xterm-256color"}
    args = [str(binary), "--session", session, "--provider", "custom", "--base-url", f"{base_url}/v1",
            "--model", "local-mock", "--api-key", "fake-mcp-test-key"]
    pid, fd = pty.fork()
    if pid == 0:
        try:
            resize(0, 100)
            os.chdir(root / "workspace")
            os.execve(binary, args, env)
        except BaseException as exc:
            os.write(2, f"Cannot start Badger: {exc}\n".encode())
            os._exit(127)
    terminal = Terminal(fd)
    try:
        terminal.expect(FRAME_END)
        yield terminal
        terminal.send("/exit")
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            reaped, status = os.waitpid(pid, os.WNOHANG)
            if reaped:
                pid = None
                assert os.waitstatus_to_exitcode(status) == 0, status
                break
            if select.select([fd], [], [], 0.02)[0]:
                terminal.read()
        else:
            raise AssertionError("/exit did not stop Badger")
    finally:
        if pid is not None:
            os.kill(pid, signal.SIGKILL)
            os.waitpid(pid, 0)
        os.close(fd)


def check(binary, root, base_url):
    configs = [root / folder / ".badger/config.json" for folder in ("workspace", "home")]
    project_config, global_config = configs
    for path in configs:
        path.parent.mkdir(parents=True)
    project_config.write_text(json.dumps({"x-fixture": "project", "mcp_servers": [
        {"name": "project", "url": f"{base_url}/mcp"},
    ]}))
    global_config.write_text('{"x-fixture":"global"}\n')
    with interactive(binary, root, base_url, "mcp-session-fixture") as terminal:
        terminal.command(f"/mcp add --global global {base_url}/mcp", str(global_config))
        snapshot = [path.read_bytes() for path in configs]
        saved = json.loads(snapshot[1])
        assert saved["mcp_servers"][0]["name"] == "global"
        assert saved["x-fixture"] == "global"
        for text, expected in (
            ("/mcp", "MCP — manage servers"),
            ("", "MCP — transport"),
            ("", "MCP — server name"),
            ("temporary", "MCP — endpoint URL"),
            (f"{base_url}/mcp", "MCP — Authorization (optional)"),
            ("", "Connect for this session"),
        ):
            terminal.send(text)
            terminal.expect(expected)
        terminal.command("", "saved: session-only")
        terminal.command("/mcp list", TEMP_TOOL)
        actual = terminal.command(PROMPT, DONE, MISSING, "The model did not receive the fixture MCP result.")
        assert actual == DONE, actual
        assert [path.read_bytes() for path in configs] == snapshot, "Session-only activation changed config"

        terminal.command("/new", "New session:")
        assert_persistent_only(terminal, "/new")
        terminal.command(f"/mcp add --session project {base_url}/mcp", "A persistent MCP server with that name")
        terminal.command(f"/mcp add --no-save temporary {base_url}/mcp", "saved: session-only")
        terminal.command("/resume mcp-session-fixture", "Resumed session: mcp-session-fixture")
        assert_persistent_only(terminal, "/resume")

        # Replace the config file with a directory so saving fails even as root.
        global_config.unlink()
        global_config.mkdir()
        try:
            terminal.command(f"/mcp add --global temporary {base_url}/mcp", "session-only (save failed)")
            terminal.command("/mcp list", TEMP_TOOL)
            terminal.command("/new", "New session:")
            assert_persistent_only(terminal, "a failed config save followed by /new")
        finally:
            global_config.rmdir()
            global_config.write_bytes(snapshot[1])

    with interactive(binary, root, base_url, "mcp-fresh-fixture") as terminal:
        assert_persistent_only(terminal, "a fresh process")
    assert [path.read_bytes() for path in configs] == snapshot, "Session switches changed config"


def assert_persistent_only(terminal, stage):
    actual = terminal.command(PROBE, PERSISTENT, LEAKED, "A persistent MCP tool is missing.")
    assert actual == PERSISTENT, f"{stage}: {actual}"


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="badger-mcp-session-") as tmp:
        with ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as server:
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                check(args.binary.resolve(), Path(tmp), f"http://127.0.0.1:{server.server_port}")
            finally:
                server.shutdown()
                thread.join()
    print("Session-only MCP activation and isolation passed.")

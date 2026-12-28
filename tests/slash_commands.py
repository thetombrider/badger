#!/usr/bin/env python3
"""Smoke-test slash commands in a PTY: python3 tests/slash_commands.py zig-out/bin/badger."""

import argparse
import errno
import os
from pathlib import Path
import pty
import re
import select
import signal
import tempfile
import time

from idle_composer_resize import FRAME_END, resize


def check_commands(binary, root):
    home = root / "home"
    home.mkdir()
    work = root / "work"
    work.mkdir()
    # Isolate config and prevent credential-helper lookups. All endpoints are local.
    env = {"HOME": str(home), "TMPDIR": str(root), "PATH": str(home), "TERM": "xterm-256color"}
    argv = [str(binary), "--session", "slash-smoke", "--provider", "custom",
            "--base-url", "http://127.0.0.1:1/v1", "--model", "initial", "--api-key", "unused"]
    pid, fd = pty.fork()
    if pid == 0:
        try:
            resize(0, 100)
            os.chdir(work)
            os.execve(binary, argv, env)
        except BaseException as exc:
            os.write(2, f"Cannot start Badger: {exc}\n".encode())
            os._exit(127)

    pending = b""

    def read_chunk():
        try:
            return os.read(fd, 65536)
        except OSError as exc:
            if exc.errno != errno.EIO:  # Linux reports EIO when the slave closes.
                raise
            return b""

    def expect(pattern):
        nonlocal pending
        if isinstance(pattern, str):
            pattern = re.compile(re.escape(pattern.encode()))
        deadline = time.monotonic() + 5
        while not (match := pattern.search(pending)):
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not select.select([fd], [], [], remaining)[0]:
                break
            chunk = read_chunk()
            if not chunk:
                break
            pending += chunk
        if match is None:
            raise AssertionError(f"Did not see {pattern.pattern!r}; recent PTY output: {pending[-4096:]!r}")
        pending = pending[match.end():]

    def send(text):
        os.write(fd, text.encode())

    try:
        expect(FRAME_END)
        send("/new extra\r")
        expect("Usage: /new")
        expect(FRAME_END)
        send("/new\r")
        expect("New session:")
        expect(FRAME_END)
        send("/resume slash-smoke\r")
        expect("Resumed session: slash-smoke")
        expect(FRAME_END)

        send("/provider ollama http://127.0.0.1:1/v1 swapped\r")
        expect("Provider hot-swapped:")
        expect("swapped")
        expect(FRAME_END)
        send("/model\r")
        expect("Select model (ollama)")
        send("j\r")
        expect("Model hot-swapped to")
        expect("qwen2.5-coder:14b")
        expect(FRAME_END)

        send("/mcp\r")
        expect("MCP — manage servers")
        send("\r")
        expect("MCP — transport")
        send("\r")
        expect("MCP — server name")
        send("\x1b")
        expect(FRAME_END)
        send("/mcp list\r")
        expect("(no MCP servers connected)")
        expect(FRAME_END)

        send("/login\r")
        expect("Login — select provider")
        send("\x1b")
        expect(FRAME_END)
        send("/login openai\r")
        expect("Login — openai API Key")
        send("\x1b")
        expect(FRAME_END)
        send("/login ollama\r")
        expect("Ollama — Base URL (1/2)")
        send("\x15http://127.0.0.1:1/v1\r")  # Ctrl+U clears the prefilled value.
        expect("Ollama — Model (2/2)")
        send("\x15login-model\r")
        expect("Configured ollama")
        expect("login-model")
        expect(FRAME_END)
        assert "login-model" in (home / ".badger/config.json").read_text()

        send("/status\r")
        expect("Session")
        expect("slash-smoke")
        expect("Provider")
        expect("ollama (http://127.0.0.1:1/v1)")
        expect("Model")
        expect("login-model")
        expect(FRAME_END)

        send("/exit\r")
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            reaped, status = os.waitpid(pid, os.WNOHANG)
            if reaped:
                pid = None
                assert os.waitstatus_to_exitcode(status) == 0, status
                return
            if select.select([fd], [], [], 0.02)[0]:
                read_chunk()  # Drain the final composer redraws so the child can exit.
        raise AssertionError("/exit did not stop Badger")
    finally:
        if pid is not None:
            os.kill(pid, signal.SIGKILL)
            os.waitpid(pid, 0)
        os.close(fd)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="badger-slash-") as tmp:
        check_commands(args.binary.resolve(), Path(tmp))
    print("Slash dispatch, session switching, hot-swap, MCP cancellation, and local login passed.")

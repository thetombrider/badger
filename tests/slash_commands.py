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
    # Isolate config and make provider key checks use a fake key. No helper on PATH.
    env = {"HOME": str(home), "TMPDIR": str(root), "PATH": str(home), "TERM": "xterm-256color",
           "BADGER_API_KEY": "fake-slash-existing-key"}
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

    pending = bytearray()

    def read_chunk():
        try:
            return os.read(fd, 65536)
        except OSError as exc:
            if exc.errno != errno.EIO:  # Linux reports EIO when the slave closes.
                raise
            return b""

    def expect(pattern, *, timeout=5, overlap=None):
        nonlocal pending
        if isinstance(pattern, str):
            pattern = re.compile(re.escape(pattern.encode()))
        deadline = time.monotonic() + timeout
        start = 0
        while not (match := pattern.search(pending, start)):
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not select.select([fd], [], [], remaining)[0]:
                break
            chunk = read_chunk()
            if not chunk:
                break
            if overlap is not None:
                start = max(0, len(pending) - overlap)
            pending.extend(chunk)
        if match is None:
            raise AssertionError(f"Did not see {pattern.pattern!r}; recent PTY output: {pending[-4096:]!r}")
        matched = pending[:match.end()]
        pending = pending[match.end():]
        return matched

    def send(text):
        os.write(fd, text.encode())

    def send_long(text):
        # Each keystroke redraws the card. Drain the PTY while feeding the key
        # so neither side blocks waiting on the other's full buffer.
        nonlocal pending
        data = memoryview(text.encode())
        drained = bytearray()
        deadline = time.monotonic() + 10
        os.set_blocking(fd, False)
        try:
            while data:
                remaining = deadline - time.monotonic()
                assert remaining > 0, "Timed out entering the fake key"
                readable, writable, _ = select.select([fd], [fd], [], remaining)
                if readable:
                    try:
                        chunk = read_chunk()
                    except BlockingIOError:
                        pass
                    else:
                        assert chunk, "Badger exited while entering the fake key"
                        drained.extend(chunk)
                if writable:
                    try:
                        data = data[os.write(fd, data[:128]):]
                    except BlockingIOError:
                        pass
        finally:
            os.set_blocking(fd, True)
        pending += drained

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

        # This directory blocks auth.json replacement but leaves config.json writable.
        # A long fake key also cannot be written by macOS security -i.
        auth_path = home / ".badger/auth.json"
        auth_path.mkdir()
        fake_key = "fake-slash-login-" + "k" * 2050
        for preset, prompts, success in (
            ("openai", [("Login — openai API Key", None)], "Logged in to"),
            ("azure-foundry", [("Endpoint URL (1/4)", "http://127.0.0.1:1/v1"),
                               ("Deployment / Model (2/4)", "azure-login-fixture"),
                               ("API Version (3/4)", "2024-10-21"), ("API Key (4/4)", None)],
             "Configured azure-foundry"),
            ("custom", [("Base URL (1/3)", "http://127.0.0.1:1/v1"),
                        ("Model (2/3)", "custom-login-fixture"), ("API Key (3/3)", None)],
             "Configured custom provider"),
        ):
            send(f"/login {preset}\r")
            for prompt, value in prompts:
                expect(prompt)
                if value is not None:
                    send(f"\x15{value}\r")
            send_long(fake_key + "\r")
            # Stop on either the truthful warning or the old success so a regression fails fast.
            outcome = re.compile(rb"Could not save the API key|" + re.escape(success.encode()))
            result = (expect(outcome, timeout=15, overlap=128) + expect(FRAME_END)).decode(errors="replace")
            assert f"Could not save the API key for {preset}" in result, f"Missing {preset} save warning"
            assert "The new key is active in this session" in result
            assert "A future session may still use the previous key" in result
            assert success not in result and "key saved to" not in result and "key in " not in result
            assert "fake-slash-login-" not in result, "Login printed the test credential"
            assert auth_path.is_dir(), "Login replaced the blocked credential path"
            send("/status\r")
            expect("Provider")
            expect(f"{preset} (")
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
    print("Slash dispatch, session switching, hot-swap, MCP cancellation, and login save-failure reporting passed.")

#!/usr/bin/env python3
"""Check startup hook interruption: python3 tests/shell_hook_interrupt.py zig-out/bin/badger."""

import argparse
import errno
import fcntl
import json
import os
from pathlib import Path
import pty
import select
import shlex
import signal
import sys
import tempfile
import termios
import time


def until(check, failure):
    deadline = time.monotonic() + 5
    while not (result := check()):
        if time.monotonic() >= deadline:
            raise AssertionError(failure)
        time.sleep(0.01)
    return result


def check_interrupt(binary, root):
    home = root / "home"
    home.mkdir()
    work = root / "work"
    manifest = work / ".badger/plugins/interrupt-test/plugin.json"
    manifest.parent.mkdir(parents=True)
    fixture = root / "hold-lock.py"
    fixture.write_text('''
import fcntl, os, signal, time
from pathlib import Path

signal.signal(signal.SIGINT, signal.SIG_IGN)
signal.signal(signal.SIGHUP, signal.SIG_IGN)
with open("hook.lock", "w") as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    Path("ready").write_text(str(os.getpgrp()))
    deadline = time.monotonic() + 20
    while not Path("release").exists() and time.monotonic() < deadline:
        time.sleep(0.01)
''')
    # Wait in the shell so the fixture runs as a descendant, not the group leader.
    command = f"{shlex.join([sys.executable, str(fixture)])} & wait"
    manifest.write_text(json.dumps({"name": "interrupt-test", "hooks": [
        {"event": "session_start", "command": command},
    ]}))
    env = {"HOME": str(home), "TMPDIR": str(root), "PATH": os.defpath, "TERM": "xterm-256color"}
    argv = [str(binary), "--provider", "custom", "--model", "hook-test", "--api-key", "unused",
            "--base-url", "http://127.0.0.1:1/v1"]
    pid, fd = pty.fork()
    if pid == 0:
        try:
            os.chdir(work)
            assert os.tcgetpgrp(0) == os.getpgrp(), "test child must own its PTY foreground"
            tty = termios.tcgetattr(0)
            tty[3] |= termios.ISIG
            tty[6][termios.VINTR] = b"\x03"
            termios.tcsetattr(0, termios.TCSANOW, tty)
            os.execve(binary, argv, env)
        except BaseException as exc:
            os.write(2, f"Cannot start Badger: {exc}\n".encode())
            os._exit(127)

    ready = work / "ready"
    reaped = False

    def poll_exit():
        # Drain terminal output so the session leader can finish exiting.
        if select.select([fd], [], [], 0)[0]:
            try:
                os.read(fd, 4096)
            except OSError as exc:
                if exc.errno != errno.EIO:
                    raise
        result = os.waitpid(pid, os.WNOHANG)
        return result if result[0] else None

    try:
        hook_pgid = until(lambda: ready.read_text() if ready.exists() else "",
                          "startup hook did not become ready")
        assert int(hook_pgid) != pid, "hook did not run in a separate process group"

        with (work / "hook.lock").open("r+") as lock:
            def lock_released():
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    return True
                except BlockingIOError:
                    return False

            assert not lock_released(), "hook descendant was not running before Ctrl-C"
            os.write(fd, b"\x03")
            status = until(poll_exit, "Badger did not exit after Ctrl-C")
            reaped = True
            assert os.waitstatus_to_exitcode(status[1]) == -signal.SIGINT, status
            until(lock_released, "hook descendant survived Ctrl-C")
    finally:
        # Let the fixture stop on its own even when testing a broken build. The
        # only PID we may signal is our own direct child, while still unreaped.
        (work / "release").touch()
        try:
            if not reaped:
                try:
                    os.kill(pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                until(poll_exit, "could not reap the Badger test child")
        finally:
            os.close(fd)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="badger-hook-interrupt-") as root:
        check_interrupt(args.binary.resolve(), Path(root))
    print("Ctrl-C stopped Badger and its startup hook descendants.")


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""Check idle composer reflow: python3 tests/idle_composer_resize.py zig-out/bin/badger."""

import argparse
import errno
import fcntl
import os
from pathlib import Path
import pty
import re
import select
import signal
import struct
import tempfile
import termios
import time


CSI = re.compile(rb"\x1b\[[0-?]*[ -/]*[@-~]")
# The composer ends each frame by moving back up from its footer to the cursor.
FRAME_END = re.compile(rb"\x1b\[\d+A\r\x1b\[(\d+)G")


def resize(fd, width):
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 24, width, 0, 0))


class Composer:
    def __init__(self, fd):
        self.fd = fd
        self.pending = b""

    def expect(self, stage, width, lines, cursor_col):
        rule = "  " + "─" * (width - 4)
        panel = "\n".join([rule, *("  ┃ " + line for line in lines), rule]) + "\n"
        deadline = time.monotonic() + 5
        output = b""
        while True:
            while end := FRAME_END.search(self.pending):
                frame, self.pending = self.pending[:end.end()], self.pending[end.end():]
                text = CSI.sub(b"", frame).replace(b"\r\n", b"\n").decode("utf-8", "replace")
                if panel in text and int(end[1]) == cursor_col:
                    return
                output = (output + frame)[-4096:]
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not select.select([self.fd], [], [], remaining)[0]:
                reason = "timed out"
                break
            try:
                chunk = os.read(self.fd, 65536)
            except OSError as exc:
                if exc.errno != errno.EIO:  # Linux reports EIO when the slave closes.
                    raise
                chunk = b""
            if not chunk:
                reason = "PTY closed"
                break
            self.pending += chunk
        raise AssertionError(f"{stage}: {reason} waiting for {width}-column composer with "
                             f"draft rows {lines!r} and cursor column {cursor_col}; "
                             f"recent PTY output: {(output + self.pending)[-4096:]!r}")


def check_resize(binary, root):
    home = root / "home"
    home.mkdir()
    work = root / "work"
    work.mkdir()
    env = {"HOME": str(home), "TMPDIR": str(root), "PATH": os.defpath, "TERM": "xterm-256color"}
    # No submission or startup prompt. Even with an accidental request, the
    # provider points to loopback and does not use real credentials.
    argv = [str(binary), "--provider", "custom", "--model", "resize-test", "--api-key", "unused",
            "--base-url", "http://127.0.0.1:1/v1"]

    wide, narrow, wider = 80, 32, 96
    pid, fd = pty.fork()
    if pid == 0:
        try:
            resize(0, wide)
            os.chdir(work)
            os.execve(binary, argv, env)
        except BaseException as exc:
            os.write(2, f"Cannot start Badger: {exc}\n".encode())
            os._exit(127)

    try:
        composer = Composer(fd)
        composer.expect("startup", wide, [""], 5)
        draft = "idle-resize-draft-0123456789-ABCDEFGHIJKLMNOPQRSTUVWXYZ"
        os.write(fd, draft.encode())
        composer.expect("draft entered", wide, [draft], 5 + len(draft))

        # Only the PTY dimensions change until both resize redraws are observed.
        split = narrow - 4
        resize(fd, narrow)
        composer.expect("idle shrink", narrow, [draft[:split], draft[split:]], 5 + len(draft) - split)
        resize(fd, wider)
        composer.expect("idle expansion", wider, [draft], 5 + len(draft))

        # Editing after the resize verifies the draft is still in the input buffer.
        os.write(fd, b"!")
        composer.expect("draft edited after resize", wider, [draft + "!"], 6 + len(draft))
    finally:
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        os.waitpid(pid, 0)
        os.close(fd)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="badger-resize-") as root:
        check_resize(args.binary.resolve(), Path(root))
    print("Idle composer resized in both directions and preserved the draft.")


if __name__ == "__main__":
    main()

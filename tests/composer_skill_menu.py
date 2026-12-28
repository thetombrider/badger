#!/usr/bin/env python3
"""Check skill menu redraws: python3 tests/composer_skill_menu.py zig-out/bin/badger."""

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

from idle_composer_resize import CSI, FRAME_END, resize


VERTICAL = re.compile(rb"\n|\x1b\[(\d+)([AB])")


class Viewport:
    def __init__(self, fd):
        self.fd = fd
        self.pending = b""
        self.row = 1

    def expect(self, draft, *, menu):
        deadline = time.monotonic() + 5
        while True:
            while end := FRAME_END.search(self.pending):
                frame, self.pending = self.pending[:end.end()], self.pending[end.end():]
                # Track rows for this fixture. The rendered lines fit the PTY's
                # width, so only line feeds and relative cursor moves affect rows.
                for step in VERTICAL.finditer(frame[:end.start()]):
                    if step[0] == b"\n":
                        self.row = min(24, self.row + 1)
                    elif step[2] == b"A":
                        self.row = max(1, self.row - int(step[1]))
                    else:
                        self.row = min(24, self.row + int(step[1]))
                footer = self.row
                self.row = max(1, self.row - int(VERTICAL.match(end[0])[1]))
                plain = CSI.sub(b"", frame).decode()
                if f"  ┃ {draft}" in plain.splitlines() and ("Skills ($)" in plain) == menu:
                    return footer
            remaining = deadline - time.monotonic()
            assert remaining > 0 and select.select([self.fd], [], [], remaining)[0], (
                f"Timed out waiting for draft {draft!r}, menu={menu}")
            try:
                chunk = os.read(self.fd, 65536)
            except OSError as exc:
                if exc.errno != errno.EIO:
                    raise
                chunk = b""
            assert chunk, "Badger exited before drawing the expected frame"
            self.pending += chunk


def check_menu(binary, root):
    work = root / "work"
    work.mkdir()
    home = root / "home"
    skills = home / ".agents" / "skills"
    for name in ("detailed-one", "detailed-two", "short"):
        path = skills / name / "SKILL.md"
        path.parent.mkdir(parents=True)
        description = "description: " + "long description " * 22 + "\n" if name != "short" else ""
        path.write_text(f"---\n{description}---\nSkill body\n")
    env = {"HOME": str(home), "TMPDIR": str(root), "PATH": os.defpath, "TERM": "xterm-256color"}
    argv = [str(binary), "--provider", "custom", "--model", "skills-test", "--api-key", "unused",
            "--base-url", "http://127.0.0.1:1/v1"]

    pid, fd = pty.fork()
    if pid == 0:
        try:
            resize(0, 80)
            os.chdir(work)
            os.execve(binary, argv, env)
        except BaseException as exc:
            os.write(2, f"Cannot start Badger: {exc}\n".encode())
            os._exit(127)

    try:
        viewport = Viewport(fd)
        viewport.expect("", menu=False)
        os.write(fd, b"$")
        tall_footer = viewport.expect("$", menu=True)
        tall_cursor = viewport.row
        assert tall_footer == 24, f"Fixture must scroll the menu to the bottom, got row {tall_footer}"
        os.write(fd, b"short")
        short_footer = viewport.expect("$short", menu=True)
        assert short_footer == tall_footer, f"Menu shrink moved the footer from row {tall_footer} to {short_footer}"
        assert viewport.row > tall_cursor, "Composer did not move down as the menu shrank"
        os.write(fd, b"\x1b")
        closed_footer = viewport.expect("$short", menu=False)
        assert closed_footer == tall_footer, f"Closing the menu moved the footer to row {closed_footer}"
        os.write(fd, b"\x7f" * len("short"))
        assert viewport.expect("$", menu=True) == tall_footer
        assert viewport.row == tall_cursor, "Reopening the tall menu did not restore the cursor row"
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
    with tempfile.TemporaryDirectory(prefix="badger-skill-menu-") as root:
        check_menu(args.binary.resolve(), Path(root))
    print("Skill menu filtering and dismissal preserve the footer position.")


if __name__ == "__main__":
    main()

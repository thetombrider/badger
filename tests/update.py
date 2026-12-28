#!/usr/bin/env python3
"""Offline updater integration test: python3 tests/update.py zig-out/bin/badger."""

import fcntl
import os
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
BADGER = Path(sys.argv[1]).resolve(strict=True)
INTERRUPTIONS_ONLY = sys.argv[2:] == ["--interruptions-only"]
URL = "https://github.com/thetombrider/badger.git"
GIT = shutil.which("git")
ZIG = shutil.which("zig")
assert GIT and ZIG, "Git and Zig are required"


def fixture_tool(path, source):
    path.write_text(f"#!{sys.executable}\n" + source)
    path.chmod(0o700)


def wait_for(predicate):
    deadline = time.monotonic() + 15
    while not predicate():
        assert time.monotonic() < deadline, "Timed out waiting for fixture"
        time.sleep(0.02)


if sys.platform == "linux":
    # Reap the orphaned build ourselves, even in containers where PID 1 does not.
    import ctypes
    assert ctypes.CDLL(None).prctl(36, 1, 0, 0, 0) == 0  # PR_SET_CHILD_SUBREAPER


with tempfile.TemporaryDirectory(prefix="badger-update-test-") as tmp:
    tmp = Path(tmp)
    repo = tmp / "repository"
    home = tmp / "test home"
    tools = tmp / "tools"
    repo.mkdir()
    home.mkdir()
    tools.mkdir()
    for name in ("src", "tests"):
        shutil.copytree(ROOT / name, repo / name)
    for name in ("build.zig", "build.zig.zon"):
        shutil.copyfile(ROOT / name, repo / name)

    # Pause only the fixture binaries, at the exact pre-lock race window.
    update = repo / "src" / "update.zig"
    code = update.read_text()
    lock_line = "    const lock = lockInstall(io, bin)"
    assert code.count(lock_line) == 1
    update.write_text(code.replace(lock_line, '''\
    if (env.get("TEST_PAUSE_BEFORE_LOCK") != null) {
        try Io.File.stdout().writeStreamingAll(io, "ready\\n");
        var buf: [1]u8 = undefined;
        var input = Io.File.stdin().reader(io, &buf);
        _ = try input.interface.takeByte();
    }
''' + lock_line))

    # Intercept only the network clone. Use real Git for all object, checkout,
    # and ancestry operations against the local fixture, never GitHub.
    fixture_tool(tools / "git", f"""\
import os, sys
args = sys.argv[1:]
assert 'GIT_DIR' not in os.environ
if 'clone' in args:
    assert args[-2:] == [{URL!r}, 'source'], args
    if os.environ.get('TEST_FAIL_FETCH'):
        sys.exit(1)
    args[-2] = {repo.as_uri()!r}
    args[:args.index('clone')] += ['-c', 'protocol.file.allow=always']
os.execv({GIT!r}, [{GIT!r}, *args])
""")
    fixture_tool(tools / "zig", f"""\
import os, sys, time
from pathlib import Path
if os.environ.get('TEST_HOLD_BUILD'):
    stage = Path.cwd().parent
    control = Path(os.environ['TEST_HOLD_BUILD'])
    ready = control / 'building.tmp'
    ready.write_text(f'{{os.getpid()}}\\n{{os.getpgrp()}}\\n{{stage}}')
    # Do not keep Badger's capture pipes open for the lifetime of the build.
    os.close(1)
    os.close(2)
    ready.rename(control / 'building')
    for _ in range(1500):
        if (control / 'release').exists():
            assert (stage / 'source').is_dir()
            (control / 'released').touch()
            sys.exit(0)
        time.sleep(0.02)
    sys.exit(1)
if os.environ.get('TEST_FAIL_BUILD'):
    sys.exit(1)
if os.environ.get('TEST_BAD_ARTIFACT'):
    binary = Path(sys.argv[sys.argv.index('--prefix') + 1]) / 'bin' / 'badger'
    binary.parent.mkdir(parents=True)
    binary.write_text('#!' + sys.executable + '\\nprint("badger 0.1.0")\\n')
    binary.chmod(0o700)
    sys.exit(0)
os.execv({ZIG!r}, [{ZIG!r}, *sys.argv[1:]])
""")

    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    env.update(HOME=str(home), XDG_CONFIG_HOME=str(home / ".config"))
    env["PATH"] = str(tools) + os.pathsep + env["PATH"]

    def git(*args):
        return subprocess.check_output([GIT, *args], cwd=repo, env=env, text=True).strip()

    git("init", "--quiet", "--initial-branch=main")
    git("config", "user.name", "Badger Test")
    git("config", "user.email", "test@example.com")
    git("config", "commit.gpgsign", "false")
    git("add", ".")
    git("commit", "--quiet", "-m", "Initial fixture")
    first = git("rev-parse", "HEAD")
    installed = home / ".badger" / "bin" / "badger"

    def call(exe, *args, contains, status=0, **extra_env):
        p = subprocess.run(
            [str(exe), *args], cwd=tmp, env=env | extra_env,
            capture_output=True, text=True, timeout=180,
        )
        assert p.returncode == status and contains in p.stdout + p.stderr, p
        return p.stdout

    def group_gone(pgid):
        try:
            os.killpg(pgid, 0)
        except ProcessLookupError:
            return True
        return False

    def wait_for_build_exit(pid, pgid):
        if sys.platform == "linux":
            wait_for(lambda: os.waitpid(pid, os.WNOHANG)[0] == pid)
        wait_for(lambda: group_gone(pgid))

    def interrupt_build(args, name, sig):
        control = tmp / name
        control.mkdir()
        with subprocess.Popen(
            args, cwd=tmp,
            env=env | {"TEST_HOLD_BUILD": str(control)}, start_new_session=True,
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        ) as proc:
            try:
                wait_for((control / "building").exists)
                pid, pgid, stage = (control / "building").read_text().splitlines()
                pid, pgid, stage = int(pid), int(pgid), Path(stage)
                if sig == signal.SIGINT:
                    # Deliver the signal a terminal sends to its foreground job.
                    os.killpg(proc.pid, sig)
                    assert proc.wait(timeout=5) == -sig
                    assert pgid == proc.pid, "Ctrl-C did not reach the build's process group"
                    wait_for_build_exit(pid, pgid)
                else:
                    # A process-only SIGKILL cannot be forwarded. A retry must
                    # leave the build's stage alone, even after the lock is free.
                    proc.kill()
                    assert proc.wait(timeout=5) == -sig
                    call(*args, contains="Could not fetch", status=1, TEST_FAIL_FETCH="1")
                    assert (stage / "source").is_dir()
                    (control / "release").touch()
                    wait_for_build_exit(pid, pgid)
                    assert (control / "released").is_file()
            finally:
                if proc.poll() is None:
                    proc.kill()
                (control / "release").touch()
        assert stage.is_dir()
        return stage

    def check_staging_cleanup(args):
        cancelled = interrupt_build(args, "cancelled", signal.SIGINT)
        stage = interrupt_build(args, "orphaned", signal.SIGKILL)
        assert not cancelled.exists()

        unrelated = installed.parent / ".update-not-a-stage"
        unmarked = installed.parent / (".update-" + "a" * 32)
        linked = installed.parent / (".update-" + "b" * 32)
        linked_marker = installed.parent / (".update-" + "c" * 32)
        file = installed.parent / (".update-" + "d" * 32)
        locked_stage = installed.parent / (".update-" + "e" * 32)
        for path in (unrelated, unmarked, linked_marker, locked_stage):
            path.mkdir()
        (unrelated / ".badger-stage").touch()
        linked.symlink_to(unrelated, target_is_directory=True)
        (linked_marker / ".badger-stage").symlink_to(unrelated / ".badger-stage")
        file.touch()
        (stage / "outside").symlink_to(unrelated, target_is_directory=True)
        # An empty marker proves no spawn only if the lease can be locked.
        with (locked_stage / ".badger-stage").open("wb") as lease:
            fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
            call(*args, contains="Could not fetch", status=1, TEST_FAIL_FETCH="1")
            assert (locked_stage / ".badger-stage").is_file()
        call(*args, contains="Could not fetch", status=1, TEST_FAIL_FETCH="1")
        assert not stage.exists() and not locked_stage.exists()
        assert (unrelated / ".badger-stage").is_file()
        assert unmarked.is_dir() and linked.is_symlink() and file.is_file()
        assert (linked_marker / ".badger-stage").is_symlink()
        preserved = {unrelated, unmarked, linked, linked_marker, file}
        assert set(installed.parent.glob(".update-*")) == preserved
        return preserved

    if INTERRUPTIONS_ONLY:
        check_staging_cleanup([str(BADGER), "update", "--install"])
        assert not installed.exists()
        print("Offline update interruption tests passed")
        sys.exit(0)

    call(BADGER, "update", "--help", contains="badger update")
    call(BADGER, "update", contains="not a managed install", status=1)
    assert not installed.parent.exists()
    installed.parent.mkdir(parents=True)
    installed.symlink_to(tmp / "missing")
    call(BADGER, "update", "--install", contains="already exists", status=1)
    assert installed.is_symlink()
    installed.unlink()
    call(BADGER, "update", "--install", contains=f"({first})", GIT_DIR="invalid")
    call(installed, "--version", contains=f"(commit {first})")
    outside = shutil.copy2(installed, tmp / "other-badger")
    call(outside, "update", contains="not a managed install", status=1)
    with (installed.parent / ".update.lock").open("r+b") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        call(installed, "update", contains="update is in progress", status=1)
    call(installed, "update", contains="already up to date", TEST_FAIL_BUILD="1")
    before = installed.read_bytes()

    os.chmod(installed.parent, 0o770)
    try:
        call(installed, "update", contains="group- or world-writable", status=1)
        assert installed.read_bytes() == before
    finally:
        os.chmod(installed.parent, 0o700)

    git("config", "--global", "url.git@github.com:.insteadOf", "https://github.com/")
    call(installed, "update", contains="SSH rewrites are unsupported", status=1)
    assert installed.read_bytes() == before
    git("config", "--global", "--add", f"url.{URL}.insteadOf", URL)
    call(installed, "update", contains="already up to date", TEST_FAIL_BUILD="1")
    assert git("ls-remote", "--get-url", "https://github.com/example/other.git") == "git@github.com:example/other.git"

    git("commit", "--quiet", "--allow-empty", "-m", "Update fixture")
    second = git("rev-parse", "HEAD")
    call(installed, "update", contains="Could not fetch", status=1, TEST_FAIL_FETCH="1")
    call(installed, "update", contains="Could not build", status=1, TEST_FAIL_BUILD="1")
    call(installed, "update", contains="did not pass verification", status=1, TEST_BAD_ARTIFACT="1")
    assert installed.read_bytes() == before
    assert not list(installed.parent.glob(".update-*"))
    preserved = check_staging_cleanup([str(installed), "update"])
    assert installed.read_bytes() == before

    # Start A on the old image. B replaces the executable before A takes the lock.
    with subprocess.Popen(
        [str(installed), "update"], cwd=tmp, env=env | {"TEST_PAUSE_BEFORE_LOCK": "1"},
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    ) as stale:
        try:
            assert select.select([stale.stdout], [], [], 15)[0]
            assert stale.stdout.readline() == b"ready\n"
            call(installed, "update", contains=f"({second})")
            call(installed, "--version", contains=f"(commit {second})")
            after = installed.read_bytes()
            assert after != before
            git("reset", "--hard", first)
            _, stderr = stale.communicate(input=b"x", timeout=15)
            assert stale.returncode == 1 and b"installed binary changed" in stderr, stderr
            assert installed.read_bytes() == after
        finally:
            if stale.poll() is None:
                stale.kill()

    call(installed, "update", contains="does not contain the installed commit", status=1)
    assert installed.read_bytes() == after
    assert set(installed.parent.glob(".update-*")) == preserved

print("Offline update integration test passed")

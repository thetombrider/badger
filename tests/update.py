#!/usr/bin/env python3
"""Offline updater integration test: python3 tests/update.py zig-out/bin/badger."""

import fcntl
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
BADGER = Path(sys.argv[1]).resolve(strict=True)
URL = "https://github.com/thetombrider/badger.git"
GIT = shutil.which("git")
ZIG = shutil.which("zig")
assert GIT and ZIG, "Git and Zig are required"


def fixture_tool(path, source):
    path.write_text(f"#!{sys.executable}\n" + source)
    path.chmod(0o700)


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
import os, sys
from pathlib import Path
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

    git("commit", "--quiet", "--allow-empty", "-m", "Update fixture")
    second = git("rev-parse", "HEAD")
    call(installed, "update", contains="Could not fetch", status=1, TEST_FAIL_FETCH="1")
    call(installed, "update", contains="Could not build", status=1, TEST_FAIL_BUILD="1")
    call(installed, "update", contains="did not pass verification", status=1, TEST_BAD_ARTIFACT="1")
    assert installed.read_bytes() == before
    assert not list(installed.parent.glob(".update-*"))
    call(installed, "update", contains=f"({second})")
    call(installed, "--version", contains=f"(commit {second})")
    assert installed.read_bytes() != before

    git("reset", "--hard", first)
    call(installed, "update", contains="does not contain the installed commit", status=1)
    call(installed, "--version", contains=f"(commit {second})")
    assert not list(installed.parent.glob(".update-*"))

print("Offline update integration test passed")

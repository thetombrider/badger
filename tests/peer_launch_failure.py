#!/usr/bin/env python3
"""Check peer startup and cleanup with fake terminal launchers."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest


SESSION = "peer-launch-failure"
PEER = "reviewer"


class PeerLaunchFailureTests(unittest.TestCase):
    def setUp(self):
        self.repo = Path(self.enterContext(tempfile.TemporaryDirectory(prefix="badger-peer-launch-")))
        home = self.repo / "home"
        home.mkdir()
        self.launcher = self.repo / "rex"
        self.env = {"HOME": str(home), "PATH": f"{self.repo}{os.pathsep}{os.defpath}",
                    "REX_BLOCK": "test", "TERM": "dumb", "LC_ALL": "C"}

    def command(self, *args):
        return [self.binary, *args, "--session", SESSION, "--json"]

    def spawn_command(self, *args):
        return self.command("spawn", PEER, "--pane", "--shared", "--task", "test", *args)

    def fake_launcher(self, script):
        self.launcher.write_text(f"#!/bin/sh\n{script}\n")
        self.launcher.chmod(0o700)

    def peers(self):
        listing = subprocess.check_output(self.command("ls"), cwd=self.repo, env=self.env,
                                          text=True, timeout=5)
        return json.loads(listing)["peers"]

    @property
    def meta(self):
        return self.repo / ".badger" / "sessions" / SESSION / "bus" / "peers" / f"{PEER}.json"

    def wait(self, target=PEER, until="done"):
        return subprocess.run(
            self.command("wait", target, "--until", until, "--timeout-ms", "0"),
            cwd=self.repo, env=self.env, capture_output=True, text=True, timeout=5,
        )

    def git(self, *args):
        return subprocess.check_output(["git", *args], cwd=self.repo, env=self.env, text=True, timeout=5)

    def init_repo(self):
        self.env["GIT_CONFIG_NOSYSTEM"] = "1"
        self.git("init", "-q")
        self.git("-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                 "commit", "-qm", "Fixture", "--allow-empty")

    @property
    def workspace(self):
        return self.meta.parents[2] / "worktrees" / PEER

    def capture_worker(self, worktree=False):
        if worktree:
            self.init_repo()
        self.fake_launcher("""\
while [ "$#" -gt 0 ] && [ "$1" != -- ]; do shift; done
[ "$#" -gt 1 ] || exit 2
shift
printf '%s\\000' "$@" > worker-argv""")
        workspace = ("--worktree",) if worktree else ()
        result = subprocess.run(self.spawn_command("--provider", "ollama", *workspace), cwd=self.repo,
                                env=self.env, capture_output=True, text=True, timeout=8)
        self.assertEqual(result.returncode, 0, result.stderr)
        # The pane startup prompt is one argument, even when it contains newlines.
        return (self.repo / "worker-argv").read_bytes().decode().removesuffix("\0").split("\0")

    def wait_for_file(self, path):
        deadline = time.monotonic() + 4
        while not path.exists():
            self.assertLess(time.monotonic(), deadline, f"Timed out waiting for {path.name}")
            time.sleep(0.01)

    def stop_clean(self, *, json_output=True):
        argv = self.command("stop", PEER, "--clean")
        if not json_output:
            argv.pop()
        result = subprocess.run(argv, cwd=self.repo, env=self.env,
                                capture_output=True, text=True, timeout=5)
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout) if json_output else result.stdout

    def install_blocking_plugin(self, workspace):
        plugin = workspace / ".badger" / "plugins" / "blocking"
        plugin.mkdir(parents=True)
        started = plugin / "initialize-started"
        release = plugin / "initialize-release"
        script = plugin / "plugin.py"
        script.write_text(f"""\
import json, pathlib, sys, time
request = json.loads(input())
assert request['method'] == 'initialize'
pathlib.Path({str(started)!r}).touch()
deadline = time.monotonic() + 10
while not pathlib.Path({str(release)!r}).exists():
    if time.monotonic() >= deadline:
        sys.exit(1)
    time.sleep(0.01)
print(json.dumps(dict(jsonrpc='2.0', id=request['id'], result={{}})), flush=True)
sys.stdin.read()
""")
        (plugin / "plugin.json").write_text(json.dumps({"entry": [sys.executable, str(script)]}))
        return started, release

    def check_live_startup(self, stop=False):
        argv = self.capture_worker(worktree=stop)
        workspace = Path(self.peers()[0]["worktree"]) if stop else self.repo
        started, release = self.install_blocking_plugin(workspace)
        # Drop the task in the success case: registration does not need a model request.
        with subprocess.Popen(argv if stop else argv[:-1], cwd=workspace, env=self.env,
                              stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, text=True) as proc:
            try:
                self.wait_for_file(started)
                # Simulate being past the unclaimed deadline without sleeping 15s.
                os.utime(self.meta, (1, 1))
                self.assertIsNone(proc.poll())
                self.assertEqual(json.loads(self.meta.read_text())["startup_pid"], proc.pid)
                for target in (PEER, "all"):
                    result = self.wait(target)
                    self.assertEqual(result.returncode, 124, (result.stdout, result.stderr))
                self.assertEqual([(p["pid"], p["status"]) for p in self.peers()], [(0, "running")])
                if stop:
                    for _ in range(2):
                        result = self.stop_clean()
                        self.assertEqual(result["stopped"], 0)
                        self.assertEqual(result["cleaned_worktrees"], 0)
                        self.assertEqual(result["deferred_worktrees"], 1)
                        self.assertTrue(workspace.is_dir())
                    self.assertIn("1 worktree cleanup deferred", self.stop_clean(json_output=False))
                    self.assertTrue(workspace.is_dir())
                    self.assertEqual(self.wait().returncode, 0)
                release.touch()
                _, stderr = proc.communicate(timeout=5)
                if stop:
                    self.assertNotEqual(proc.returncode, 0)
                    self.assertIn("PeerStartupUnavailable", stderr)
                    self.assertEqual(self.peers()[0]["pid"], 0)
                    result = self.stop_clean()
                    self.assertEqual(result["cleaned_worktrees"], 1)
                    self.assertEqual(result["deferred_worktrees"], 0)
                    self.assertFalse(workspace.exists())
                else:
                    self.assertEqual(proc.returncode, 0, stderr)
                    self.assertEqual(self.peers()[0]["pid"], proc.pid)
                    self.assertEqual(self.wait().returncode, 0)
            finally:
                if proc.poll() is None:
                    if release.parent.exists():
                        release.touch()
                    proc.kill()

    def test_live_worker_can_register_after_unclaimed_deadline(self):
        self.check_live_startup()

    def test_stop_clean_protects_claimed_worktree_until_startup_exits(self):
        self.check_live_startup(stop=True)

    def test_stop_clean_removes_unclaimed_worktree_and_rejects_delayed_worker(self):
        argv = self.capture_worker(worktree=True)
        workspace = Path(self.peers()[0]["worktree"])
        self.assertTrue(workspace.is_dir())
        self.assertIn(f"worktree {workspace}", self.git("worktree", "list", "--porcelain").splitlines())
        self.assertNotIn("startup_pid", json.loads(self.meta.read_text()))

        result = self.stop_clean()
        self.assertEqual(result["stopped"], 0)
        self.assertEqual(result["cleaned_worktrees"], 1)
        self.assertFalse(workspace.exists())
        self.assertNotIn(f"worktree {workspace}", self.git("worktree", "list", "--porcelain").splitlines())
        self.assertEqual(self.wait().returncode, 0)
        delayed = subprocess.run(argv, cwd=self.repo, env=self.env, stdin=subprocess.DEVNULL,
                                 capture_output=True, text=True, timeout=5)
        self.assertNotEqual(delayed.returncode, 0)
        self.assertIn("PeerStartupUnavailable", delayed.stderr)

    def test_repeated_stop_clean_is_a_noop_after_removal(self):
        self.capture_worker(worktree=True)
        self.assertEqual(self.stop_clean()["cleaned_worktrees"], 1)
        self.assertFalse(self.workspace.exists())
        retry = self.stop_clean()
        self.assertEqual(retry["cleaned_worktrees"], 0)
        self.assertEqual(retry["deferred_worktrees"], 0)
        self.assertEqual(retry["failed_worktrees"], 0)
        self.assertEqual(self.wait().returncode, 0)

    def test_failed_worktree_removal_is_not_counted_as_cleaned(self):
        self.capture_worker(worktree=True)
        workspace = Path(self.peers()[0]["worktree"])
        git = self.repo / "git"
        git.write_text("#!/bin/sh\nexit 1\n")
        git.chmod(0o700)
        result = self.stop_clean()
        self.assertEqual(result["cleaned_worktrees"], 0)
        self.assertEqual(result["failed_worktrees"], 1)
        self.assertTrue(workspace.is_dir())
        git.unlink()
        self.assertEqual(self.stop_clean()["cleaned_worktrees"], 1)
        self.assertFalse(workspace.exists())

    def test_expired_reservation_rejects_delayed_worker_before_plugins(self):
        argv = self.capture_worker()
        started, release = self.install_blocking_plugin(self.repo)
        release.touch()
        os.utime(self.meta, (1, 1))
        result = self.wait()
        self.assertEqual(result.returncode, 0, (result.stdout, result.stderr))
        self.assertEqual(json.loads(result.stdout)["peers"][0]["status"], "failed")
        late = subprocess.run(argv, cwd=self.repo, env=self.env, stdin=subprocess.DEVNULL,
                              capture_output=True, text=True, timeout=5)
        self.assertNotEqual(late.returncode, 0)
        self.assertIn("PeerStartupUnavailable", late.stderr)
        self.assertFalse(started.exists())
        self.assertEqual([(p["pid"], p["status"]) for p in self.peers()], [(0, "failed")])

    def test_credential_timeout_clears_non_live_reservation(self):
        # A successful launcher response without a peer connecting to the relay.
        self.fake_launcher("touch launcher-started")
        command = self.spawn_command("--provider", "azure-foundry", "--api-key", "fake-relay-test-key",
                                     "--base-url", "http://127.0.0.1:1/openai/deployments/local-mock")
        with subprocess.Popen(command, cwd=self.repo, env=self.env, stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as proc:
            try:
                deadline = time.monotonic() + 4
                while not (self.repo / "launcher-started").exists():
                    if proc.poll() is not None:
                        _, stderr = proc.communicate()
                        self.fail(f"Spawner exited before invoking the fake launcher: {stderr}")
                    self.assertLess(time.monotonic(), deadline, "The fake launcher did not start")
                    time.sleep(0.01)
                for target in (PEER, "all"):
                    for until in ("idle", "done"):
                        with self.subTest(target=target, until=until):
                            wait = subprocess.run(
                                self.command("wait", target, "--until", until, "--timeout-ms", "0"),
                                cwd=self.repo, env=self.env, capture_output=True, text=True, timeout=5,
                            )
                            self.assertEqual(wait.returncode, 124, (wait.stdout, wait.stderr))
                            self.assertEqual(json.loads(wait.stdout), {"timeout": True})
                # Verify the reservation did not disappear before the waits ran.
                pending = self.peers()
                _, stderr = proc.communicate(timeout=8)
            finally:
                if proc.poll() is None:
                    proc.kill()

        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("PeerKeyRelayTimedOut", stderr)
        self.assertEqual([p["name"] for p in pending], [PEER])
        with self.subTest(check="pending peer is not signalable"):
            self.assertEqual(pending[0]["pid"], 0)
            self.assertFalse(pending[0]["alive"])
        with self.subTest(check="failed reservation is removed"):
            self.assertEqual(self.peers(), [])

    def test_detached_peer_exit_does_not_leave_wait_pending(self):
        self.env.pop("REX_BLOCK")
        self.env["TMUX"] = "test"
        self.env["AZURE_OPENAI_API_KEY"] = "fake-detached-test-key"
        self.launcher = self.repo / "tmux"
        # split-window reports success even if the detached command later fails.
        # Simulate a server that did not inherit the parent's provider key.
        self.fake_launcher("""\
[ "$1" = split-window ] || exit 0
while [ "$#" -gt 0 ] && [ "$1" != -- ]; do shift; done
[ "$#" -gt 1 ] || exit 2
shift
(unset AZURE_OPENAI_API_KEY; "$@"; echo $? > peer-exit.tmp; mv peer-exit.tmp peer-exit) &
exit 0""")
        result = subprocess.run(
            self.spawn_command("--provider", "azure-foundry", "--base-url",
                               "http://127.0.0.1:1/openai/deployments/local-mock"),
            cwd=self.repo, env=self.env, stdin=subprocess.DEVNULL,
            capture_output=True, text=True, timeout=8,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)["status"], "starting")
        peer_exit = self.repo / "peer-exit"
        self.wait_for_file(peer_exit)
        self.assertEqual(peer_exit.read_text().strip(), "1")
        # A worker that claimed then exited does not need to age out. The
        # spawner may already have observed its exit while polling for registration.
        for target in (PEER, "all"):
            for until in ("idle", "done"):
                with self.subTest(target=target, until=until):
                    ready = self.wait(target, until)
                    self.assertEqual(ready.returncode, 0, (ready.stdout, ready.stderr))
                    self.assertEqual([(p["pid"], p["status"]) for p in json.loads(ready.stdout)["peers"]],
                                     [(0, "failed")])
        self.assertNotIn("reservation", json.loads(self.meta.read_text()))

    def check_launcher_failure(self, *args):
        self.fake_launcher("exit 17")
        result = subprocess.run(self.spawn_command("--provider", "ollama", *args), cwd=self.repo, env=self.env,
                                stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=8)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("PeerLauncherFailed", result.stderr)

    def test_launcher_failure_clears_reservation(self):
        self.check_launcher_failure()
        self.assertEqual(self.peers(), [])

    def test_launcher_failure_removes_new_worktree(self):
        self.init_repo()
        self.check_launcher_failure("--worktree")
        self.assertEqual(self.peers(), [])
        self.assertFalse(self.workspace.exists())
        self.assertNotIn(f"worktree {self.workspace.resolve()}", self.git("worktree", "list", "--porcelain").splitlines())

    def test_launcher_failure_preserves_reused_worktree(self):
        self.init_repo()
        self.workspace.parent.mkdir(parents=True)
        self.git("worktree", "add", "-b", f"badger/{SESSION}/{PEER}", str(self.workspace))
        marker = self.workspace / "uncommitted-work"
        marker.write_text("keep me")
        self.check_launcher_failure("--worktree")
        self.assertEqual(self.peers(), [])
        self.assertEqual(marker.read_text(), "keep me")


if __name__ == "__main__":
    PeerLaunchFailureTests.binary = Path(sys.argv.pop(1)).resolve(strict=True)
    unittest.main(verbosity=2)

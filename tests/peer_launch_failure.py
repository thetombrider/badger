#!/usr/bin/env python3
"""Check shared-workspace launch failure cleanup with a fake terminal launcher."""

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
        deadline = time.monotonic() + 4
        while not peer_exit.exists():
            self.assertLess(time.monotonic(), deadline, "The detached peer did not exit")
            time.sleep(0.01)
        self.assertEqual(peer_exit.read_text().strip(), "1")
        self.assertEqual([(p["pid"], p["status"]) for p in self.peers()], [(0, "running")])

        def wait(target, until):
            return subprocess.run(
                self.command("wait", target, "--until", until, "--timeout-ms", "0"),
                cwd=self.repo, env=self.env, capture_output=True, text=True, timeout=5,
            )

        self.assertEqual(wait(PEER, "done").returncode, 124)
        # Age the on-disk reservation instead of sleeping through the startup window.
        meta = self.repo / ".badger" / "sessions" / SESSION / "bus" / "peers" / f"{PEER}.json"
        os.utime(meta, (1, 1))
        for target in (PEER, "all"):
            for until in ("idle", "done"):
                with self.subTest(target=target, until=until):
                    ready = wait(target, until)
                    self.assertEqual(ready.returncode, 0, (ready.stdout, ready.stderr))
                    self.assertEqual([(p["pid"], p["status"]) for p in json.loads(ready.stdout)["peers"]],
                                     [(0, "failed")])
        self.assertNotIn("reservation", json.loads(meta.read_text()))

    def test_launcher_failure_clears_reservation(self):
        self.fake_launcher("exit 17")
        result = subprocess.run(self.spawn_command("--provider", "ollama"), cwd=self.repo, env=self.env,
                                stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=8)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("PeerLauncherFailed", result.stderr)
        self.assertEqual(self.peers(), [])


if __name__ == "__main__":
    PeerLaunchFailureTests.binary = Path(sys.argv.pop(1)).resolve(strict=True)
    unittest.main(verbosity=2)

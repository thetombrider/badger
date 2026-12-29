#!/usr/bin/env python3
"""Single-agent resume and peer spawn smoke: python3 tests/peer_spawn.py ./zig-out/bin/badger"""

import argparse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
from queue import Empty, Queue
import signal
import subprocess
import tempfile
import threading
import unittest


SESSION = "peer-spawn-regression"
PEER = "reviewer"
MODEL = "local-mock"
API_VERSION = "2025-04-01-preview"
FAKE_KEY = "badger-loopback-only"
DEPLOYMENT = f"/openai/deployments/{MODEL}"
PEER_TASK = "Return the fixed peer response."
PEER_REPLY = "peer-complete"
ASK_PROMPT = "Start the worktree peer."
ASK_REPLY = "spawn-request-complete"
SOLO_PROMPT = "Read the fixture file."
SOLO_REPLY = "fixture-read-complete"
RESUME_PROMPT = "Continue the previous turn."
RESUME_REPLY = "fixture-history-restored"
FIXTURE_TEXT = "badger-smoke-file-content"
TIMEOUT = 10


def tool_call(call_id, name, arguments):
    return {"tool_calls": [{
        "index": 0, "id": call_id, "type": "function",
        "function": {"name": name, "arguments": json.dumps(arguments)},
    }]}


class MockModel(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        last = request["messages"][-1]
        if not request.get("stream"):
            self.send_error(400, "Expected streaming chat completions")
            return

        reason = "stop"
        if last["role"] == "user" and last["content"] == ASK_PROMPT:
            delta = tool_call("mock-spawn", "spawn_agent", {
                "name": PEER, "task": PEER_TASK, "worktree": True,
            })
            reason = "tool_calls"
        elif last["role"] == "tool" and last.get("tool_call_id") == "mock-spawn":
            # Finishing ask shuts down its children. Keep the parent turn open
            # until the test has checked the peer, regardless of request order.
            if not self.server.finish_ask.wait(3 * TIMEOUT):
                self.send_error(504, "Test did not release the parent turn")
                return
            delta = {"content": ASK_REPLY}
        elif last["role"] == "user" and PEER_TASK in last["content"]:
            # Record even an incorrect URL so one run can diagnose all three
            # regressions. Do not record the credential itself.
            self.server.peer_requests.put((self.path, self.headers.get("api-key") == FAKE_KEY))
            delta = {"content": PEER_REPLY}
        elif last["role"] == "user" and last["content"] == SOLO_PROMPT:
            delta = tool_call("mock-read", "read_file", {"path": "fixture.txt"})
            reason = "tool_calls"
        elif last["role"] == "tool" and last.get("tool_call_id") == "mock-read":
            if FIXTURE_TEXT not in last["content"]:
                self.send_error(400, "Missing fixture file content in the tool result")
                return
            delta = {"content": SOLO_REPLY}
        elif last["role"] == "user" and last["content"] == RESUME_PROMPT:
            history = [msg for msg in request["messages"][:-1] if msg["role"] != "system"]
            if [msg["role"] for msg in history] != ["user", "assistant", "tool", "assistant"]:
                self.send_error(400, "Missing previous turn in resumed conversation")
                return
            user, assistant_call, result, assistant_reply = history
            calls = assistant_call.get("tool_calls", [])
            if not (
                user.get("content") == SOLO_PROMPT
                and len(calls) == 1
                and calls[0]["id"] == result.get("tool_call_id") == "mock-read"
                and calls[0]["function"]["name"] == "read_file"
                and json.loads(calls[0]["function"]["arguments"]) == {"path": "fixture.txt"}
                and FIXTURE_TEXT in result.get("content", "")
                and assistant_reply.get("content") == SOLO_REPLY
            ):
                self.send_error(400, "Incorrect saved prompt, tool call, tool result, or reply")
                return
            delta = {"content": RESUME_REPLY}
        else:
            self.send_error(400, "Unexpected prompt or tool result")
            return

        frames = [{"choices": [{"index": 0, "delta": d, "finish_reason": why}]}
                  for d, why in ((delta, None), ({}, reason))]
        body = ("".join(f"data: {json.dumps(frame)}\n\n" for frame in frames) + "data: [DONE]\n\n").encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


class PeerSpawnTests(unittest.TestCase):
    def setUp(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory(prefix="badger-peer-spawn-")))
        home = root / "home"
        home.mkdir()
        self.repo = root / "repo"
        self.repo.mkdir()
        # Do not inherit local config, proxies, or real provider credentials.
        self.env = {"HOME": str(home), "PATH": os.defpath, "TERM": "dumb", "LC_ALL": "C",
                    "GIT_CONFIG_NOSYSTEM": "1"}
        self.run_command("git", "init", "-q")
        self.run_command("git", "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                         "commit", "-qm", "Fixture", "--allow-empty")

        self.server = self.enterContext(ThreadingHTTPServer(("127.0.0.1", 0), MockModel))
        self.server.finish_ask = threading.Event()
        self.server.peer_requests = Queue()
        thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        thread.start()
        self.addCleanup(thread.join)
        self.addCleanup(self.server.shutdown)
        self.addCleanup(self.server.finish_ask.set)
        self.provider = ["--provider", "azure-foundry", "--model", MODEL, "--api-version", API_VERSION,
                         "--base-url", f"http://127.0.0.1:{self.server.server_port}{DEPLOYMENT}"]

    def run_command(self, *args, cwd=None):
        proc = subprocess.run(args, cwd=cwd or self.repo, env=self.env, stdin=subprocess.DEVNULL,
                              capture_output=True, text=True, timeout=TIMEOUT)
        self.assertEqual(proc.returncode, 0, f"{args!r} failed: {proc.stderr}\n{proc.stdout}")
        return proc.stdout

    def check_peer(self, *args, bus=None, resume_latest=False):
        target = ["--session", SESSION]
        if bus is not None:
            target += ["--bus", bus]
        launch_target = ["--continue"] if resume_latest else target
        with subprocess.Popen([self.binary, *args, *launch_target, "--json", *self.provider],
                              cwd=self.repo, env=self.env, stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                              start_new_session=True) as proc:
            try:
                try:
                    request = self.server.peer_requests.get(timeout=TIMEOUT)
                except Empty:
                    request = None
                listing = json.loads(self.run_command(self.binary, "ls", *target, "--json"))
                peer = next((p for p in listing["peers"] if p["name"] == PEER), {})
                # Inspect only the fixture peer, while it is still running.
                peer_pid = peer.get("pid", 0)
                peer_command = None
                if peer_pid > 0:
                    peer_command = self.run_command("ps", "-ww", "-p", str(peer_pid), "-o", "command=")
                room = self.run_command(self.binary, "read", *target, "--json", "--wait-ms", "2000")
                if bus is not None:
                    self.run_command(self.binary, "send", PEER, PEER_TASK, *target, "--from", "operator")
                    room = self.run_command(self.binary, "read", *target, "--json")
                self.server.finish_ask.set()
                stdout, stderr = proc.communicate(timeout=TIMEOUT)
            finally:
                # The CLI spawn child stays online after its turn. Also cover
                # failed launches whose peer registered on the wrong bus.
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass

        with self.subTest(check="CLI result"):
            self.assertEqual(proc.returncode, 0, f"{args[0]} failed: {stderr}\n{stdout}")
            result = json.loads(stdout)
            self.assertEqual(result["session_id"], SESSION)
            if args[0] == "ask":
                self.assertEqual(result["response"], ASK_REPLY)

        with self.subTest(check="worktree"):
            self.assertIn("worktree", peer, listing)
            worktree = Path(peer["worktree"])
            self.assertNotEqual(worktree.resolve(), self.repo.resolve())
            top_level = self.run_command("git", "rev-parse", "--show-toplevel", cwd=worktree)
            self.assertEqual(Path(top_level.strip()).resolve(), worktree.resolve())
        with self.subTest(check="shared bus registration"):
            # Spawn creates a placeholder PID=0; only the child can register its PID.
            self.assertGreater(peer.get("pid", 0), 0, listing)
            self.assertTrue(peer["alive"], listing)
        with self.subTest(check="peer command line contains no credentials"):
            self.assertIsNotNone(peer_command, "Peer did not register a PID")
            self.assertTrue(peer_command.strip(), "Could not read the fixture peer's command line")
            self.assertFalse("--api-key" in peer_command or FAKE_KEY in peer_command,
                             "Fixture peer command line exposed the API key")
        with self.subTest(check="peer Azure request"):
            self.assertIsNotNone(request, "Peer never reached the loopback model")
            path, uses_fake_key = request
            self.assertEqual(path, f"{DEPLOYMENT}/chat/completions?api-version={API_VERSION}")
            self.assertTrue(uses_fake_key, "Peer did not authenticate with the fake Azure key")
        with self.subTest(check="shared session room"):
            sender = "cli" if args[0] == "spawn" else "main"
            messages = [(msg["from"], msg["to"], msg["body"])
                        for msg in map(json.loads, room.splitlines())]
            self.assertIn((PEER, sender, PEER_REPLY), messages)
            if bus is not None:
                self.assertIn(("operator", PEER, PEER_TASK), messages)
                self.assertFalse((self.repo / bus).parent.joinpath("room.jsonl").exists())
                if "worktree" in peer:
                    self.assertFalse((Path(peer["worktree"]) / ".badger" / "sessions" / SESSION / "room.jsonl").exists())

    def test_single_agent_reads_file_and_resumes(self):
        self.env["AZURE_OPENAI_API_KEY"] = FAKE_KEY
        (self.repo / "fixture.txt").write_text(FIXTURE_TEXT + "\n")
        session = "solo-resume"
        first = self.run_command(self.binary, "ask", SOLO_PROMPT, "--session", session,
                                 "--stream-json", *self.provider)
        events = list(map(json.loads, first.splitlines()))
        self.assertEqual([event["type"] for event in events], ["tool", "delta", "done"], events)
        tool, delta, done = events
        self.assertEqual(tool["tool"], "read_file")
        self.assertEqual(tool["agent"], "main")
        self.assertFalse(tool["is_error"])
        self.assertEqual(delta["text"], SOLO_REPLY)
        self.assertEqual(done["response"], SOLO_REPLY)
        self.assertEqual(done["session_id"], session)
        sessions = json.loads(self.run_command(self.binary, "sessions", "--json"))
        self.assertEqual([entry["id"] for entry in sessions], [session])

        resumed = json.loads(self.run_command(self.binary, "ask", RESUME_PROMPT,
                                              "--resume", session, "--json", *self.provider))
        self.assertEqual(resumed["response"], RESUME_REPLY)
        self.assertEqual(resumed["session_id"], session)

    def test_cli_spawn(self):
        # No env fallback: a CLI-supplied fake key must still reach the worker.
        self.check_peer("spawn", PEER, "--task", PEER_TASK, "--api-key", FAKE_KEY)

    def test_worktree_peer_uses_named_room_with_custom_bus(self):
        # A custom bus can end in /bus without being the session's bus folder.
        self.check_peer("spawn", PEER, "--task", PEER_TASK, "--api-key", FAKE_KEY, bus="custom/bus")

    def test_ask_spawn_agent(self):
        self.env["AZURE_OPENAI_API_KEY"] = FAKE_KEY
        self.check_peer("ask", ASK_PROMPT)

    def check_ask_reopens_stopped_session(self, *, resume_latest):
        self.env["AZURE_OPENAI_API_KEY"] = FAKE_KEY
        self.run_command(self.binary, "stop", "all", "--session", SESSION, "--json")
        self.check_peer("ask", ASK_PROMPT, resume_latest=resume_latest)

    def test_ask_reopens_named_session(self):
        self.check_ask_reopens_stopped_session(resume_latest=False)

    def test_ask_continues_stopped_session(self):
        self.check_ask_reopens_stopped_session(resume_latest=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path, help="Path to the built Badger CLI")
    args = parser.parse_args()
    if not args.binary.is_file() or not os.access(args.binary, os.X_OK):
        parser.error(f"{args.binary} is not an executable file; run zig build first")
    PeerSpawnTests.binary = args.binary.resolve()
    unittest.main(argv=[__file__], verbosity=2)


if __name__ == "__main__":
    main()

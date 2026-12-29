#!/usr/bin/env python3
"""Check HTTP MCP connections: python3 tests/mcp_http.py zig-out/bin/badger."""

import argparse
import errno
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import pty
import re
import select
import signal
import tempfile
import threading
import time
import unittest

from idle_composer_resize import CSI, FRAME_END, resize


AUTH = "Bearer fixture-only"
CAPABILITIES = {"tools": {}}
HANDSHAKE = ["initialize", "notifications/initialized", "tools/list"]


class McpHttpTests(unittest.TestCase):
    def check_connection(self, *, failure=None, status=200, error=None, body=None,
                         capabilities=CAPABILITIES, manual=False, sse=False,
                         notify_status=202, expected_methods=HANDSHAKE, tool_error=None):
        methods = []
        auth_matches = []
        model_messages = []

        class Fixture(BaseHTTPRequestHandler):
            def log_message(self, *_):
                pass

            def reply_model(self, request):
                model_messages.append(request['messages'][-1])
                if len(model_messages) == 1:
                    delta = {'tool_calls': [{'index': 0, 'id': 'mock-ping', 'type': 'function',
                                             'function': {'name': 'mcp__fixture__ping', 'arguments': '{}'}}]}
                    finish = 'tool_calls'
                else:
                    delta, finish = {'content': 'Fixture turn completed'}, 'stop'
                frames = [{'choices': [{'index': 0, 'delta': data, 'finish_reason': reason}]}
                          for data, reason in ((delta, None), ({}, finish))]
                reply = (''.join(f'data: {json.dumps(frame)}\n\n' for frame in frames) + 'data: [DONE]\n\n').encode()
                self.send_response(200)
                self.send_header('Content-Type', 'text/event-stream')
                self.send_header('Content-Length', str(len(reply)))
                self.end_headers()
                self.wfile.write(reply)

            def do_POST(self):
                rpc = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                if self.path == '/v1/chat/completions' and tool_error:
                    self.reply_model(rpc)
                    return
                method = rpc["method"]
                if self.path != "/mcp":
                    self.send_error(404)
                    return
                methods.append(method)
                auth_matches.append(self.headers.get("Authorization") == (AUTH if manual else None))
                result = {
                    "initialize": {"protocolVersion": "2025-03-26", "capabilities": capabilities,
                                   "serverInfo": {"name": "fixture", "version": "1"}},
                    "tools/list": {"tools": [{"name": "ping", "inputSchema": {"type": "object"}}] if tool_error else []},
                    "resources/list": {"resources": [{"uri": "fixture://notes", "name": "Notes"}]},
                    "prompts/list": {"prompts": [{"name": "summarize"}]},
                }
                mime = "application/json"
                if method == failure:
                    response = body
                    code = status
                elif "id" not in rpc:
                    response = None
                    code = notify_status
                else:
                    code = 200
                    response = {"result": result[method]} if method in result else {
                        "error": {"code": -32601, "message": "Method not found"}}
                if isinstance(response, dict):
                    reply = json.dumps({"jsonrpc": "2.0", "id": rpc["id"], **response}).encode()
                else:
                    reply = b"" if response is None else response
                if sse and method == "initialize":
                    mime = "text/event-stream; charset=utf-8"
                    reply = (b': comment\r\n\r\n'
                             b'data: {"jsonrpc":"2.0","method":"notifications/message"}\r\n\r\n'
                             + b'data: ' + json.dumps({"jsonrpc": "2.0", "id": rpc["id"] + 99,
                                                       "result": {}}).encode() + b'\r\n\r\n'
                             + b'data: ' + reply.replace(b', "id"', b',\r\ndata: "id"', 1) + b'\r\n\r\n')
                self.send_response(code)
                if code != 204:
                    self.send_header("Content-Length", str(len(reply)))
                if reply:
                    self.send_header("Content-Type", mime)
                if code == 401:
                    self.send_header("WWW-Authenticate", "Basic realm=\"fixture\"")
                    self.send_header("WWW-Authenticate", "Bearer resource_metadata=\"http://127.0.0.1/fixture-challenge\"")
                self.end_headers()
                if reply:
                    try:
                        self.wfile.write(reply)
                    except (BrokenPipeError, ConnectionResetError):
                        pass  # Clients may close after reading an HTTP failure status.

        with tempfile.TemporaryDirectory(prefix="badger-mcp-http-") as tmp, HTTPServer(("127.0.0.1", 0), Fixture) as server:
            root = Path(tmp)
            home, work = root / "home", root / "work"
            home.mkdir()
            work.mkdir()
            base = f"http://127.0.0.1:{server.server_port}"
            url = base + '/mcp'
            env = {"HOME": str(home), "TMPDIR": tmp, "PATH": str(home), "TERM": "xterm-256color"}
            argv = [str(self.binary), "--session", "mcp-http-test", "--provider", "custom", "--model", "unused",
                    "--base-url", base + '/v1' if tool_error else 'http://127.0.0.1:1/v1', "--api-key", "fixture-only"]
            pid, fd = pty.fork()
            if pid == 0:
                try:
                    resize(0, 110)
                    os.chdir(work)
                    os.execve(self.binary, argv, env)
                finally:
                    os._exit(127)
            worker = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
            worker.start()
            pending = b""

            def expect(pattern):
                nonlocal pending
                if isinstance(pattern, str):
                    pattern = re.compile(re.escape(pattern.encode()))
                deadline = time.monotonic() + 5
                while not (match := pattern.search(pending)):
                    if not select.select([fd], [], [], max(0, deadline - time.monotonic()))[0]:
                        break
                    try:
                        data = os.read(fd, 65536)
                    except OSError as exc:
                        if exc.errno != errno.EIO:
                            raise
                        break
                    if not data:
                        break
                    pending += data
                self.assertIsNotNone(match, f"Missing {pattern.pattern!r}; requests: {methods}; tail: {pending[-1000:]!r}")
                pending = pending[match.end():]
                return CSI.sub(b"", match.group()).decode()

            try:
                expect(FRAME_END)
                for value, prompt in [('/mcp', 'MCP — manage servers'), ('', 'MCP — transport'),
                                      ('', 'MCP — server name'), ('fixture', 'MCP — endpoint URL'),
                                      (url, 'MCP — Authorization (optional)'),
                                      (AUTH if manual else '', 'Connect for this session')]:
                    os.write(fd, (value + '\r').encode())
                    expect(prompt)
                os.write(fd, b'j\r')  # Project scope exercises persistence.
                verdict = expect(re.compile(rb"(?:Failed to connect|Connected) MCP server 'fixture'[^\r\n]+"))
                expect(FRAME_END)
                os.write(fd, b'/mcp list\r')
                listing = expect(re.compile(rb"(?:\(no MCP servers connected\)|MCP Servers \(1\):)"))
                config = work / '.badger/config.json'
                if error:
                    self.assertIn(error, verdict)
                    self.assertNotIn('fixture-challenge', verdict)
                    self.assertEqual(listing, '(no MCP servers connected)')
                    self.assertFalse(config.exists())
                else:
                    self.assertTrue(verdict.startswith('Connected MCP server'), verdict)
                    self.assertEqual(listing, 'MCP Servers (1):')
                    self.assertEqual(json.loads(config.read_text())['mcp_servers'][0].get('authorization'),
                                     AUTH if manual else None)
                    if 'resources' in capabilities:
                        expect('fixture://notes')
                    if 'prompts' in capabilities:
                        expect('/mcp:fixture:summarize')
                if tool_error:
                    expect(FRAME_END)
                    os.write(fd, b'Call the fixture tool.\r')
                    expect('Fixture turn completed')
                    result = model_messages[1]
                    self.assertEqual(result['role'], 'tool')
                    self.assertEqual(result['tool_call_id'], 'mock-ping')
                    self.assertIn(f'MCP tool call failed: {tool_error}', result['content'])
                self.assertEqual(methods, expected_methods)
                self.assertTrue(all(auth_matches))
            finally:
                try:
                    os.kill(pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                os.waitpid(pid, 0)
                os.close(fd)
                server.shutdown()
                worker.join()

    def test_unauthorized_initialize_does_not_connect_or_save(self):
        for body in (None, b'{"error":"unauthorized"}'):
            with self.subTest(body=body):
                self.check_connection(failure="initialize", status=401, body=body,
                                      error="McpAuthorizationRequired (HTTP 401)", expected_methods=HANDSHAKE[:1])

    def test_http_failure_does_not_connect_or_save(self):
        for method, status, count in [("initialize", 403, 1), ("initialize", 500, 1),
                                      ("notifications/initialized", 401, 2), ("tools/list", 401, 3)]:
            with self.subTest(method=method, status=status):
                error = 'McpAuthorizationRequired' if status == 401 else 'McpHttpRequestFailed'
                body = b'{"error":"unauthorized"}' if method == 'tools/list' else None
                self.check_connection(failure=method, status=status, body=body, error=f"{error} (HTTP {status})",
                                      expected_methods=HANDSHAKE[:count])

    def test_invalid_rpc_does_not_connect_or_save(self):
        for method, body, error, count in [
            ('initialize', {'error': {'code': -32603, 'message': 'Unavailable'}}, 'McpRpcError', 1),
            ('initialize', {'id': 999, 'result': {}}, 'InvalidMcpRpcResponse', 1),
            ('initialize', {'result': {}}, 'InvalidMcpInitializeResult', 1),
            ('tools/list', {'result': {}}, 'InvalidMcpListResult', 3),
            ('tools/list', {'error': {'code': -32603, 'message': 'Unavailable'}}, 'McpRpcError', 3),
            ('resources/list', {'result': {}}, 'InvalidMcpListResult', 4),
        ]:
            with self.subTest(method=method, body=body):
                self.check_connection(failure=method, body=body, error=error,
                                      capabilities={'tools': {}, 'resources': {}},
                                      expected_methods=(HANDSHAKE + ['resources/list'])[:count])

    def test_manual_auth_and_empty_tools(self):
        self.check_connection(manual=True)

    def test_resources_and_prompts_without_tools(self):
        for capability in ('resources', 'prompts'):
            with self.subTest(capability=capability):
                self.check_connection(capabilities={capability: {}}, notify_status=204,
                                      expected_methods=HANDSHAKE[:2] + [f'{capability}/list'])

    def test_sse_waits_for_matching_rpc_response(self):
        self.check_connection(sse=True, capabilities={'resources': {}},
                              expected_methods=HANDSHAKE[:2] + ['resources/list'])

    def test_failed_tool_call_keeps_a_matching_result_in_history(self):
        for status, body, error in [
            (401, b'{"error":"unauthorized"}', 'McpAuthorizationRequired'),
            (200, {'error': {'code': -32603, 'message': 'Unavailable'}}, 'McpRpcError'),
        ]:
            with self.subTest(status=status):
                self.check_connection(failure='tools/call', status=status, body=body, tool_error=error,
                                      expected_methods=HANDSHAKE + ['tools/call'])


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('binary', type=Path)
    args, rest = parser.parse_known_args()
    McpHttpTests.binary = args.binary.resolve()
    unittest.main(argv=[__file__, *rest])

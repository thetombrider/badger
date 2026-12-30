#!/usr/bin/env python3
"""Exercise MCP OAuth without an external identity provider or real browser."""

import argparse
import base64
from contextlib import contextmanager
import errno
from hashlib import sha256
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import pty
import re
import select
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from urllib.error import HTTPError
from urllib.parse import parse_qs, urlencode, urlsplit
from urllib.request import Request, urlopen

from idle_composer_resize import FRAME_END, resize

TOKEN = 'test-oauth-token-only'
CODE = 'code/+&=fixture'


class McpOAuthTests(unittest.TestCase):
    @contextmanager
    def fixture(self, mode='ok', on_consent=None):
        calls = []
        callback_status = []
        reg = {}
        consent = {}
        failures = []

        class Server(BaseHTTPRequestHandler):
            def log_message(self, *_):
                pass

            def reply(self, status, obj=None, headers=None):
                data = b'' if obj is None else json.dumps(obj).encode()
                self.send_response(status)
                self.send_header('Content-Length', str(len(data)))
                if obj is not None:
                    self.send_header('Content-Type', 'application/json')
                for key, val in (headers or {}).items():
                    self.send_header(key, val)
                self.end_headers()
                if data:
                    try:
                        self.wfile.write(data)
                    except (BrokenPipeError, ConnectionResetError):
                        pass

            def do_GET(self):
                req = urlsplit(self.path)
                calls.append(('GET', req.path, self.headers.get('Authorization')))
                if req.path in ('/resource', '/.well-known/oauth-protected-resource/mcp'):
                    self.reply(200, {'resource': resource if mode != 'wrong-resource' else base + '/other',
                                     'authorization_servers': [issuer]})
                elif req.path == '/.well-known/oauth-authorization-server/issuer':
                    self.reply(200, {'issuer': issuer if mode != 'wrong-issuer' else base,
                                     'authorization_endpoint': base + '/consent', 'token_endpoint': base + '/token',
                                     'registration_endpoint': base + '/register', 'response_types_supported': ['code'],
                                     'code_challenge_methods_supported': ['S256'],
                                     'authorization_response_iss_parameter_supported': True})
                elif req.path == '/consent':
                    consent.update({k: v[0] for k, v in parse_qs(req.query).items()})
                    redirect = consent['redirect_uri']
                    try:
                        self.assert_consent(consent, redirect)
                        args = {'code': CODE, 'state': consent['state'], 'iss': issuer}
                        if mode in ('waiting', 'waiting-idle'):
                            if mode == 'waiting-idle':
                                with socket.create_connection((urlsplit(redirect).hostname, urlsplit(redirect).port), timeout=3) as spare:
                                    on_consent.set()
                                    try:
                                        self.assert_spare_closed(spare)
                                    except ConnectionResetError:
                                        pass  # The listener can close before it accepts the spare.
                            else:
                                on_consent.set()
                            self.reply(200)
                            return
                        if mode == 'denied':
                            del args['code']
                            args['error'] = 'access_denied'
                        else:
                            callback_status.append(self.callback(redirect.replace('/callback', '/wrong'), args))
                            callback_status.append(self.callback(redirect, args | {'state': 'wrong'}))
                            callback_status.append(self.callback(redirect, args | {'iss': base}))
                            callback_status.append(self.callback(redirect, args, {'Host': 'not-loopback.example'}))
                            callback_status.append(self.callback(redirect, args | {'code': [CODE, 'second']}))
                        if mode == 'idle-callback':
                            # A browser can preconnect and send no request on that socket.
                            with socket.create_connection((urlsplit(redirect).hostname, urlsplit(redirect).port), timeout=3) as spare:
                                callback_status.append(self.callback(redirect, args))
                                self.assert_spare_closed(spare)
                        else:
                            callback_status.append(self.callback(redirect, args))
                    except Exception as exc:
                        failures.append(repr(exc))
                    self.reply(200)
                else:
                    self.reply(404)

            def assert_spare_closed(self, spare):
                test.assertEqual(spare.recv(1), b'')

            def assert_consent(self, args, redirect):
                test.assertEqual(urlsplit(redirect).hostname, '127.0.0.1')
                test.assertEqual(urlsplit(redirect).path, '/mcp/oauth/callback')
                test.assertEqual(reg['redirect_uris'], [redirect])
                test.assertEqual(reg['token_endpoint_auth_method'], 'none')
                test.assertEqual(args['client_id'], 'fake public client')
                test.assertEqual(args['response_type'], 'code')
                test.assertEqual(args['resource'], resource)
                test.assertEqual(args['code_challenge_method'], 'S256')
                test.assertRegex(args['state'], r'^[\w-]{22}$')
                test.assertRegex(args['code_challenge'], r'^[\w-]{43}$')
                test.assertEqual(args.get('scope'), None if mode == 'well-known' else 'read write')

            def callback(self, redirect, params, headers=None):
                try:
                    req = Request(redirect + '?' + urlencode(params, doseq=True), headers=headers or {})
                    with urlopen(req, timeout=3) as res:
                        return res.status
                except HTTPError as err:
                    return err.code

            def do_POST(self):
                auth = self.headers.get('Authorization')
                data = self.rfile.read(int(self.headers['Content-Length']))
                if self.path in ('/mcp', '/public'):
                    rpc = json.loads(data)
                    calls.append((rpc['method'], self.path, auth))
                    if self.path == '/mcp' and (auth != 'Bearer ' + TOKEN or mode == 'retry-fails'):
                        metadata = base + '/resource'
                        challenge = ('Bearer' if mode == 'well-known' else
                                     f'Basic realm="not,oauth", Bearer resource_metadata="{metadata}", scope="read write"')
                        self.reply(401, {'error': 'unauthorized'}, {'WWW-Authenticate': challenge})
                    elif rpc['method'] == 'notifications/initialized':
                        self.reply(202)
                    else:
                        self.reply(200, {'jsonrpc': '2.0', 'id': rpc['id'], 'result': {
                            'protocolVersion': '2025-03-26', 'capabilities': {},
                            'serverInfo': {'name': 'fixture', 'version': '1'}}})
                else:
                    calls.append(('POST', self.path, auth))
                    if self.path == '/register':
                        reg.update(json.loads(data))
                        self.reply(201, {'client_id': 'fake public client', 'token_endpoint_auth_method': 'none'})
                    elif self.path == '/token':
                        try:
                            args = {k: v[0] for k, v in parse_qs(data.decode()).items()}
                            test.assertEqual(args['grant_type'], 'authorization_code')
                            test.assertEqual(args['client_id'], consent['client_id'])
                            test.assertEqual(args['redirect_uri'], consent['redirect_uri'])
                            test.assertEqual(args['resource'], resource)
                            test.assertEqual(args['code'], CODE)
                            test.assertRegex(args['code_verifier'], r'^[\w-]{43}$')
                            proof = base64.urlsafe_b64encode(sha256(args['code_verifier'].encode()).digest()).rstrip(b'=').decode()
                            test.assertEqual(proof, consent['code_challenge'])
                        except Exception as exc:
                            failures.append(repr(exc))
                            self.reply(400)
                            return
                        if mode == 'token-redirect':
                            self.reply(307, headers={'Location': base + '/sink'})
                        else:
                            self.reply(200, {'access_token': TOKEN, 'token_type': 'Bearer'})
                    else:
                        self.reply(404)

        test = self
        with tempfile.TemporaryDirectory(prefix='badger-mcp-oauth-') as tmp, ThreadingHTTPServer(('127.0.0.1', 0), Server) as server:
            root = Path(tmp)
            home, work = root / 'home', root / 'work'
            home.mkdir()
            work.mkdir()
            base = f'http://127.0.0.1:{server.server_port}'
            issuer, resource = base + '/issuer', base + '/mcp'
            # Spoof only the OS browser launcher in this child process. The simulated browser
            # runs in the background, like a real browser, and uses the fixture consent route.
            opener = home / ('open' if sys.platform == 'darwin' else 'xdg-open')
            opener.write_text(f'''#!/bin/sh\n"{sys.executable}" -c 'import sys, urllib.request; urllib.request.urlopen(sys.argv[1], timeout=5).close()' "$1" </dev/null >/dev/null 2>&1 &\n''')
            opener.chmod(0o700)
            env = {'HOME': str(home), 'TMPDIR': tmp, 'PATH': str(home), 'TERM': 'xterm-256color'}
            argv = [str(self.binary), '--provider', 'custom', '--base-url', 'http://127.0.0.1:1/v1',
                    '--api-key', 'fake-provider-api-key', '--model', 'unused']
            worker = threading.Thread(target=server.serve_forever, kwargs={'poll_interval': 0.05}, daemon=True)
            worker.start()
            try:
                yield home, work, argv, env, resource, calls, callback_status
                self.assertEqual(failures, [])
                for method, path, auth in calls:
                    if path != '/mcp':
                        self.assertIsNone(auth, (method, path))
            finally:
                server.shutdown()
                worker.join()

    @contextmanager
    def terminal(self, argv, env, work):
        pid, fd = pty.fork()
        if pid == 0:
            try:
                resize(0, 120)
                os.chdir(work)
                os.execve(argv[0], argv, env)
            finally:
                os._exit(127)
        pending = b''
        output = b''

        def expect(text):
            nonlocal pending, output
            pattern = re.compile(re.escape(text.encode())) if isinstance(text, str) else text
            deadline = time.monotonic() + 8
            while not (match := pattern.search(pending)) and select.select([fd], [], [], max(0, deadline - time.monotonic()))[0]:
                try:
                    data = os.read(fd, 65536)
                except OSError as exc:
                    if exc.errno != errno.EIO:
                        raise
                    break
                if not data:
                    break
                pending += data
                output += data
            self.assertIsNotNone(match, (pattern.pattern, pending[-1800:]))
            pending = pending[match.end():]
            self.assertNotIn(TOKEN.encode(), output)
            self.assertNotIn(CODE.encode(), output)

        def send(command):
            os.write(fd, command if isinstance(command, bytes) else (command + '\r').encode())

        try:
            expect(FRAME_END)
            yield send, expect
        finally:
            try:
                os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            os.close(fd)
            os.waitpid(pid, 0)

    def test_wizard_authorizes_and_reuses_project_credentials_only_in_that_project(self):
        with self.fixture() as (home, work, argv, env, resource, calls, statuses):
            with self.terminal(argv, env, work) as (send, expect):
                for value, prompt in [('/mcp', 'MCP — manage servers'), ('', 'MCP — transport'),
                                      ('', 'MCP — server name'), ('fixture', 'MCP — endpoint URL'),
                                      (resource, 'MCP — Authorization (optional)'), ('', 'Connect for this session')]:
                    send(value)
                    expect(prompt)
                send('j')
                expect('Opening your browser')
                expect("Connected MCP server 'fixture'")
                expect(FRAME_END)
            config = work / '.badger/config.json'
            self.assertEqual(json.loads(config.read_text())['mcp_servers'],
                             [{'name': 'fixture', 'url': resource, 'oauth': 'project'}])
            private = home / '.badger/mcp-credentials'
            self.assertEqual(stat.S_IMODE(private.stat().st_mode), 0o700)
            credential, = private.iterdir()
            self.assertEqual(stat.S_IMODE(credential.stat().st_mode), 0o600)
            self.assertEqual(credential.read_text(), TOKEN)
            self.assertEqual(statuses, [400, 400, 400, 400, 400, 200])

            calls.clear()
            # Non-TTY startup can reuse credentials, but must never start consent.
            run = subprocess.run(argv, cwd=work, env=env, input='/mcp list\n/quit\n', text=True,
                                 capture_output=True, timeout=8, check=True)
            self.assertIn('MCP Servers (1):', run.stdout)
            self.assertEqual(calls, [('initialize', '/mcp', 'Bearer ' + TOKEN),
                                     ('notifications/initialized', '/mcp', 'Bearer ' + TOKEN)])

            calls.clear()
            other = work.parent / 'other'
            (other / '.badger').mkdir(parents=True)
            (other / '.badger/config.json').write_text(config.read_text())
            run = subprocess.run(argv, cwd=other, env=env, input='/mcp list\n/quit\n', text=True,
                                 capture_output=True, timeout=8, check=True)
            self.assertIn('McpAuthorizationRequired', run.stderr)
            self.assertIn('(no MCP servers connected)', run.stdout)
            self.assertEqual(calls, [('initialize', '/mcp', None)])

    def test_session_credentials_reuse_and_expire_on_fresh_session(self):
        with self.fixture('well-known') as (home, work, argv, env, resource, calls, _):
            cmd = f'/mcp add --no-save fixture {resource}'
            with self.terminal(argv, env, work) as (send, expect):
                send(cmd)
                expect("Connected MCP server 'fixture'")
                expect(FRAME_END)
                send(cmd)
                expect("Connected MCP server 'fixture'")
                expect(FRAME_END)
                self.assertEqual(sum(path == '/consent' for _, path, _ in calls), 1)
                send('/new')
                expect('New session:')
                expect(FRAME_END)
                send('/mcp list')
                expect('(no MCP servers connected)')
                expect(FRAME_END)
                send(cmd)
                expect("Connected MCP server 'fixture'")
            self.assertEqual(sum(path == '/consent' for _, path, _ in calls), 2)
            self.assertFalse((work / '.badger/config.json').exists())
            self.assertFalse((home / '.badger/mcp-credentials').exists())

    def test_authorization_failures_leave_no_connection_or_credentials(self):
        for mode, expected in [('denied', 'McpOAuthConsentDenied'), ('wrong-resource', 'McpOAuthResourceMismatch'),
                               ('wrong-issuer', 'McpOAuthIssuerMismatch'), ('retry-fails', 'McpAuthorizationRequired'),
                               ('token-redirect', 'McpOAuthHttpRequestFailed')]:
            with self.subTest(mode=mode), self.fixture(mode) as (home, work, argv, env, resource, calls, statuses):
                with self.terminal(argv, env, work) as (send, expect):
                    send(f'/mcp add fixture {resource}')
                    expect("Failed to connect MCP server 'fixture'")
                    expect(expected)
                    expect(FRAME_END)
                    send('/mcp list')
                    expect('(no MCP servers connected)')
                self.assertFalse((work / '.badger/config.json').exists())
                self.assertFalse((home / '.badger/mcp-credentials').exists())
                if mode in ('wrong-resource', 'wrong-issuer', 'denied'):
                    self.assertFalse(any(path == '/token' for _, path, _ in calls))
                if mode == 'denied':
                    self.assertEqual(statuses, [400])
                self.assertFalse(any(path == '/sink' for _, path, _ in calls))

    def test_spare_callback_connection_does_not_block_consent(self):
        with self.fixture('idle-callback') as (_, work, argv, env, resource, _, statuses):
            with self.terminal(argv, env, work) as (send, expect):
                send(f'/mcp add --no-save fixture {resource}')
                expect("Connected MCP server 'fixture'")
            self.assertEqual(statuses, [400, 400, 400, 400, 400, 200])

    def test_terminal_cancel_preserves_existing_connection_and_config(self):
        for cancel, mode in ((b'\x1b', 'waiting'), (b'\x03', 'waiting-idle')):
            consent_ready = threading.Event()
            with self.subTest(cancel=cancel), self.fixture(mode, consent_ready) as (home, work, argv, env, resource, calls, _):
                config = work / '.badger/config.json'
                with self.terminal(argv, env, work) as (send, expect):
                    send(f'/mcp add fixture {resource.removesuffix("/mcp")}/public')
                    expect("Connected MCP server 'fixture'")
                    expect(FRAME_END)
                    saved = config.read_bytes()
                    send(f'/mcp add fixture {resource}')
                    expect('Press Esc or Ctrl+C to cancel.')
                    self.assertTrue(consent_ready.wait(3))
                    send(cancel)
                    expect("Authorization canceled for MCP server 'fixture'. Run /mcp add again to retry.")
                    expect(FRAME_END)
                    send('/mcp list')
                    expect('MCP Servers (1):')
                    self.assertEqual(config.read_bytes(), saved)
                    self.assertFalse((home / '.badger/mcp-credentials').exists())
                    self.assertFalse(any(path == '/token' for _, path, _ in calls))

    def test_remove_deletes_only_the_saved_oauth_credential(self):
        with self.fixture() as (home, work, argv, env, resource, _, _):
            private = home / '.badger/mcp-credentials'
            config = work / '.badger/config.json'
            with self.terminal(argv, env, work) as (send, expect):
                send(f'/mcp add fixture {resource}')
                expect("Connected MCP server 'fixture'")
                expect(FRAME_END)
                credential, = private.iterdir()
                decoys = []
                other = work.parent / 'other'
                other.mkdir()
                for scope, root, name, url in [('global', home, 'fixture', resource),
                                                ('project', other, 'fixture', resource),
                                                ('project', work, 'fixture', resource + '/other'),
                                                ('project', work, 'other', resource)]:
                    key = sha256(b''.join(value.encode() + b'\x00' for value in (scope, str(root.resolve()), name, url))).hexdigest()
                    decoy = private / key
                    self.assertNotEqual(decoy, credential)
                    decoy.write_text('unused-fixture-token')
                    decoy.chmod(0o600)
                    decoys.append(decoy)

                saved = config.read_bytes()
                send('/mcp remove --no-save fixture')
                expect('Saved config and credentials were not changed.')
                expect(FRAME_END)
                self.assertEqual(config.read_bytes(), saved)
                self.assertTrue(credential.exists())

                send('/mcp remove fixture')
                expect('Removed the local OAuth credential.')
                expect('Badger does not revoke access with the OAuth provider.')
            self.assertEqual(json.loads(config.read_text())['mcp_servers'], [])
            self.assertEqual(set(private.iterdir()), set(decoys))

    def test_remove_reports_cleanup_failure_without_claiming_credential_deletion(self):
        with self.fixture() as (home, work, argv, env, resource, _, _):
            private = home / '.badger/mcp-credentials'
            config = work / '.badger/config.json'
            with self.terminal(argv, env, work) as (send, expect):
                send(f'/mcp add fixture {resource}')
                expect("Connected MCP server 'fixture'")
                expect(FRAME_END)
                credential, = private.iterdir()
                private.chmod(0o755)
                send('/mcp remove fixture')
                expect('Removed saved MCP server')
                expect(f'Could not remove local OAuth credential ~/.badger/mcp-credentials/{credential.name}')
                expect('Set mcp-credentials to mode 0700.')
                expect('Badger does not revoke access with the OAuth provider.')
            self.assertEqual(json.loads(config.read_text())['mcp_servers'], [])
            self.assertTrue(credential.exists())

    def test_failed_config_save_does_not_keep_the_new_credential(self):
        with self.fixture() as (home, work, argv, env, resource, _, _):
            cfg = work / '.badger/config.json'
            cfg.parent.mkdir()
            cfg.write_text('invalid config')
            with self.terminal(argv, env, work) as (send, expect):
                send(f'/mcp add fixture {resource}')
                expect('session-only (save failed)')
                expect(FRAME_END)
                send('/new')
                expect('New session:')
                expect(FRAME_END)
                send('/mcp list')
                expect('(no MCP servers connected)')
            self.assertEqual(cfg.read_text(), 'invalid config')
            self.assertEqual(list((home / '.badger/mcp-credentials').iterdir()), [])

    def test_global_credentials_load_from_home_and_other_projects(self):
        with self.fixture() as (home, work, argv, env, resource, calls, _):
            with self.terminal(argv, env, work) as (send, expect):
                send(f'/mcp add --global fixture {resource}')
                expect("Connected MCP server 'fixture'")
            self.assertFalse((work / '.badger/config.json').exists())
            cfg = home / '.badger/config.json'
            self.assertEqual(json.loads(cfg.read_text())['mcp_servers'][0]['oauth'], 'global')
            for workspace in (home, work):
                calls.clear()
                run = subprocess.run(argv, cwd=workspace, env=env, input='/mcp list\n/quit\n', text=True,
                                     capture_output=True, timeout=8, check=True)
                self.assertIn('MCP Servers (1):', run.stdout)
                self.assertEqual(calls, [('initialize', '/mcp', 'Bearer ' + TOKEN),
                                         ('notifications/initialized', '/mcp', 'Bearer ' + TOKEN)])
            with self.terminal(argv, env, home) as (send, expect):
                send('/mcp remove fixture')  # At HOME, both scopes use the same config file.
                expect('Saved config and credentials were not changed.')
                expect(FRAME_END)
                self.assertEqual(json.loads(cfg.read_text())['mcp_servers'][0]['oauth'], 'global')
                send('/mcp remove --global fixture')
                expect('Removed the local OAuth credential.')
            self.assertEqual(json.loads(cfg.read_text())['mcp_servers'], [])
            self.assertEqual(list((home / '.badger/mcp-credentials').iterdir()), [])

    def test_headless_add_does_not_attempt_oauth_discovery(self):
        with self.fixture() as (home, work, argv, env, resource, calls, _):
            run = subprocess.run(argv, cwd=work, env=env, input=f'/mcp add fixture {resource}\n/mcp list\n/quit\n',
                                 text=True, capture_output=True, timeout=8, check=True)
            self.assertIn('McpAuthorizationRequired (HTTP 401)', run.stdout)
            self.assertIn('provide a valid Authorization header', run.stdout)
            self.assertIn('(no MCP servers connected)', run.stdout)
            self.assertEqual(calls, [('initialize', '/mcp', None)])
            self.assertFalse((work / '.badger/config.json').exists())
            self.assertFalse((home / '.badger/mcp-credentials').exists())


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('binary', type=Path)
    args, rest = parser.parse_known_args()
    McpOAuthTests.binary = args.binary.resolve()
    unittest.main(argv=[__file__, *rest])

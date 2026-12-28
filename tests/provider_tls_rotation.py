#!/usr/bin/env python3
"""Check provider TLS rotation: python3 tests/provider_tls_rotation.py (needs Zig and OpenSSL)."""

import datetime as dt
import http.server
import json
import socket
import ssl
import subprocess
import tempfile
import threading
from pathlib import Path
from types import SimpleNamespace


REPO = Path(__file__).resolve().parents[1]


def openssl(directory, *args):
    result = subprocess.run(["openssl", *args], cwd=directory, capture_output=True, timeout=15)
    if result.returncode:
        raise RuntimeError(result.stderr.decode())


def make_ca(directory):
    directory.mkdir()
    (directory / "index").touch()
    (directory / "serial").write_text("01\n")
    (directory / "ca.cnf").write_text("""[req]
    distinguished_name = dn
    x509_extensions = root
    [dn]
    [root]
    basicConstraints = critical, CA:TRUE
    keyUsage = critical, keyCertSign
    [ca]
    default_ca = fixture
    [fixture]
    database = index
    serial = serial
    new_certs_dir = .
    certificate = ca.pem
    private_key = ca.key
    default_md = sha256
    policy = names
    unique_subject = no
    [names]
    commonName = supplied
    [leaf]
    basicConstraints = CA:FALSE
    extendedKeyUsage = serverAuth
    subjectAltName = IP:127.0.0.1
    """)
    openssl(directory, "req", "-config", "ca.cnf", "-new", "-x509", "-days", "30",
            "-newkey", "rsa:2048", "-nodes", "-keyout", "ca.key", "-out", "ca.pem",
            "-subj", f"/CN=Badger fixture {directory.name}")


def make_leaf(directory, name, start, end):
    openssl(directory, "req", "-config", "ca.cnf", "-new", "-newkey", "rsa:2048", "-nodes",
            "-keyout", f"{name}.key", "-out", f"{name}.csr", "-subj", "/CN=127.0.0.1")
    openssl(directory, "ca", "-config", "ca.cnf", "-batch", "-notext", "-extensions", "leaf",
            "-startdate", start.strftime("%y%m%d%H%M%SZ"), "-enddate", end.strftime("%y%m%d%H%M%SZ"),
            "-in", f"{name}.csr", "-out", f"{name}.pem")
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(directory / f"{name}.pem", directory / f"{name}.key")
    return context


class Fixture(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        assert self.path == "/v1/chat/completions"
        assert self.headers["Authorization"] == "Bearer fake-tls-key"
        self.rfile.read(int(self.headers["Content-Length"]))
        payload = json.dumps({"choices": [{"delta": {"content": self.server.reply}}]})
        body = f"data: {payload}\n\ndata: [DONE]\n\n".encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")  # Force the next call to negotiate TLS.
        self.end_headers()
        self.wfile.write(body)
        self.server.replies.append(self.server.reply)


def serve(listener, contexts, replies, errors):
    try:
        for index, (context, reply) in enumerate(zip(contexts, ("original", "renewed", "untrusted"))):
            connection, address = listener.accept()
            with connection:
                connection.settimeout(5)
                try:
                    with context.wrap_socket(connection, server_side=True) as stream:
                        Fixture(stream, address, SimpleNamespace(reply=reply, replies=replies))
                except (ssl.SSLError, BrokenPipeError, ConnectionResetError):
                    if index != 2:
                        raise
    except Exception as error:
        errors.append(error)


def main():
    with tempfile.TemporaryDirectory(prefix="badger-tls-") as tmp:
        trusted, rogue = Path(tmp) / "trusted", Path(tmp) / "rogue"
        for directory in (trusted, rogue):
            make_ca(directory)
        today = dt.datetime.now(dt.timezone.utc)
        day = dt.timedelta(days=1)
        first_clock = today + 2 * day
        renewed_clock = today + 4 * day
        contexts = [
            make_leaf(trusted, "original", today + day, today + 10 * day),
            make_leaf(trusted, "renewed", today + 3 * day, today + 10 * day),
            make_leaf(rogue, "rogue", today + day, today + 10 * day),
        ]
        replies, errors = [], []
        with socket.create_server(("127.0.0.1", 0)) as listener:
            listener.settimeout(60)
            fixture = threading.Thread(target=serve, args=(listener, contexts, replies, errors), daemon=True)
            fixture.start()
            port = listener.getsockname()[1]
            subprocess.run([
                "zig", "run", "--dep", "badger", "-Mroot=tests/provider_tls_probe.zig", "-Mbadger=src/root.zig", "--",
                f"https://127.0.0.1:{port}/v1", str(trusted / "ca.pem"),
                str(int(first_clock.timestamp())), str(int(renewed_clock.timestamp())),
            ], cwd=REPO, check=True, timeout=60)
            fixture.join(timeout=5)
            assert not fixture.is_alive(), "TLS fixture did not finish"
        if errors:
            raise errors[0]
        assert replies == ["original", "renewed"], replies
        print("Provider accepted the renewed certificate and rejected the untrusted issuer.")


if __name__ == "__main__":
    main()

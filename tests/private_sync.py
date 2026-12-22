"""Disposable credentials, two Swift clients and a real SQLite server."""
import base64
from contextlib import contextmanager
from concurrent.futures import ThreadPoolExecutor
import json
import hashlib
from http.server import BaseHTTPRequestHandler, HTTPServer
from threading import Thread
import struct
import os
from pathlib import Path
import secrets
import subprocess
import tempfile
from urllib.error import HTTPError
from urllib.request import Request, urlopen

from admin_retention import copy_database


share, other = secrets.token_hex(16), secrets.token_hex(16)
writer, reader, second = (secrets.token_hex(32) for _ in range(3))
key = base64.b64encode(secrets.token_bytes(32)).decode()


@contextmanager
def server(db, grants):
    with subprocess.Popen(["target/debug/cairn-server", db, grants], text=True,
                          env=dict(os.environ, CAIRN_PORT="0"), stdout=subprocess.PIPE) as proc:
        try:
            url = proc.stdout.readline().strip()
            assert url.startswith("http://127.0.0.1:")
            yield url
        finally:
            if proc.poll() is None:
                proc.kill()


def client(url, directory, command, token=reader, secret=key):
    subprocess.run(["target/private-probe", directory, url.split(":")[-1], command],
                   check=True, timeout=25, env=dict(os.environ, TEST_SHARE=share,
                                                   TEST_TOKEN=token, TEST_KEY=secret))


def grant(share, token, write):
    return dict(share=share, token_hash=hashlib.sha256(token.encode()).hexdigest(), write=write)


def request(url, path, token, data=None, room=share, expected=None):
    req = Request(f"{url}/v1/shares/{room}/{path}", method="GET" if data is None else "PUT",
                  data=data, headers={"Authorization": f"Bearer {token}"} if token else {})
    if expected is not None:
        req.add_header("X-Cairn-Expected", expected)
    try:
        with urlopen(req, timeout=5) as response:
            return response.status, response.read()
    except HTTPError as error:
        return error.code, error.read()


def cached_record(path):
    record = path.read_bytes()
    return {"id": record[:32].decode("ascii"), "data": base64.b64encode(record[32:]).decode("ascii")}


def check_batch_errors(root, queue):
    def frame(item, sequence):
        data = base64.b64decode(item["data"])
        return item["id"].encode() + struct.pack(">QI", sequence, len(data)) + data

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            assert self.headers["X-Cairn-Batch"] == "1"
            self.send_response(200)
            self.send_header("X-Cairn-Batch", "1")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)

        def log_message(self, *args):
            pass

    first, following = frame(queue[0], 1), frame(queue[1], 2)
    with HTTPServer(("127.0.0.1", 0), Handler) as http:
        thread = Thread(target=http.serve_forever, daemon=True)
        thread.start()
        try:
            for tail in [following[:40], following[:-1], frame(queue[1], 3),
                         frame(queue[1], 2**64 - 1), following[:-1] + bytes([following[-1] ^ 1])]:
                payload = first + tail
                client(f"http://127.0.0.1:{http.server_port}", root, "badBatch")
                assert not list((root / share).glob("1.*"))
        finally:
            http.shutdown()
            thread.join()


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    db, grants = root / "log.sqlite", root / "grants.json"
    grants.write_text(json.dumps([grant(share=share, token=writer, write=True),
                                  grant(share=share, token=reader, write=False),
                                  grant(share=other, token=second, write=True)]))
    grants.chmod(0o600)
    a, b = root / "A", root / "B"
    for mode in ["retry-batch", "replace-batch"]:
        directory = root / mode
        with server(root / (mode + ".sqlite"), grants) as url:
            client(url, directory, "stage-batch")
            queued = json.loads((directory / share / "outbox.json").read_bytes())
            client(url, directory, mode, writer)
            cached = [cached_record(directory / share / f"{n}.bin") for n in (1, 2)]
            if mode == "retry-batch":
                assert cached == queued
            else:
                assert not {item["id"] for item in cached} & {item["id"] for item in queued}
    with server(root / "parts.sqlite", grants) as url:
        client(url, root / "uploader", "part", writer)
        # A second writer hasn't seen the first part. Its PUT must not skip it.
        client(url, root / "other-writer", "gap", writer)
        client(url, root / "uploader", "resume", writer)
    with server(db, grants) as url:
        assert request(url, "next/start", hashlib.sha256(writer.encode()).hexdigest())[0] == 403
        client(url, a, "queue", writer)
        client(url, a, "denied")
        queue = json.loads((a / share / "outbox.json").read_text())
        check_batch_errors(root / "bad-batch", queue)
        op = "ops/" + queue[0]["id"]
        body = base64.b64decode(queue[0]["data"])
        assert request(url, "next/start", None)[0] == 401
        assert request(url, "next/start", second)[0] == 403
        assert request(url, op, writer, b"x" * 1048577)[0] == 413
        # Commit while the sender still has its original pending operation.
        with ThreadPoolExecutor(4) as pool:
            results = list(pool.map(lambda _: request(url, op, writer, body), range(8)))
        assert results == [(200, b"1")] * 8
        # A duplicate acknowledgment wins over a moved head, but a fresh stale commit loses.
        assert request(url, op, writer, body, expected="start") == (200, b"1")
        assert request(url, "ops/" + secrets.token_hex(16), writer, body, expected="start")[0] == 412
        assert request(url, op, writer, body + b"x")[0] == 409
        # Replace permissions under a running server. Never continue with stale access.
        original_grants = grants.read_bytes()
        grants.write_text("{")
        assert request(url, "next/start", writer)[0] == 503
        assert request(url, op, writer, body)[0] == 503
        # A managed group cannot also authorize static device grants.
        grants.write_text(json.dumps([dict(grant(share, writer, True), folder_only=True, owner=True),
                                      dict(grant(share, reader, False), folder_only=True)]))
        assert request(url, "next/start", reader)[0] == 503
        grants.write_text(json.dumps([dict(grant(share, writer, True), folder_only=True)]))
        assert request(url, "next/start", writer)[0] == 403
        assert request(url, op, writer, body)[0] == 403
        grants.write_text(json.dumps([grant(share, writer, False)]))
        assert request(url, "next/start", writer)[0] == 200
        assert request(url, op, writer, body)[0] == 403
        grants.write_text("[]")
        assert request(url, "next/start", writer)[0] == 403
        grants.write_bytes(original_grants)
        assert request(url, "next/start", second, room=other)[0] == 204
        assert request(url, op, second, body, other) == (200, b"1")
    old = root / "old.sqlite"
    copy_database(db, old)
    with server(db, grants) as url:
        client(url, a, "push", writer)
        client(url, root / "batched", "batch")
        # Simulate a crash before the cursor commit, with a legacy record
        # and a conflicting binary record already present.
        mixed = root / "mixed"
        cache = mixed / share
        cache.mkdir(parents=True)
        legacy = json.dumps(queue[0]).encode()
        (cache / "1.json").write_bytes(legacy)
        second_record = (root / "batched" / share / "2.bin").read_bytes()
        damaged = second_record[:-1] + bytes([second_record[-1] ^ 1])
        (cache / "2.bin").write_bytes(damaged)
        client(url, mixed, "conflicting-cache")
        assert not (cache / "cursor.json").exists()
        assert (cache / "2.bin").read_bytes() == damaged
        (cache / "2.bin").write_bytes(second_record)
        client(url, mixed, "batch")
        assert (cache / "1.json").read_bytes() == legacy and not (cache / "1.bin").exists()
        assert cached_record(cache / "3.bin") == queue[2]
        client(url, mixed, "pull")
        (cache / "2.bin").write_bytes(damaged)
        client(url, mixed, "tampered-cache")
        client(url, b, "reject", secret=base64.b64encode(secrets.token_bytes(32)).decode())
        client(url, b, "pull")
        client(url, a, "pull", writer)
    for marker in [b"Secret trail", b"Field journal.md", b"Flag.png", b"Renamed.md",
                   b"\x89PNG\r\n\x1a\n", writer.encode(), key.encode()]:
        assert not any(marker in path.read_bytes() for path in root.glob("log.sqlite*"))
    restored = root / "restored.sqlite"
    copy_database(db, restored)
    with server(restored, grants) as url:
        client(url, b, "pull")
        client(url, root / "clean", "pull")
    with server(old, grants) as url:
        client(url, b, "stale")
        client(url, a, "queue", writer)
        client(url, a, "stalePush", writer)
    with server(root / "tampered.sqlite", grants) as url:
        damaged = body[:-1] + bytes([body[-1] ^ 1])
        assert request(url, op, writer, damaged)[0] == 200
        client(url, root / "tampered", "reject")
    grants.write_text(json.dumps([grant(share=share, token=reader, write=False)]))
    with server(db, grants) as url:
        client(url, a, "denied", writer)
        assert request(url, "next/start", writer)[0] == 403
        client(url, b, "pull")
    print("Private sync passed: retry, isolation, encryption, restart, clean restore and stale cursor")

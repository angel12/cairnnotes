"""Phase 7.3 operations against a running server: health, metrics auth, quotas (507),
the audit tail, a short load run and a disaster-recovery restore.

Run after `cargo build -p cairn-server`; CAIRN_SERVER overrides the binary.
"""
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import secrets
import shutil
import subprocess
import sys
import tempfile
from urllib.error import HTTPError
from urllib.request import Request, urlopen

os.umask(0o077)

BINARY = os.environ.get("CAIRN_SERVER", "target/debug/cairn-server")
ROOT = Path(__file__).resolve().parent.parent


def digest(token):
    return hashlib.sha256(token.encode()).hexdigest()


def call(url, path, token=None, body=None, method=None):
    req = Request(url + path, data=body, method=method or ("GET" if body is None else "PUT"))
    if token is not None:
        req.add_header("Authorization", f"Bearer {token}")
    try:
        with urlopen(req, timeout=10) as response:
            return response.status, response.read(), response.headers
    except HTTPError as error:
        return error.code, error.read(), error.headers


@contextmanager
def serve(root, **env):
    env = {**os.environ, "CAIRN_PORT": "0", "CAIRN_WEB_ORIGIN": "", "CAIRN_METRICS_TOKEN": "",
           "CAIRN_QUOTAS": "", **env}
    with subprocess.Popen([BINARY, root / "db", root / "grants"], env=env, text=True,
                          stdout=subprocess.PIPE) as proc:
        try:
            url = proc.stdout.readline().strip()
            assert url.startswith("http://127.0.0.1:"), url
            yield url
        finally:
            proc.terminate()


def op(url, share, token, size, ident=None):
    ident = ident or secrets.token_hex(16)
    status, _, _ = call(url, f"/v1/shares/{share}/ops/{ident}", token, os.urandom(size))
    return status


def replay(url, share, token):
    cursor, bodies = "start", []
    while True:
        status, body, headers = call(url, f"/v1/shares/{share}/next/{cursor}", token)
        if status == 204:
            return bodies
        assert status == 200, status
        cursor = headers["x-cairn-id"]
        bodies.append(body)


def metric(text, name):
    for line in text.splitlines():
        if line.startswith(name + " "):
            return float(line.split()[1])
    raise AssertionError(f"{name} missing")


def run(root):
    small, large = (secrets.token_hex(16) for _ in range(2))
    token, token2 = (secrets.token_hex(32) for _ in range(2))
    monitor = secrets.token_hex(32)
    (root / "grants").write_text(json.dumps([
        dict(share=small, token_hash=digest(token), write=True),
        dict(share=large, token_hash=digest(token2), write=True)]))
    (root / "quotas.json").write_text(json.dumps({"default": 1000, "shares": {large: 100_000}}))

    # Monitoring is off without a token; short tokens refuse to start.
    with serve(root) as url:
        assert call(url, "/healthz")[:2] == (200, b"ok\n")
        assert call(url, "/metrics", monitor)[0] == 404
    short = subprocess.run([BINARY, root / "db", root / "grants"], capture_output=True,
                           env=dict(os.environ, CAIRN_PORT="0", CAIRN_METRICS_TOKEN="short"))
    assert short.returncode != 0 and b"CAIRN_METRICS_TOKEN" in short.stderr

    with serve(root, CAIRN_METRICS_TOKEN=monitor, CAIRN_QUOTAS=str(root / "quotas.json")) as url:
        for path in ["/metrics", "/ops/v1/status", "/ops/v1/audit"]:
            assert call(url, path)[0] == 401
            assert call(url, path, "x" * 64)[0] == 401
        # The default quota bounds a share; the override lets another grow.
        assert op(url, small, token, 600) == 200
        assert op(url, small, token, 600) == 507
        assert op(url, small, token, 300) == 200
        assert op(url, large, token2, 5000) == 200
        assert call(url, f"/v1/shares/{small}/next/start", "wrong")[0] == 403
        assert len(replay(url, small, token)) == 2

        status, body, headers = call(url, "/metrics", monitor)
        assert status == 200 and headers["Content-Type"].startswith("text/plain; version=0.0.4")
        assert headers["Cache-Control"] == "no-store"
        text = body.decode()
        assert metric(text, "cairn_quota_rejections_total") == 1
        assert metric(text, "cairn_http_denied_total") >= 3
        assert metric(text, "cairn_storage_payload_bytes") >= 5900
        assert metric(text, "cairn_quota_default_bytes") == 1000
        assert metric(text, "cairn_shares_near_quota") == 1
        assert 'cairn_http_requests_total{route="ops",class="5xx"} 1' in text
        assert token not in text and digest(token) not in text

        status, body, _ = call(url, "/ops/v1/status", monitor)
        state = json.loads(body)
        assert state["quota_rejections"] == 1 and state["errors"] == 1 and state["quota_bytes"] == 1000
        largest = {s["share"]: s for s in state["storage"]["largest_shares"]}
        assert largest[small]["quota_bytes"] == 1000 and largest[small]["percent"] == 90
        assert largest[large]["quota_bytes"] == 100_000

        status, body, _ = call(url, f"/ops/v1/audit?limit=50&share={small}", monitor)
        rows = json.loads(body)["audit"]
        actions = {(r["action"], r["status"]) for r in rows}
        assert ("http.ops.put", 507) in actions and ("http.next.get", 403) in actions, rows
        denied = next(r for r in rows if r["status"] == 403)
        assert denied["actor"] == digest("wrong")[:16]
        assert all(set(r) == {"at", "action", "actor", "share", "status"} for r in rows)
        assert call(url, "/ops/v1/audit?limit=0", monitor)[0] == 400
        assert call(url, "/ops/v1/audit?share=../x", monitor)[0] == 400
        quota_rows = json.loads(call(url, "/ops/v1/audit?share=*", monitor)[1])["audit"]
        assert {r["action"] for r in quota_rows} == {"quota.set"}

        # Only the first frame fits in the remaining 100 bytes. Neither may commit.
        frames = b"".join(secrets.token_hex(16).encode() + (80).to_bytes(4, "big") + os.urandom(80)
                          for _ in range(2))
        req = Request(f"{url}/v1/shares/{small}/parts", data=frames, method="PUT",
                      headers={"Authorization": f"Bearer {token}", "X-Cairn-Retention": "1"})
        try:
            urlopen(req, timeout=10)
            raise AssertionError("Batch exceeded quota")
        except HTTPError as error:
            assert error.code == 507
        assert len(replay(url, small, token)) == 2

        # Health reflects the grants file the server re-reads.
        good = (root / "grants").read_bytes()
        (root / "grants").write_text("not json")
        assert call(url, "/healthz")[0] == 503
        (root / "grants").write_bytes(good)
        assert call(url, "/healthz")[0] == 200

    # Restarting without CAIRN_QUOTAS keeps the stored quotas.
    with serve(root) as url:
        assert op(url, small, token, 600) == 507
        before = {small: replay(url, small, token), large: replay(url, large, token2)}

    # A stopped server leaves everything in the main database file.
    log = root / "db-wal"
    assert not log.exists() or log.stat().st_size == 0

    # Disaster recovery: drill, then lose the store and restore from the backup.
    env = dict(os.environ, CAIRN_SERVER=str(Path(BINARY).resolve()))
    script = ROOT / "scripts" / "disaster-recovery.sh"
    drill = subprocess.run([script, "drill", root / "db", root / "grants", root / "drill"],
                           env=env, capture_output=True, text=True)
    assert drill.returncode == 0, drill.stderr + drill.stdout
    assert "Drill passed" in drill.stdout
    backup = next((root / "drill" / "backups").glob("cairn-*.sqlite")).resolve()
    (root / "db").unlink()
    refused = subprocess.run([script, "restore", backup, root / "drill" / "restored"],
                             env=env, capture_output=True, text=True)
    assert refused.returncode != 0 and "not empty" in refused.stderr
    restored = root / "restored"
    done = subprocess.run([script, "restore", backup, restored], env=env, capture_output=True, text=True)
    assert done.returncode == 0, done.stderr + done.stdout
    assert oct(restored.stat().st_mode & 0o777) == "0o700"
    assert oct((restored / "cairn.sqlite").stat().st_mode & 0o777) == "0o600"
    shutil.copy(restored / "cairn.sqlite", root / "db")
    shutil.copy(restored / "grants.json", root / "grants")
    with serve(root, CAIRN_METRICS_TOKEN=monitor) as url:
        assert call(url, "/healthz")[0] == 200
        assert {small: replay(url, small, token), large: replay(url, large, token2)} == before
        assert op(url, small, token, 600) == 507, "quotas survive a restore"

    # A short, repeatable load run with integrity checks.
    load = subprocess.run([sys.executable, ROOT / "scripts" / "load-test.py", "--shares", "2",
                           "--writers", "4", "--ops", "25", "--readers", "2"],
                          env=env, capture_output=True, text=True)
    assert load.returncode == 0, load.stdout + load.stderr
    summary = json.loads(load.stdout)
    assert summary["ok"] and summary["ops_acknowledged"] == 100

    # --keep never replaces a store: the restored directory above holds cairn.sqlite.
    kept = (restored / "cairn.sqlite").read_bytes()
    refused = subprocess.run([sys.executable, ROOT / "scripts" / "load-test.py", "--keep", restored],
                             env=env, capture_output=True, text=True)
    assert refused.returncode == 2 and "new or empty directory" in refused.stderr
    assert (restored / "cairn.sqlite").read_bytes() == kept


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        run(Path(tmp))
    print("operations server checks passed")

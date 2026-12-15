"""Run the real vault client across process death and a cold database restore."""
from contextlib import contextmanager
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import tempfile
import time
import unicodedata


def pair(admin, action, device, url):
    return subprocess.check_output(["python3", "deploy/pair.py", action, device,
                                    "--directory", admin, "--server", url], text=True)


@contextmanager
def host(database, admin):
    with subprocess.Popen(["target/debug/cairn-server", database, admin/"grants.json"],
                          env=dict(os.environ, CAIRN_PORT="0"), text=True, stdout=subprocess.PIPE) as p:
        try:
            url = p.stdout.readline().strip()
            assert url.startswith("http://127.0.0.1:")
            yield url
        finally:
            p.kill()


def run(root, code, mode="sync"):
    return subprocess.check_output(["target/vault-sync-probe", root, mode],
                                   input=code, text=True, timeout=90)


def files(root):
    # Apple file APIs can materialize canonically equivalent decomposed names.
    # Compare the same Unicode spelling on both sides, keeping file bytes exact.
    return {unicodedata.normalize("NFC", str(p.relative_to(root))): p.read_bytes() for p in root.rglob("*")
            if p.is_file() and not any(s.startswith(".") for s in p.relative_to(root).parts)}


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    admin = root/"admin"
    source, fresh = root/"one", root/"two"
    db = root/"server.sqlite"
    shutil.copytree("tests/fixtures/Vault", source/"Vault")
    (fresh/"Vault").mkdir(parents=True)
    (source/"Vault"/"Media.bin").write_bytes(os.urandom(5 * 1024 * 1024))
    # A standalone test host is assigned a random loopback port on each start.
    def code_for(url, code):
        import base64
        import json
        data = json.loads(base64.b64decode(code))
        data["server"] = url
        return base64.b64encode(json.dumps(data).encode()).decode() + "\n"

    missing = subprocess.run(["python3", "deploy/pair.py", "issue", "mac", "--directory", admin],
                             capture_output=True, text=True)
    assert missing.returncode == 2 and "Run init" in missing.stderr and "Traceback" not in missing.stderr
    first = pair(admin, "init", "mac", "http://127.0.0.1:47392")
    second = pair(admin, "issue", "phone", "http://127.0.0.1:47392")
    credentials = json.loads((admin/"recovery.json").read_text())
    grants = (admin/"grants.json").read_bytes()
    (admin/"grants.json").unlink()
    assert subprocess.check_output(["python3","deploy/pair.py","export","--directory",admin]) == b""
    assert (admin/"grants.json").read_bytes() == grants
    for grant in credentials["devices"].values():
        assert grant["token"] not in (admin/"grants.json").read_text()
    with host(db, admin) as url:
        with subprocess.Popen(["target/vault-sync-probe", source, "sync"],
                              stdin=subprocess.PIPE, text=True) as client:
            try:
                client.stdin.write(code_for(url, first))
                client.stdin.close()
                with sqlite3.connect(db) as con:
                    deadline = time.monotonic() + 30
                    while con.execute("SELECT COUNT(*) FROM ops").fetchone()[0] < 2:
                        assert client.poll() is None and time.monotonic() < deadline
                        time.sleep(0.005)
            finally:
                client.kill()
        assert client.returncode == -9
        assert "versions 0" in run(fresh, code_for(url, second), "preview")
        assert not files(fresh/"Vault")
        run(source, code_for(url, first))
        assert "versions 1 changes 0" in run(source, code_for(url, first), "preview")
    backup = root/"restored.sqlite"
    shutil.copyfile(db, backup)
    recovered = pair(admin, "issue", "recovered", "http://127.0.0.1:47392")
    with host(backup, admin) as url:
        assert "versions 1" in run(fresh, code_for(url, recovered))
        assert files(source/"Vault") == files(fresh/"Vault")
        assert not (fresh/"Vault"/".obsidian").exists()
        assert "changes 0" in run(fresh, code_for(url, recovered), "preview")
    print("Vault restore passed: interrupted transfer, fresh credentials, links and attachment bytes")

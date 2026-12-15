"""Run the real vault client across process death and a cold database restore."""
from contextlib import contextmanager
import base64
from urllib.error import HTTPError
from urllib.request import Request, urlopen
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
        data = json.loads(base64.b64decode(code))
        data["server"] = url
        return base64.b64encode(json.dumps(data).encode()).decode() + "\n"

    missing = subprocess.run(["python3", "deploy/pair.py", "issue", "mac", "--directory", admin],
                             capture_output=True, text=True)
    assert missing.returncode == 2 and "Run init" in missing.stderr and "Traceback" not in missing.stderr
    first = pair(admin, "init", "mac", "http://127.0.0.1:47392")
    second = pair(admin, "issue", "phone", "http://127.0.0.1:47392")
    denied = subprocess.run(["python3", "deploy/pair.py", "issue", "guest", "--shared-folder",
                             "--directory", admin, "--server", "https://example.org"],
                            capture_output=True, text=True)
    assert denied.returncode == 2 and "--shared-folder" in denied.stderr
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


# Use separate share credentials and different local folder names on each device.
with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    admin = root/"group"
    owner, guest = root/"owner", root/"guest"
    shared, received = owner/"Vault"/"Trips", guest/"Vault"/"Incoming"
    for folder in (shared, received):
        folder.mkdir(parents=True)
    (owner/"Vault"/"Private.md").write_text("outside")
    (guest/"Vault"/"Personal.md").write_text("unshared")
    (shared/".private").write_text("hidden")
    (shared/"Plan.md").write_text("original")

    def manage(*args):
        return subprocess.check_output(["python3", "deploy/pair.py", *args,
                                        "--directory", admin], text=True)

    def member(device, code, command):
        folder = "Trips" if device == owner else "Incoming"
        return subprocess.check_output(["target/vault-sync-probe", device, command, folder],
                                       input=code, text=True, timeout=20)

    first = manage("init", "owner", "--shared-folder", "--server", "http://127.0.0.1:47392")
    with host(root/"group.sqlite", admin) as url:
        first = code_for(url, first)
        def control(code, *args):
            return subprocess.check_output(["target/vault-sync-probe", owner, *args],
                                           input=code, text=True, timeout=20)

        def api(code, change=None, path="members", epoch=None):
            auth = json.loads(base64.b64decode(code))
            headers = {"Authorization": "Bearer " + auth["token"], "X-Cairn-Scope": "folder",
                       "Content-Type": "application/json"}
            if epoch is not None:
                headers["X-Cairn-Epoch"] = str(epoch)
            request = Request(url + "/v1/shares/" + auth["share"] + "/" + path,
                              headers=headers, data=json.dumps(change).encode() if change else None)
            try:
                with urlopen(request, timeout=5) as response:
                    return response.status, response.read()
            except HTTPError as error:
                return error.code, error.read()

        expired = control(first, "invite", "expired", "viewer")
        with sqlite3.connect(root/"group.sqlite") as con:
            con.execute("UPDATE members_v1 SET expires=0")
        control(expired, "used")
        ticket = control(first, "invite", "guest", "viewer")
        assert [m["label"] for m in json.loads(api(first)[1])["members"]] == ["guest"]
        second = control(ticket, "claim")
        control(ticket, "used")
        remaining = control(control(first, "invite", "keeper", "editor"), "claim")
        report = json.loads(api(first)[1])
        guest_id = json.loads(base64.b64decode(second))["memberID"]
        change = dict(action="revoke", id=guest_id, version=report["version"])
        assert api(second, change)[0] == 403
        assert api(first, {**change, "version": 0})[0] == 412
        assert api(first, change)[0] == 400  # missing replacement keys rolls back removal
        assert json.loads(api(first)[1]) == report
        assert api(ticket)[0] == 403 and api(second)[0] == 200
        assert json.loads(api(second)[1])["members"] == []
        member(owner, first, "reject-root")
        assert "editor true" in member(owner, first, "sync")
        assert "viewer true" in member(guest, second, "sync")
        assert files(received) == {"Plan.md": b"original"}
        (received/"Plan.md").write_text("offline")
        assert "viewer false" in member(guest, second, "preview")
        control(first, "role", "guest", "editor")
        with subprocess.Popen(["target/vault-sync-probe", guest, "downgrade", "Incoming"],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as client:
            try:
                client.stdin.write(second)
                client.stdin.flush()
                assert client.stdout.readline().strip() == "ready"
                control(first, "role", "guest", "viewer")
                client.communicate("apply\n", timeout=20)
                assert client.returncode == 0
            finally:
                client.kill()
        assert (received/"Plan.md").read_text() == "offline"
        assert "versions 1 changes 0" in member(owner, first, "preview")
        control(first, "role", "guest", "editor")
        member(guest, second, "sync")
        member(owner, first, "sync")
        assert files(shared) == {"Plan.md": b"offline"}
        (received/"Plan.md").write_text("local after last sync")
        outstanding = control(first, "invite", "later", "viewer")
        control(first, "revoke", "guest")
        assert api(second, path="next/start", epoch=1)[0] == 403
        assert api(remaining, path="next/start", epoch=0)[0] == 412
        member(guest, second, "revoked")
        assert (received/"Plan.md").read_text() == "local after last sync"
        assert "versions 2 changes 0" in member(owner, first, "preview")
        # A remaining editor can decrypt earlier history and post-rotation edits.
        keeper = root/"keeper"
        (keeper/"Vault"/"Incoming").mkdir(parents=True)
        (shared/"Plan.md").write_text("new epoch")
        member(owner, first, "sync")
        member(keeper, remaining, "sync")
        assert files(keeper/"Vault"/"Incoming") == {"Plan.md": b"new epoch"}
        # A ticket issued before rotation must also open the new bundle.
        later = root/"later"
        (later/"Vault"/"Incoming").mkdir(parents=True)
        member(later, control(outstanding, "claim"), "sync")
        assert files(later/"Vault"/"Incoming") == {"Plan.md": b"new epoch"}
        with sqlite3.connect(root/"group.sqlite") as con:
            assert con.execute("SELECT epoch FROM groups_v1").fetchone() == (1,)
            assert con.execute("SELECT substr(envelope,1,4) FROM ops ORDER BY seq DESC LIMIT 1").fetchone()[0] == bytes([0,0,0,1])
        member(guest, second, "revoked")
        manage("revoke", "owner")
        member(owner, first, "revoked")
    print("Shared folder passed: scope, viewer, promotion, mid-preview downgrade and revocation")

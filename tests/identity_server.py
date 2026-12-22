"""Phase 7.2 native account sessions against a running Cairn server.

Run from the repository root after `cargo build -p cairn-server`.
"""
from contextlib import contextmanager
import json
import os
from pathlib import Path
import secrets
import socket
import sqlite3
import subprocess
import tempfile
import time

from admin_retention import BINARY, call, digest, grant
from admin_web import Client

os.umask(0o077)

AUDIT = """CREATE TABLE IF NOT EXISTS audit_v1(at INTEGER NOT NULL, action TEXT NOT NULL,
    actor TEXT, share TEXT, status INTEGER NOT NULL)"""


@contextmanager
def serve(root, key):
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        port = listener.getsockname()[1]
    origin = f"http://127.0.0.1:{port}"
    env = dict(os.environ, CAIRN_BIND="127.0.0.1", CAIRN_PORT=str(port),
               CAIRN_WEB_ORIGIN=origin, CAIRN_WEB_BOOTSTRAP=key,
               CAIRN_WEB_BACKUPS=str(root / "copies"))
    with open(root / "log", "a") as log, subprocess.Popen(
            [BINARY, root / "db", root / "grants"], env=env, text=True,
            stdout=subprocess.PIPE, stderr=log) as proc:
        try:
            assert proc.stdout.readline().strip() == origin
            yield origin
        finally:
            proc.terminate()


def native(url, action, bearer="", expected=200, origin=None, marker="1", **fields):
    headers = {"Content-Type": "application/json", "X-Cairn-Account": marker}
    if origin:
        headers["Origin"] = origin
    status, body, result = call(url, "/v1/account", bearer, json.dumps(
        dict(fields, action=action)).encode(), method="POST", headers=headers)
    assert status == expected, (action, status, expected)
    if status == 200:
        assert result["Cache-Control"] == "no-store"
        return json.loads(body)


def run(root):
    key, private, owner, other = (secrets.token_hex(32) for _ in range(4))
    vault, folder, spare = (secrets.token_hex(16) for _ in range(3))
    (root / "grants").write_text(json.dumps([
        grant(vault, private, True), grant(spare, other, False),
        grant(folder, owner, True, folder_only=True, owner=True)]))
    with sqlite3.connect(root / "db") as db:
        db.execute(AUDIT)
    admin = dict(email="ops@example.org", password=secrets.token_hex(16))
    member = dict(email="reader@example.org", password=secrets.token_hex(16))
    snapshot = f"/v1/shares/{vault}/next/start"
    members = f"/v1/shares/{folder}/members"
    secrets_seen = [private, owner, other, admin["password"], member["password"]]
    with serve(root, key) as url:
        console = Client(url)
        console.api("setup", key=key, name="Admin", **admin)
        uid = console.api("create", name="Reader", admin=False, **member)["id"]

        # Browsers cannot reach the native API.
        native(url, "signin", expected=403, origin="https://evil.example", **member)
        native(url, "signin", expected=403, marker="0", **member)
        native(url, "signin", expected=401, email=member["email"], password="x" * 16)
        # Known and unknown emails answer alike, including short or missing passwords.
        for fields, status in [({}, 400), ({"password": "abc"}, 401)]:
            for email in [member["email"], "nobody@example.org"]:
                native(url, "signin", expected=status, email=email, **fields)
        native(url, "me", expected=401)
        # Unauthenticated command names are client-chosen and never recorded.
        native(url, "evil-label-" + "x" * 40, "not-a-session", expected=401)

        first = native(url, "signin", label="Reader iPhone", platform="iOS", **member)
        assert first["user"]["id"] == uid and "password" not in json.dumps(first)
        secrets_seen += [first["access"], first["refresh"]]
        assert native(url, "me", first["access"])["session"] == first["session"]
        assert native(url, "shares", first["access"]) == {"shares": []}

        # A paired credential can be linked and revoked without affecting its issuer.
        child = secrets.token_hex(32)
        assert call(url, f"/v1/shares/{vault}/private-devices/{digest(child)}", private, method="PUT")[0] == 204
        child_session = native(url, "signin", label="Paired device", **member)
        native(url, "link", child_session["access"], share=vault, token=child)
        native(url, "revoke", first["access"], id=child_session["session"])
        assert call(url, snapshot, child)[0] == 403
        assert call(url, snapshot, private)[0] in (200, 204)
        console.api("revokePairing", share=vault, hash=digest(child))

        # Proof of possession links a credential to this session.
        native(url, "link", first["access"], 403, share=vault, token=secrets.token_hex(32))
        assert native(url, "link", first["access"], share=vault, token=private)["owner"] is False
        listed = native(url, "shares", first["access"])["shares"]
        assert [(s["share"], s["kind"]) for s in listed] == [(vault, "private")]
        assert listed[0]["devices"][0]["this_device"] is True
        assert call(url, snapshot, private)[0] in (200, 204)

        # Rotation replaces both tokens. Replaying a rotated refresh token
        # revokes the session and its linked credential immediately.
        lost = native(url, "refresh", refresh=first["refresh"])
        # The reply never arrived, so the device presents its old token again.
        second = native(url, "refresh", refresh=first["refresh"])
        secrets_seen += [lost["access"], lost["refresh"]]
        native(url, "me", lost["access"], 401)
        assert call(url, snapshot, private)[0] in (200, 204)
        secrets_seen += [second["access"], second["refresh"]]
        assert second["session"] == first["session"] and second["refresh"] != first["refresh"]
        native(url, "me", first["access"], 401)
        native(url, "me", second["access"])
        native(url, "refresh", expected=401, refresh=first["refresh"])
        native(url, "me", second["access"], 401)
        native(url, "refresh", expected=401, refresh=second["refresh"])
        assert call(url, snapshot, private)[0] == 403

        # The thief's copy of the credential cannot undo the revocation.
        third = native(url, "signin", label="Reader Mac", platform="macOS", **member)
        secrets_seen += [third["access"], third["refresh"]]
        native(url, "link", third["access"], 409, share=vault, token=private)
        sessions = native(url, "sessions", third["access"])["sessions"]
        assert {s["id"]: s["active"] for s in sessions} == {
            first["session"]: False, child_session["session"]: False, third["session"]: True}
        # An administrator's explicit reassignment restores it.
        console.api("link", share=vault, hash=digest(private), user=uid)
        assert call(url, snapshot, private)[0] in (200, 204)
        native(url, "link", third["access"], share=vault, token=private)

        # Remote revocation from another device of the same account.
        fourth = native(url, "signin", label="Reader iPad", platform="iPadOS", **member)
        secrets_seen += [fourth["access"], fourth["refresh"]]
        result = native(url, "revoke", fourth["access"], id=third["session"])
        assert result == {"sessions": 1, "denied": [vault], "retained": []}
        assert call(url, snapshot, private)[0] == 403
        native(url, "me", third["access"], 401)
        native(url, "revoke", fourth["access"], 404, id="0" * 32)

        # Signing out keeps sync credentials unless asked to revoke them.
        native(url, "link", fourth["access"], share=spare, token=other)
        assert native(url, "signout", fourth["access"])["denied"] == []
        assert call(url, f"/v1/shares/{spare}/next/start", other)[0] in (200, 204)
        native(url, "me", fourth["access"], 401)

        # Owner credentials stay usable so the folder is never orphaned.
        ops = native(url, "signin", label="Ops Mac", platform="macOS", **admin)
        secrets_seen += [ops["access"], ops["refresh"]]
        assert native(url, "link", ops["access"], share=folder, token=owner)["owner"] is True
        kinds = {s["share"]: s for s in native(url, "shares", ops["access"])["shares"]}
        assert kinds[folder]["kind"] == "folder" and kinds[folder]["devices"][0]["role"] == "owner"
        assert ops["session"] in {s["id"] for s in console.api("sessions")["sessions"]}
        # Members cannot see or revoke other accounts' sessions.
        reader = Client(url)
        reader.api("login", **member)
        assert all(s["user"] == uid for s in reader.api("sessions")["sessions"])
        reader.api("revokeSession", 403, session=ops["session"])
        result = console.api("revokeSession", session=ops["session"])
        assert result["retained"] == [folder] and result["denied"] == []
        assert call(url, members, owner)[0] == 200

        # Password and block changes end sessions without denying devices.
        fifth = native(url, "signin", **member)
        secrets_seen += [fifth["access"], fifth["refresh"]]
        native(url, "link", fifth["access"], share=spare, token=other)
        console.api("password", id=uid, password=secrets.token_hex(16))
        native(url, "me", fifth["access"], 401)
        native(url, "refresh", expected=401, refresh=fifth["refresh"])
        assert call(url, f"/v1/shares/{spare}/next/start", other)[0] in (200, 204)

        # A flood of unknown tokens stops writing, including the request middleware.
        def denials():
            with sqlite3.connect(root / "db") as db:
                return db.execute("SELECT count(*) FROM audit_denials_v1").fetchone()[0]
        before = denials()
        for _ in range(100):
            native(url, "me", secrets.token_hex(32), 401)
        time.sleep(0.5)
        assert denials() - before <= 30, denials() - before

    with sqlite3.connect(root / "db") as db:
        events = db.execute("SELECT action,actor,share,status FROM audit_v1 UNION ALL "
                            "SELECT action,actor,share,status FROM audit_denials_v1").fetchall()
        refusals = {a for a, _, _, s in db.execute(
            "SELECT action,actor,share,status FROM audit_denials_v1").fetchall()}
        stored = "\n".join(map(str, db.execute(
            "SELECT * FROM identity_sessions_v1 UNION ALL SELECT hash,session,at,0,0,0,0,0,0,0,0,0 "
            "FROM identity_spent_v1").fetchall()))
    actions = {(a, s) for a, _, _, s in events}
    assert {("account.signin", 401), ("account.signin", 200), ("account.refresh", 200),
            ("account.refresh_reuse", 401), ("account.revoke", 200), ("account.link", 409),
            ("console.revokeSession", 200), ("account.unauthenticated", 401)} <= actions, actions
    assert not any("evil-label" in a for a, *_ in events), events
    assert "account.signin" in refusals, "refused sign-ins live in the denial log"
    dump = (root / "log").read_text() + json.dumps(events) + stored
    for value in secrets_seen + [member["email"], admin["email"]]:
        assert value not in dump, "secret or email leaked into logs, audit or storage"
    print("Identity passed: native sign-in, rotation, reuse detection, revocation and discovery")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        run(Path(directory))

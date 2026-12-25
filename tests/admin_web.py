"""Console authentication, permissions and effects on a running Cairn server."""
from contextlib import contextmanager
import json
import os
from pathlib import Path
import secrets
import socket
import subprocess
import tempfile
import time

from admin_retention import BINARY, call, digest, grant


@contextmanager
def serve(root, key=None, enabled=True, stderr=None):
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        port = listener.getsockname()[1]
    origin = f"http://127.0.0.1:{port}"
    env = dict(os.environ, CAIRN_BIND="127.0.0.1", CAIRN_PORT=str(port),
               CAIRN_WEB_ORIGIN=origin if enabled else "", CAIRN_WEB_BOOTSTRAP=key or "",
               CAIRN_WEB_BACKUPS=str(root / "copies"))
    with subprocess.Popen([BINARY, root / "db", root / "grants"], env=env,
                          text=True, stdout=subprocess.PIPE, stderr=stderr) as proc:
        try:
            assert proc.stdout.readline().strip() == origin
            yield origin
        finally:
            proc.terminate()


class Client:
    def __init__(self, url, forwarded=None):
        self.url = url
        self.cookie = ""
        self.forwarded = forwarded

    def api(self, action, expected_status=200, origin=None, **fields):
        headers = {"Content-Type": "application/json", "Origin": origin or self.url,
                   "Cookie": self.cookie, "X-Cairn-Console": "1"}
        if self.forwarded:
            headers["X-Forwarded-For"] = self.forwarded
        status, body, result = call(self.url, "/app/api", "", json.dumps(
            dict(fields, action=action)).encode(), method="POST", headers=headers)
        assert status == expected_status, (action, status, expected_status)
        if status == 200:
            assert result["Cache-Control"] == "no-store"
            if "Set-Cookie" in result:
                cookie = result["Set-Cookie"]
                assert "HttpOnly" in cookie and "SameSite=Strict" in cookie
                self.cookie = cookie.split(";")[0]
            return json.loads(body)


def run(root):
    key, token, owner = (secrets.token_hex(32) for _ in range(3))
    share, folder = (secrets.token_hex(16) for _ in range(2))
    (root / "grants").write_text(json.dumps([grant(share, token, True)]))
    admin = dict(email="ops@example.org", password=secrets.token_hex(16))
    member = dict(email="reader@example.org", password=secrets.token_hex(16))
    snapshot = f"/v1/shares/{share}/next/start"
    membership = f"/v1/shares/{folder}/members"
    with serve(root, enabled=False) as url:
        assert call(url, "/app/", "")[0] == 404
    with serve(root, key) as url:
        a, b = Client(url), Client(url)
        assert a.api("state") == {"setup": True}
        a.api("setup", 403, key="bad", name="Admin", **admin)
        a.api("setup", 403, origin="https://other.example", key=key, name="Admin", **admin)
        a.api("create", 401)
        state = a.api("setup", key=key, name="Admin", **admin)
        assert state["me"]["admin"] and "password" not in str(state)
        me = state["me"]["id"]
        b.api("setup", 403, key=key, name="Admin", **admin)
        a.api("block", 403, id=me, blocked=True)
        a.api("delete", 403, id=me)
        a.api("edit", 403, id=me, name="Admin", admin=False, **admin)
        uid = a.api("create", name="Reader", admin=False, **member)["id"]
        a.api("create", 409, name="Reader", admin=True, **member)
        state = b.api("login", **member)
        assert set(state) == {"shares", "me", "devices"} and state["shares"] == []
        for action in ["backup", "apply", "revoke", "edit", "create", "delete", "newShare"]:
            b.api(action, 403)
        b.api("password", 403, id=me, password=secrets.token_hex(16))
        b.api("password", 400, id=uid, password="abcde")
        b.api("password", 403, id=uid, password="abcde", current="not it")
        b.api("password", 400, id=uid, password="abcd", current=member["password"])
        new_password = "abcde"
        b.api("password", id=uid, password=new_password, current=member["password"])
        member["password"] = new_password
        assert b.api("state") == {"setup": False}
        b.api("login", **member)
        b.api("link", 403, share=share, hash=digest(token), user=uid)
        b.api("link", share=share, token=token)
        a.api("link", 409, share=share, token=token)
        a.api("newShare", name="Design", share=folder, hash=digest(owner))
        assert len(b.api("state")["shares"]) == 1
        a.api("link", share=folder, hash=digest(owner), user=uid)
        assert call(url, snapshot, token)[0] == 204
        status, report, _ = call(url, membership, owner)
        assert status == 200
        invitation = dict(action="invite", id=secrets.token_hex(16), label="Office",
                          role="viewer", ticket=digest(secrets.token_hex(32)),
                          version=json.loads(report)["version"])
        invitation["wrapped"] = {invitation["id"]: "a" * 48}
        for hours, expected in [(0, 400), (721, 400), (2, 204)]:
            body = json.dumps(dict(invitation, lifetime_hours=hours)).encode()
            assert call(url, membership, owner, body, method="POST",
                        headers={"Content-Type": "application/json"})[0] == expected
        expires = json.loads(call(url, membership, owner)[1])["members"][0]["expires"]
        assert 7170 < expires - time.time() <= 7200
        a.api("block", id=uid, blocked=True)
        b.api("link", 401, share=share, token=token)
        b.api("login", 401, **member)
        assert call(url, snapshot, token)[0] == 403
        assert call(url, membership, owner)[0] == 403
        a.api("block", id=uid, blocked=False)
        assert call(url, snapshot, token)[0] == 204
        assert call(url, membership, owner)[0] == 200
        b.api("login", **member)
        a.api("password", id=uid, password=secrets.token_hex(16))
        b.api("link", 401, share=share, token=token)
        b.api("login", 401, **member)
        second = secrets.token_hex(16)
        a.api("newShare", name="Second", share=second, hash=digest(secrets.token_hex(32)))
        second_hash = next(d["hash"] for d in a.api("state")["devices"] if d["share"] == second)
        a.api("link", share=second, hash=second_hash, user=uid)
        a.api("recoverOwner", 403, share=folder)
        a.api("block", id=uid, blocked=True)
        assert {s["share"] for s in a.api("transferPreview", id=uid)["folders"]
                if not s["ready"]} == {folder, second}
        assert set(a.api("delete", id=uid)["transferred"]) == {folder, second}
        assert call(url, membership, owner)[0] == 403
        assert call(url, snapshot, token)[0] == 403
        a.api("link", 403, share=folder, hash=digest(owner), user=me)
        state = a.api("state")
        inherited = [d for d in state["devices"] if d.get("inherited")]
        assert len(inherited) == 2 and all(d["user"] == me and d["pending"] for d in inherited)
        recovery = a.api("recoverOwner", share=folder)
        assert recovery["sealed"] is None and recovery["original"] == digest(owner)
        new_owner = secrets.token_hex(32)
        a.api("recoverOwner", 409, share=folder, expected=recovery["current"], hash=digest(owner))
        a.api("recoverOwner", share=folder, expected=recovery["current"], hash=digest(new_owner))
        a.api("recoverOwner", 409, share=folder, expected=recovery["current"], hash=digest(owner))
        assert call(url, membership, owner)[0] == 403
        status, report, _ = call(url, membership, new_owner)
        assert status == 200 and not json.loads(report)["members"]
        other = dict(email="other@example.net", password=secrets.token_hex(16))
        a.api("create", name="Other", admin=True, **other)
        b.api("login", **other)
        b.api("recoverOwner", 403, share=folder)
        b.api("protect", 403, share=folder, token=owner)
        a.api("revoke", share=share, hash=digest(token))
        assert all(g["share"] != share for g in json.loads((root / "grants").read_text()))
        backup = a.api("backup")
        a.api("verify", file=backup["name"])
        a.api("verify", 400, file="../db")
        a.api("plan", 400, policy={"snapshot_history": {"keep_days": 0}})
        plan = a.api("plan", policy={})
        assert len(plan["digest"]) == 16
        a.api("apply", 409, digest="stale", policy=plan["policy"])
        old_cookie = a.cookie
        a.api("logout")
        a.cookie = old_cookie
        a.api("backup", 401)
    with serve(root) as url:
        assert Client(url).api("login", **admin)["me"]["id"] == me
    with serve(root, enabled=False) as url:
        assert call(url, membership, owner)[0] == 403
        assert call(url, membership, new_owner)[0] == 200
    with serve(root) as url:
        a, b = Client(url), Client(url)
        a.api("login", **admin)
        b.api("login", **other)
        assert set(b.api("delete", id=me)["transferred"]) == {folder, second}
        assert call(url, membership, new_owner)[0] == 403
        assert b.api("recoverOwner", share=second)["previous"] == second_hash
        assert b.api("recoverOwner", share=folder)["previous"] == digest(new_owner)
        a.api("recoverOwner", 401, share=folder)
        # A demoted administrator cannot complete a pending transfer.
        third = dict(email="third@example.net", password=secrets.token_hex(16))
        c = Client(url)
        b.api("create", name="Third", admin=True, **third)
        c.api("login", **third)
        c.api("edit", id=b.api("state")["me"]["id"], name="Other", admin=False,
              email=other["email"])
        b.api("recoverOwner", 401, share=folder)
        b.api("login", **other)
        pending = b.api("state")
        assert not pending["me"]["admin"]
        b.api("recoverOwner", 403, share=folder)
        b.api("recoverOwner", 403, share=folder, expected="0" * 64,
              hash=digest(secrets.token_hex(32)))
        # Deleting the parked recipient passes its folders on.
        assert set(c.api("delete", id=pending["me"]["id"])["transferred"]) == {folder, second}
        assert c.api("recoverOwner", share=second)["previous"] == second_hash
    with serve(root) as url:
        # Known and unknown emails answer alike, password or not.
        probe = Client(url, "192.0.2.10")
        for fields, status in [({}, 400), ({"password": "abc"}, 401)]:
            for email in [third["email"], "nobody@example.org"]:
                probe.api("login", status, email=email, **fields)
        # One address guessing is throttled without locking out anyone else.
        Client(url, "203.0.113.5").api("login", **third)
        guesser = Client(url, "198.51.100.66")
        # With the probe's miss above, this spends the account's budget too.
        for _ in range(9):
            guesser.api("login", 401, email=third["email"], password="guess")
        guesser.api("login", 401, email="else@example.org", password="guess")
        guesser.api("login", 429, **third)
        guesser.api("login", 429, email="new@example.org", password="guess")
        # The attacked account waits out its budget, except from an address
        # that signed in to it before. Other accounts are unaffected.
        Client(url, "198.51.100.67").api("login", 429, **third)
        Client(url, "198.51.100.67").api("login", 401, email="new@example.org", password="guess")
        assert Client(url, "203.0.113.5").api("login", **third)["me"]["email"] == third["email"]
    print("Admin console passed: setup, session isolation, accounts, device access and maintenance")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        run(Path(directory))

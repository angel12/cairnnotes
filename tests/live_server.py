"""Encrypted live rooms against a real SQLite server: ordering, retries, presence and access."""
import base64
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import secrets
import subprocess
import tempfile
import time
from urllib.error import HTTPError
from urllib.request import Request, urlopen

share, other, group = (secrets.token_hex(16) for _ in range(3))
writer, reader, second, owner = (secrets.token_hex(32) for _ in range(4))
room, room2 = secrets.token_hex(32), secrets.token_hex(32)


os.umask(0o077)

def digest(token):
    return hashlib.sha256(token.encode()).hexdigest()


def b64(raw):
    return base64.b64encode(raw).decode()


def grant(share, token, write, **extra):
    return dict(share=share, token_hash=digest(token), write=write, **extra)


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


def call(url, path, token, body=None, method=None, headers=None):
    req = Request(url + path, data=body, method=method or ("GET" if body is None else "PUT"),
                  headers={"Authorization": f"Bearer {token}"} if token else {})
    for name, value in (headers or {}).items():
        req.add_header(name, value)
    try:
        with urlopen(req, timeout=5) as response:
            return response.status, response.read(), response.headers
    except HTTPError as error:
        return error.code, error.read(), error.headers


class Room:
    def __init__(self, url, token, share=share, room=room, headers=None):
        self.url, self.token, self.headers = url, token, headers or {}
        self.path = f"/v1/shares/{share}/live/{room}"

    def get(self, after=None):
        query = "" if after is None else f"?after={after}"
        status, body, headers = call(self.url, self.path + query, self.token, headers=self.headers)
        return status, (json.loads(body) if status == 200 else None), headers

    def put(self, expected, id, data):
        body = json.dumps(dict(expected=expected, id=id, data=data)).encode()
        status, body, _ = call(self.url, self.path, self.token, body, headers=self.headers)
        return status, (json.loads(body) if status == 200 else None)

    def announce(self, peer, data):
        body = data if isinstance(data, bytes) else data.encode()
        return call(self.url, f"{self.path}/presence/{peer}", self.token, body,
                    headers=self.headers)[0]


def static_grants(root, db, grants):
    grants.write_text(json.dumps([grant(share, writer, True), grant(share, reader, False),
                                  grant(other, second, True)]))
    ops = [b64(secrets.token_bytes(64)) for _ in range(3)]
    ids = [secrets.token_hex(16) for _ in range(3)]
    with server(db, grants) as url:
        edit, view = Room(url, writer), Room(url, reader)
        assert Room(url, None).get()[0] == 401
        assert Room(url, digest(writer)).get()[0] == 403
        assert Room(url, second).get()[0] == 403
        assert Room(url, writer, room=room.upper()).get()[0] == 400
        assert Room(url, writer, room=room[:-1]).get()[0] == 400
        assert edit.get(after=-1)[0] == 400
        status, page, headers = view.get()
        assert status == 200 and page == dict(head=0, ops=[], presence=[]), page
        assert headers["x-cairn-role"] == "viewer" and headers["cache-control"] == "no-store"

        # Malformed appends and viewers never touch the log.
        assert view.put(0, ids[0], ops[0])[0] == 403
        assert edit.put(0, ids[0].upper(), ops[0])[0] == 400
        assert edit.put(0, ids[0][:-1], ops[0])[0] == 400
        assert edit.put(0, ids[0], "not base64!")[0] == 400
        assert edit.put(0, ids[0], ops[0][:-1])[0] == 400
        assert edit.put(0, ids[0], "")[0] == 400
        assert edit.put(-1, ids[0], ops[0])[0] == 400
        assert call(url, edit.path, writer, b"{", headers={})[0] == 400
        extra = json.dumps(dict(expected=0, id=ids[0], data=ops[0], more=1)).encode()
        assert call(url, edit.path, writer, extra)[0] == 400
        assert edit.put(0, ids[0], "A" * (1024 * 1024 + 4))[0] == 413
        assert edit.get()[1]["head"] == 0

        # Concurrent retries of one lost acknowledgment commit exactly once.
        with ThreadPoolExecutor(8) as pool:
            results = list(pool.map(lambda _: edit.put(0, ids[0], ops[0]), range(8)))
        assert results == [(200, dict(head=1))] * 8, results
        assert edit.put(5, ids[0], ops[0]) == (200, dict(head=1))
        assert edit.put(1, ids[0], ops[1])[0] == 409
        assert edit.put(0, ids[1], ops[1])[0] == 412
        assert edit.put(2, ids[1], ops[1])[0] == 412
        assert edit.put(1, ids[1], ops[1]) == (200, dict(head=2))

        # Racing distinct writers at one head: exactly one wins, the rest are stale.
        racers = [(secrets.token_hex(16), b64(secrets.token_bytes(16))) for _ in range(8)]
        with ThreadPoolExecutor(8) as pool:
            outcomes = list(pool.map(lambda r: edit.put(2, *r)[0], racers))
        assert sorted(outcomes) == [200] + [412] * 7, outcomes
        winner = racers[outcomes.index(200)][1]
        assert edit.put(3, ids[2], ops[2]) == (200, dict(head=4))
        expected_log = [ops[0], ops[1], winner, ops[2]]
        assert view.get()[1]["ops"] == expected_log
        assert view.get(after=0)[1]["ops"] == expected_log
        assert view.get(after=2)[1] == dict(head=4, ops=expected_log[2:], presence=[])
        assert view.get(after=4)[1] == dict(head=4, ops=[], presence=[])
        assert view.get(after=9)[1] == dict(head=4, ops=[], presence=[])

        # A maximal operation is accepted; pages are bounded and contiguous.
        big = b64(secrets.token_bytes(786432))
        assert len(big) == 1024 * 1024
        assert edit.put(4, secrets.token_hex(16), big) == (200, dict(head=5))
        small = [b64(i.to_bytes(4, "big")) for i in range(300)]
        for index, data in enumerate(small):
            assert edit.put(5 + index, secrets.token_hex(16), data)[0] == 200
        collected, cursor = [], 0
        while True:
            page = view.get(after=cursor)[1]
            assert page["head"] == 305 and len(page["ops"]) <= 256
            if not page["ops"]:
                break
            collected += page["ops"]
            cursor += len(page["ops"])
        assert collected == expected_log + [big] + small

        # Rooms and shares are isolated.
        assert Room(url, writer, room=room2).get()[1]["head"] == 0
        assert Room(url, second, share=other).get()[1]["head"] == 0
        assert Room(url, second, share=other).put(0, ids[0], ops[1]) == (200, dict(head=1))
        assert view.get()[1]["ops"][0] == ops[0]

        # Presence: editors only, latest per peer, bounded, ephemeral.
        peers = sorted(secrets.token_hex(16) for _ in range(2))
        assert view.announce(peers[0], b64(b"viewer"))  == 403
        assert edit.announce(peers[0].upper(), b64(b"x")) == 400
        assert edit.announce(peers[0], "not base64!") == 400
        assert edit.announce(peers[0], b"") == 400
        assert edit.announce(peers[0], "A" * 8196) == 413
        assert edit.announce(peers[0], "A" * 8192) == 204
        assert edit.announce(peers[0], b64(b"first")) == 204
        assert edit.announce(peers[1], b64(b"second")) == 204
        assert edit.announce(peers[0], b64(b"latest")) == 204
        assert view.get(after=305)[1]["presence"] == [b64(b"latest"), b64(b"second")]
        assert Room(url, writer, room=room2).get()[1]["presence"] == []
        crowd = [secrets.token_hex(16) for _ in range(62)]
        assert all(edit.announce(peer, b64(b"x")) == 204 for peer in crowd)
        assert edit.announce(secrets.token_hex(16), b64(b"x")) == 429
        assert edit.announce(peers[1], b64(b"refresh")) == 204
        time.sleep(6)
        assert edit.announce(peers[1], b64(b"kept")) == 204
        time.sleep(5)
        assert view.get()[1]["presence"] == [b64(b"kept")]
        assert edit.announce(secrets.token_hex(16), b64(b"x")) == 204

        # Permissions are re-read on every request: downgrade, malformed and revoked.
        original = grants.read_bytes()
        grants.write_text(json.dumps([grant(share, writer, False)]))
        assert edit.get()[0] == 200
        assert edit.put(305, secrets.token_hex(16), ops[0])[0] == 403
        assert edit.announce(peers[0], b64(b"x")) == 403
        grants.write_text("{")
        assert edit.get()[0] == 503 and edit.put(305, ids[0], ops[0])[0] == 503
        grants.write_text("[]")
        assert edit.get()[0] == 403
        grants.write_bytes(original)
    # Acknowledged operations survive a restart; presence does not.
    with server(db, grants) as url:
        page = Room(url, reader).get()[1]
        assert page["head"] == 305 and page["presence"] == [] and page["ops"][0] == ops[0]
        assert Room(url, writer).put(305, ids[0], ops[0]) == (200, dict(head=1))
    for marker in (writer.encode(), reader.encode(), ops[0].encode()):
        assert marker not in db.read_bytes()


def managed_group(db, grants):
    grants.write_text(json.dumps([grant(group, owner, True, folder_only=True, owner=True)]))
    with server(db, grants) as url:
        def members(token, change=None):
            body = json.dumps(change).encode() if change else None
            status, body, _ = call(url, f"/v1/shares/{group}/members", token, body,
                                   method="POST" if change else "GET",
                                   headers={"X-Cairn-Scope": "folder",
                                            "Content-Type": "application/json"})
            assert status in (200, 204), (status, body, change)
            return json.loads(body) if body else None

        def join(role):
            member, ticket, device = secrets.token_hex(16), secrets.token_hex(32), secrets.token_hex(32)
            members(owner, dict(action="invite", id=member, version=members(owner)["version"],
                                label=role, role=role, ticket=digest(ticket),
                                wrapped={member: "w" * 40}))
            members(ticket, dict(action="claim", id=member, device=digest(device)))
            return member, device

        def live(token, epoch, scope="folder"):
            headers = {"X-Cairn-Epoch": str(epoch)}
            if scope:
                headers["X-Cairn-Scope"] = scope
            return Room(url, token, share=group, headers=headers)

        editor_id, editor = join("editor")
        viewer_id, viewer = join("viewer")
        op = b64(secrets.token_bytes(32))
        assert live(owner, 0, scope=None).get()[0] == 403
        assert live(owner, 1).get()[0] == 412
        assert live(owner, 0).put(0, secrets.token_hex(16), op) == (200, dict(head=1))
        assert live(editor, 0).put(1, secrets.token_hex(16), op) == (200, dict(head=2))
        assert live(editor, 0).announce(secrets.token_hex(16), b64(b"cursor")) == 204
        status, page, headers = live(viewer, 0).get()
        assert status == 200 and page["head"] == 2 and headers["x-cairn-role"] == "viewer"
        assert page["presence"] == [b64(b"cursor")]
        assert live(viewer, 0).put(2, secrets.token_hex(16), op)[0] == 403
        assert live(viewer, 0).announce(secrets.token_hex(16), b64(b"x")) == 403

        # A demoted editor loses write access immediately.
        members(owner, dict(action="role", id=editor_id, version=members(owner)["version"],
                            role="viewer"))
        assert live(editor, 0).put(2, secrets.token_hex(16), op)[0] == 403
        assert live(editor, 0).announce(secrets.token_hex(16), b64(b"x")) == 403
        members(owner, dict(action="role", id=editor_id, version=members(owner)["version"],
                            role="editor"))

        # Revocation rotates the epoch: the revoked device is out, stale keys are refused.
        members(owner, dict(action="revoke", id=viewer_id, version=members(owner)["version"],
                            wrapped={editor_id: "r" * 40}))
        assert live(viewer, 1).get()[0] == 403
        assert live(editor, 0).get()[0] == 412
        assert live(editor, 0).put(2, secrets.token_hex(16), op)[0] == 412
        assert live(editor, 1).put(2, secrets.token_hex(16), op) == (200, dict(head=3))


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    static_grants(root, root / "live.sqlite", root / "grants.json")
    managed_group(root / "group.sqlite", root / "group.json")
    print("Live server passed: ordering, retries, races, paging, presence, restart and access")

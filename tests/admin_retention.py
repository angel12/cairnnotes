"""Server administration against a live server: stats, access, backups, retention and purge.

Run after `cargo build -p cairn-server`. Time is simulated by editing the tracking
timestamps in a stopped or idle database; everything else goes through HTTP or the CLI.
"""
import base64
from contextlib import contextmanager, closing
import hashlib
import json
import os
from pathlib import Path
import secrets
import sqlite3
import subprocess
import tempfile
from urllib.error import HTTPError
from urllib.request import Request, urlopen

os.umask(0o077)

BINARY = "target/debug/cairn-server"
DAY = 86400


def digest(token):
    return hashlib.sha256(token.encode()).hexdigest()


def b64(raw):
    return base64.b64encode(raw).decode()


def grant(share, token, write, **extra):
    return dict(share=share, token_hash=digest(token), write=write, **extra)


@contextmanager
def server(db, grants):
    with subprocess.Popen([BINARY, str(db), str(grants)], text=True,
                          env=dict(os.environ, CAIRN_PORT="0"), stdout=subprocess.PIPE) as proc:
        try:
            url = proc.stdout.readline().strip()
            assert url.startswith("http://127.0.0.1:"), url
            yield url
        finally:
            if proc.poll() is None:
                proc.kill()


def call(url, path, token=None, body=None, method=None, headers=None, *, timeout=10):
    req = Request(url + path, data=body, method=method or ("GET" if body is None else "PUT"),
                  headers={"Authorization": f"Bearer {token}"} if token else {})
    for name, value in (headers or {}).items():
        req.add_header(name, value)
    try:
        with urlopen(req, timeout=timeout) as response:
            return response.status, response.read(), response.headers
    except HTTPError as error:
        return error.code, error.read(), error.headers


def copy_database(source, target):
    """Copy through SQLite: a killed server leaves commits in its write-ahead log."""
    with closing(sqlite3.connect(source)) as old, closing(sqlite3.connect(target)) as new:
        old.backup(new)


def admin(*args, ok=True):
    result = subprocess.run([BINARY, "admin", *map(str, args)], capture_output=True, text=True)
    if ok:
        assert result.returncode == 0, (args, result.stdout, result.stderr)
    else:
        assert result.returncode != 0, (args, result.stdout)
    return result


def admin_json(*args):
    return json.loads(admin(*args, "--json").stdout)


def sql(db, statement, *params):
    with closing(sqlite3.connect(db)) as conn:
        rows = conn.execute(statement, params).fetchall()
        conn.commit()
        return rows


def append(url, share, token, op_id, body=None, headers=None):
    status, reply, _ = call(url, f"/v1/shares/{share}/ops/{op_id}", token,
                            body or secrets.token_bytes(48), headers=headers)
    assert status == 200, (status, reply)
    return int(reply)


def live_put(url, share, room, token, expected, headers=None):
    body = json.dumps(dict(expected=expected, id=secrets.token_hex(16),
                           data=b64(secrets.token_bytes(64)))).encode()
    return call(url, f"/v1/shares/{share}/live/{room}", token, body,
                headers={"Content-Type": "application/json", **(headers or {})})[0]


def retire(url, share, room, token, head, snapshot, headers=None):
    body = json.dumps(dict(head=head, snapshot=snapshot)).encode()
    return call(url, f"/v1/shares/{share}/live/{room}/retire", token, body, method="POST",
                headers={"Content-Type": "application/json", **(headers or {})})[0]


def main():
    private, folder, orphan = (secrets.token_hex(16) for _ in range(3))
    writer, reader, owner, gone = (secrets.token_hex(32) for _ in range(4))
    kept_room, retired_room, stale_room = (secrets.token_hex(32) for _ in range(3))
    folder_headers = {"X-Cairn-Scope": "folder"}
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        db, grants, backups = root / "log.sqlite", root / "grants.json", root / "backups"
        all_grants = [grant(private, writer, True), grant(private, reader, False),
                      grant(folder, owner, True, folder_only=True, owner=True),
                      grant(orphan, gone, True)]
        grants.write_text(json.dumps(all_grants))
        grants.chmod(0o600)

        # A database from before tracking: no timing rows, a live room of unknown generation.
        legacy_room = secrets.token_hex(32)
        with closing(sqlite3.connect(db)) as conn:
            conn.executescript(f"""
                CREATE TABLE ops (share TEXT NOT NULL, id TEXT NOT NULL, seq INTEGER NOT NULL,
                  envelope BLOB NOT NULL, PRIMARY KEY(share,seq), UNIQUE(share,id)) STRICT;
                CREATE TABLE live_ops_v1 (share TEXT NOT NULL, room TEXT NOT NULL,
                  seq INTEGER NOT NULL, id TEXT NOT NULL, data BLOB NOT NULL,
                  PRIMARY KEY(share,room,seq), UNIQUE(share,room,id)) STRICT;
                INSERT INTO ops VALUES('{private}','{secrets.token_hex(16)}',1,randomblob(40));
                INSERT INTO live_ops_v1 VALUES('{private}','{legacy_room}',1,'{secrets.token_hex(16)}',x'00');
            """)

        ops = []
        with server(db, grants) as url:
            # Existing data keeps working after the additive migration.
            status, _, headers = call(url, f"/v1/shares/{private}/next/start", reader)
            assert status == 200 and headers["x-cairn-sequence"] == "1"
            ops.append(headers["x-cairn-id"])
            for _ in range(3):
                ops.append(secrets.token_hex(16))
                append(url, private, writer, ops[-1])
            append(url, orphan, gone, secrets.token_hex(16))

            # Live rooms on the private share; one is retired by an editor.
            for expected in range(2):
                assert live_put(url, private, retired_room, writer, expected) == 200
            assert live_put(url, private, kept_room, writer, 0) == 200
            assert retire(url, private, retired_room, reader, 2, ops[-1]) == 403
            assert retire(url, private, retired_room, writer, 1, ops[-1]) == 412
            assert retire(url, private, retired_room, writer, 2, secrets.token_hex(16)) == 409
            assert retire(url, private, retired_room, writer, 0, ops[-1]) == 400
            assert retire(url, private, retired_room.upper(), writer, 2, ops[-1]) == 400
            assert call(url, f"/v1/shares/{private}/live/{retired_room}/retire", writer, b"{",
                        method="POST")[0] == 400
            assert retire(url, private, retired_room, writer, 2, ops[-1]) == 204
            assert retire(url, private, retired_room, writer, 2, ops[-1]) == 204  # replay

            # Folder share: an invitation that will expire, and a room from generation 0.
            def members(change=None):
                body = json.dumps(change).encode() if change else None
                status, reply, _ = call(url, f"/v1/shares/{folder}/members", owner, body,
                                        method="POST" if change else "GET",
                                        headers={**folder_headers, "Content-Type": "application/json"})
                assert status in (200, 204), (status, reply, change)
                return json.loads(reply) if reply else None

            invite, doomed = secrets.token_hex(16), secrets.token_hex(16)
            for member in (invite, doomed):
                members(dict(action="invite", id=member, version=members()["version"], label="guest",
                             role="viewer", ticket=digest(secrets.token_hex(32)),
                             wrapped={member: "w" * 40}))
            epoch0 = {**folder_headers, "X-Cairn-Epoch": "0"}
            assert live_put(url, folder, stale_room, owner, 0, epoch0) == 200
            members(dict(action="revoke", id=doomed, version=members()["version"],
                         wrapped={invite: "v" * 40}))
            assert members()["epoch"] == 1
            assert call(url, f"/v1/shares/{folder}/live/{stale_room}", owner,
                        headers=epoch0)[0] == 412, "old generation is unreachable"

        grants.write_text(json.dumps([g for g in all_grants if g["share"] != orphan]))

        # Stats and access review, with the server stopped and running.
        stats = {s["share"]: s for s in admin_json("stats", "--db", db, "--grants", grants)["shares"]}
        assert stats[private]["kind"] == "private" and stats[private]["ops"] == 4
        assert stats[private]["untimed_ops"] == 1 and stats[private]["rooms"] == 3
        assert stats[private]["retired_rooms"] == 1 and stats[private]["unknown_generation_rooms"] == 1
        assert stats[folder]["kind"] == "folder" and stats[folder]["stale_generation_rooms"] == 1
        assert stats[folder]["pending_invitations"] == 1 and stats[folder]["epoch"] == 1
        assert stats[orphan]["kind"] == "ungranted" and stats[orphan]["grants"] == 0
        assert "UNGRANTED" in admin("stats", "--db", db, "--grants", grants).stdout
        creds = admin_json("access", "list", "--db", db, "--grants", grants, "--share", private)
        seen = {c["hash"]: c for c in creds}
        assert seen[digest(reader)]["last_seen"] and seen[digest(reader)]["cursor"] == 0
        assert seen[digest(writer)]["retention_capable_at"] is None
        assert {c["source"] for c in admin_json("access", "list", "--db", db, "--grants", grants)} \
            >= {"grant", "owner", "invitation"}
        admin("stats", "--db", root / "missing.sqlite", "--grants", grants, ok=False)
        assert not (root / "missing.sqlite").exists(), "admin never creates a database"

        # Nothing is old enough yet; snapshot history is blocked without a checkpoint.
        plan = admin_json("retention", "plan", "--db", db, "--grants", grants)
        assert plan["items"] == [], plan["items"]
        assert any(b["share"] == private and "no registered checkpoint" in b["reason"]
                   for b in plan["blocked"])

        # Age the retirement and the invitation past the policy.
        sql(db, "UPDATE live_rooms_v1 SET retired_at=retired_at-31*?1", DAY)
        sql(db, "UPDATE members_v1 SET expires=expires-9*?1 WHERE device IS NULL", DAY)
        sql(db, "UPDATE live_rooms_v1 SET updated=updated-60*?1, created=created-60*?1", DAY)
        policy = root / "policy.json"
        policy.write_text(json.dumps({"unreachable_live_rooms": {"after_days": 30}}))
        plan = admin_json("retention", "plan", "--db", db, "--grants", grants, "--policy", policy)
        kinds = sorted((i["kind"], i["target"]) for i in plan["items"])
        assert kinds == sorted([("expired-invitation", invite), ("retired-live-room", retired_room),
                                ("unreachable-live-room", stale_room)]), kinds
        assert legacy_room not in json.dumps(plan), "unknown generations are never eligible"
        assert len(plan["digest"]) == 16

        bad = root / "bad.json"
        bad.write_text(json.dumps({"unreachable_live_rooms": {"after_days": 3}}))
        admin("retention", "plan", "--db", db, "--grants", grants, "--policy", bad, ok=False)
        bad.write_text(json.dumps({"retired_rooms": {"after_days": 30}}))
        admin("retention", "plan", "--db", db, "--grants", grants, "--policy", bad, ok=False)

        with server(db, grants) as url:
            # A stale digest or a changed room refuses without touching anything.
            admin("retention", "apply", "--db", db, "--grants", grants, "--policy", policy,
                  "--plan", "0" * 16, "--backup-dir", backups, ok=False)
            assert not backups.exists()
            assert live_put(url, private, retired_room, writer, 2) == 200  # voids retirement
            result = admin("retention", "apply", "--db", db, "--grants", grants, "--policy", policy,
                           "--plan", plan["digest"], "--backup-dir", backups, ok=False)
            assert "changed" in result.stderr, result.stderr
            assert sql(db, "SELECT COUNT(*) FROM live_ops_v1 WHERE room=?", retired_room) == [(3,)]

            # Retire again; apply the fresh plan while the server keeps serving.
            assert retire(url, private, retired_room, writer, 3, ops[-1]) == 204
            sql(db, "UPDATE live_rooms_v1 SET retired_at=retired_at-31*?1 WHERE room=?",
                DAY, retired_room)
            version = sql(db, "SELECT version FROM groups_v1 WHERE share=?", folder)[0][0]
            plan = admin_json("retention", "plan", "--db", db, "--grants", grants, "--policy", policy)
            assert len(plan["items"]) == 3
            out = admin("retention", "apply", "--db", db, "--grants", grants, "--policy", policy,
                        "--plan", plan["digest"], "--backup-dir", backups).stdout
            assert "Removed 3 items" in out, out
            assert call(url, f"/v1/shares/{private}/live/{retired_room}", reader)[0] == 410
            assert live_put(url, private, retired_room, writer, 0) == 410
            peer = secrets.token_hex(16)
            assert call(url, f"/v1/shares/{private}/live/{retired_room}/presence/{peer}",
                        writer, b64(b"expired").encode())[0] == 410
            assert retire(url, private, retired_room, writer, 3, ops[-1]) == 410
            status, page, _ = call(url, f"/v1/shares/{private}/live/{kept_room}", reader)
            assert status == 200 and json.loads(page)["head"] == 1
            assert sql(db, "SELECT version FROM groups_v1 WHERE share=?", folder)[0][0] == version + 1
            assert sql(db, "SELECT COUNT(*) FROM members_v1 WHERE id=?", invite) == [(0,)]
            # Re-planning finds nothing more.
            assert admin_json("retention", "plan", "--db", db, "--grants", grants,
                              "--policy", policy)["items"] == []

        # The backup holds everything that was removed and verifies; tampering is detected.
        copies = sorted(backups.glob("cairn-*.sqlite"))
        assert len(copies) == 1 and (copies[0].stat().st_mode & 0o777) == 0o600
        assert (backups.stat().st_mode & 0o777) == 0o700
        assert "Backup verified" in admin("backup", "verify", copies[0]).stdout
        assert sql(copies[0], "SELECT COUNT(*) FROM live_ops_v1 WHERE room=?", retired_room) == [(3,)]
        assert sql(copies[0], "SELECT COUNT(*) FROM members_v1 WHERE id=?", invite) == [(1,)]
        manifest = json.loads(Path(str(copies[0]) + ".json").read_text())
        assert manifest["grants"]["sha256"] == hashlib.sha256(grants.read_bytes()).hexdigest()
        tampered = root / "tampered.sqlite"
        tampered.write_bytes(copies[0].read_bytes())
        Path(str(tampered) + ".json").write_text(json.dumps(manifest))
        sql(tampered, "DELETE FROM ops WHERE seq=1")
        admin("backup", "verify", tampered, ok=False)

        # Snapshot history: a checkpoint blocks until every device advertises the contract.
        with server(db, grants) as url:
            base, middle, snapshot = (secrets.token_hex(16) for _ in range(3))
            capable = {"X-Cairn-Retention": "1"}
            append(url, private, writer, base, headers=capable)
            append(url, private, writer, middle, headers=capable)
            seq = append(url, private, writer, snapshot, headers={
                **capable, "X-Cairn-Expected": middle, "X-Cairn-Checkpoint": base})
            assert call(url, f"/v1/shares/{private}/ops/{secrets.token_hex(16)}",
                        writer, secrets.token_bytes(48))[0] == 426
            sql(db, "UPDATE checkpoints_v1 SET created=created-91*?1", DAY)
            plan = admin_json("retention", "plan", "--db", db, "--grants", grants)
            assert plan["items"] == [] and any("retention contract" in b["reason"]
                                               for b in plan["blocked"]), plan["blocked"]
            assert call(url, f"/v1/shares/{private}/next/{middle}", reader, headers=capable)[0] == 200
            assert call(url, f"/v1/shares/{private}/next/{snapshot}", writer, headers=capable)[0] == 204
            plan = admin_json("retention", "plan", "--db", db, "--grants", grants)
            assert plan["items"] == [] and any("not synced through" in b["reason"]
                                               for b in plan["blocked"]), plan["blocked"]
            assert call(url, f"/v1/shares/{private}/next/{snapshot}", reader, headers=capable)[0] == 204
            plan = admin_json("retention", "plan", "--db", db, "--grants", grants)
            [eligible] = plan["items"]
            assert eligible["kind"] == "snapshot-history" and eligible["target"] == base, eligible
            unused = digest(secrets.token_hex(32))
            assert call(url, f"/v1/shares/{private}/private-devices/{unused}", writer, method="PUT")[0] == 204
            # An unused pairing code blocks like an unclaimed invitation, until it expires.
            blocked = admin_json("retention", "plan", "--db", db, "--grants", grants)
            assert not blocked["items"] and any("unused pairing codes" in b["reason"]
                                                for b in blocked["blocked"]), blocked["blocked"]
            [code] = [c for c in admin_json("access", "list", "--db", db, "--grants", grants,
                                            "--share", private) if c["hash"] == unused]
            assert code["source"] == "paired" and code["expires"], code
            sql(db, "UPDATE private_pairings SET expires=expires-2*?1 WHERE device=?", DAY, unused)
            assert unused not in {c["hash"] for c in admin_json(
                "access", "list", "--db", db, "--grants", grants, "--share", private)}
            plan = admin_json("retention", "plan", "--db", db, "--grants", grants)
            assert plan["items"] == [eligible], plan
            admin("retention", "apply", "--db", db, "--grants", grants, "--plan", plan["digest"],
                  "--backup-dir", backups)
            status, _, headers = call(url, f"/v1/shares/{private}/next/start", reader)
            assert status == 200 and headers["x-cairn-id"] == base, headers
            assert int(headers["x-cairn-sequence"]) == seq - 2
            assert call(url, f"/v1/shares/{private}/next/{snapshot}", reader)[0] == 204

        # Purging an ungranted share: dry run, confirmation, idle guard, then removal.
        out = admin("purge-share", "--db", db, "--grants", grants, "--share", orphan).stdout
        assert "Dry run" in out and sql(db, "SELECT COUNT(*) FROM ops WHERE share=?", orphan) == [(1,)]
        result = admin("purge-share", "--db", db, "--grants", grants, "--share", orphan,
                       "--confirm", orphan, "--backup-dir", backups, "--apply", ok=False)
        assert "active" in result.stderr, result.stderr
        admin("purge-share", "--db", db, "--grants", grants, "--share", orphan, "--min-idle-days", 0,
              "--backup-dir", backups, "--apply", ok=False)
        admin("purge-share", "--db", db, "--grants", grants, "--share", private, "--min-idle-days", 0,
              "--confirm", private, "--backup-dir", backups, "--apply", ok=False)
        admin("purge-share", "--db", db, "--grants", grants, "--share", orphan, "--min-idle-days", 0,
              "--confirm", orphan, "--backup-dir", backups, "--apply")
        for table in ("ops", "op_times_v1", "access_v1"):
            assert sql(db, f"SELECT COUNT(*) FROM {table} WHERE share=?", orphan) == [(0,)]
        assert orphan not in {s["share"] for s in
                              admin_json("stats", "--db", db, "--grants", grants)["shares"]}

        # Emergency revocation rewrites grants atomically, keeping owner and mode.
        before = grants.read_bytes()
        admin("access", "revoke", "--grants", grants, "--share", private,
              "--token-hash", digest(reader)[:10])
        assert grants.read_bytes() == before, "dry run leaves the file alone"
        admin("access", "revoke", "--grants", grants, "--share", private, "--token-hash", "abc",
              "--apply", ok=False)
        admin("access", "revoke", "--grants", grants, "--share", folder,
              "--token-hash", digest(owner)[:10], "--apply", ok=False)
        admin("access", "revoke", "--grants", grants, "--share", private,
              "--token-hash", digest(reader)[:10], "--apply")
        assert (grants.stat().st_mode & 0o777) == 0o600
        remaining = json.loads(grants.read_text())
        assert digest(reader) not in {g["token_hash"] for g in remaining} and len(remaining) == 2
        assert len(list(root.glob("grants.json.*.bak"))) == 1
        with server(db, grants) as url:
            assert call(url, f"/v1/shares/{private}/next/start", reader)[0] == 403
            assert call(url, f"/v1/shares/{private}/next/start", writer)[0] == 200

            # Paired devices: audited, claimed on first use, revoked one by one or with
            # their issuing grant.
            phone, tablet = secrets.token_hex(32), secrets.token_hex(32)
            for device in (phone, tablet):
                assert call(url, f"/v1/shares/{private}/private-devices/{digest(device)}", writer,
                            method="PUT")[0] == 204
                assert call(url, f"/v1/shares/{private}/next/start", device)[0] == 200
            assert sql(db, "SELECT COUNT(*) FROM private_pairings WHERE expires IS NULL") == [(2,)]
            events = sql(db, "SELECT action,actor FROM audit_v1 WHERE action LIKE 'pairing.%'"
                             " ORDER BY rowid")
            assert events[-4:] == [
                ("pairing.create", digest(writer)[:16]), ("pairing.claim", digest(phone)[:16]),
                ("pairing.create", digest(writer)[:16]), ("pairing.claim", digest(tablet)[:16])]
            admin("access", "revoke", "--grants", grants, "--share", private,
                  "--token-hash", digest(phone)[:12], "--apply", ok=False)  # needs --db
            out = admin("access", "revoke", "--grants", grants, "--db", db, "--share", private,
                        "--token-hash", digest(phone)[:12]).stdout
            assert "paired device" in out and "Dry run" in out, out
            assert call(url, f"/v1/shares/{private}/next/start", phone)[0] == 200
            [(removed,)] = sql(db, "SELECT COUNT(*) FROM audit_v1 WHERE action='pairing.remove'")
            admin("access", "revoke", "--grants", grants, "--db", db, "--share", private,
                  "--token-hash", digest(phone)[:12], "--apply")
            assert call(url, f"/v1/shares/{private}/next/start", phone)[0] == 403
            assert call(url, f"/v1/shares/{private}/next/start", tablet)[0] == 200
            assert sql(db, "SELECT COUNT(*) FROM audit_v1 WHERE action='pairing.remove'") == [(removed + 1,)]
            before = grants.read_text()
            out = admin("access", "revoke", "--grants", grants, "--db", db, "--share", private,
                        "--token-hash", digest(writer)[:10], "--apply").stdout
            assert "the 1 devices it paired" in out, out
            assert sql(db, "SELECT COUNT(*) FROM private_pairings") == [(0,)]
            assert call(url, f"/v1/shares/{private}/next/start", tablet)[0] == 403
            # Restoring the grant, as a stale `pair.py export` would, revives nothing.
            grants.write_text(before)
            assert call(url, f"/v1/shares/{private}/next/start", writer)[0] == 200
            assert call(url, f"/v1/shares/{private}/next/start", tablet)[0] == 403

            # Compaction returns the space even while the server has the database open.
            sql(db, "CREATE TABLE filler AS SELECT randomblob(4000000) AS data")
            sql(db, "DROP TABLE filler")
            sql(db, "PRAGMA wal_checkpoint(TRUNCATE)")
            before_size = db.stat().st_size
            assert before_size >= 4_000_000, before_size
            admin("compact", "--db", db)
            after_size = db.stat().st_size
            assert after_size < 4_000_000, (before_size, after_size)

        shares = admin_json("stats", "--db", db, "--grants", grants)["shares"]
        assert {s["share"]: s["kind"] for s in shares} == {private: "private", folder: "folder"}, shares
    print("admin retention: ok")


if __name__ == "__main__":
    main()

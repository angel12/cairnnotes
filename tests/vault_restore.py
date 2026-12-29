"""Run the real vault client across process death and a cold database restore."""
import base64
import json
import os
from pathlib import Path
import shutil
import select
import sqlite3
import subprocess
import tempfile
import time
import unicodedata

from admin_retention import call, copy_database, server

os.umask(0o077)


def pair(admin, action, device, url):
    return subprocess.check_output(["python3", "deploy/pair.py", action, device,
                                    "--directory", admin, "--server", url], text=True)


# A standalone test host is assigned a random loopback port on each start.
def code_for(url, code):
    data = json.loads(base64.b64decode(code))
    data["server"] = url
    return base64.b64encode(json.dumps(data).encode()).decode() + "\n"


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
        assert "token" not in grant and grant["token_hash"] in (admin/"grants.json").read_text()
    with server(db, admin/"grants.json") as url:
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
    copy_database(db, backup)
    recovered = pair(admin, "issue", "recovered", "http://127.0.0.1:47392")
    with server(backup, admin/"grants.json") as url:
        assert "versions 1" in run(fresh, code_for(url, recovered))
        assert files(source/"Vault") == files(fresh/"Vault")
        assert not (fresh/"Vault"/".obsidian").exists()
        assert "changes 0" in run(fresh, code_for(url, recovered), "preview")
    print("Vault restore passed: interrupted transfer, fresh credentials, links and attachment bytes")


# Both clients quit with the same baseline. Edit the same word while both
# are offline, then reconnect in each order without re-pairing.
for order in [(0, 1), (1, 0)]:
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        admin = root/"admin"
        clients = [root/"one", root/"two"]
        edits = [b"Meet at 4pm", b"Meet at 3am"]
        for client in clients:
            (client/"Vault").mkdir(parents=True)
        (clients[0]/"Vault"/"Plan.md").write_bytes(b"Meet at 3pm")
        local = "http://127.0.0.1:47392"
        codes = [pair(admin, "init", "one", local), pair(admin, "issue", "two", local)]
        with server(root/"db", admin/"grants.json") as url:
            for client, code in zip(clients, codes):
                run(client, code_for(url, code))
                assert files(client/"Vault") == {"Plan.md": b"Meet at 3pm"}
            for client, edit in zip(clients, edits):
                (client/"Vault"/"Plan.md").write_bytes(edit)
            for i in (*order, order[0]):
                run(clients[i], code_for(url, codes[i]))
            for client in clients:
                assert files(client/"Vault") == {"Plan.md": edits[order[0]],
                                                 "Plan recovered 1.md": edits[order[1]]}
print("Offline conflict passed: both reconnect orders preserve both versions")


# Each invocation opens a new client. A bad or outdated index must never
# hide a commit or cause local edits to be treated as the installed baseline.
with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    admin, source, peer = root/"admin", root/"source", root/"peer"
    (source/"Vault").mkdir(parents=True)
    (peer/"Vault").mkdir(parents=True)
    media = source/"Vault"/"Attachment.bin"
    original = os.urandom(384 * 1024 + 17)
    media.write_bytes(original)
    writer = pair(admin, "init", "writer", "http://127.0.0.1:47392")
    reader = pair(admin, "issue", "reader", "http://127.0.0.1:47392")
    with server(root/"db", admin/"grants.json") as url:
        code = code_for(url, writer)
        run(source, code)
        # Errors inside the coordinated batch must unwind without blocking later scans.
        link = media.parent/"Link.bin"
        link.symlink_to(media)
        run(source, code, "blocked-scan")
        link.unlink()
        placeholder = media.parent/".Missing.md.icloud"
        placeholder.touch()
        run(source, code, "blocked-scan")
        placeholder.unlink()
        index, = (source/"State").rglob("archive-index.bin")
        saved = index.read_bytes()
        assert "versions 1 changes 0" in run(source, code, "preview")
        assert index.read_bytes() == saved
        damaged = saved[:-1] + bytes([saved[-1] ^ 1])
        index.write_bytes(damaged)
        assert "versions 1 changes 0" in run(source, code, "preview")
        assert index.read_bytes() != damaged
        stamp = media.stat()
        same_size = original[:-1] + bytes([original[-1] ^ 1])
        for edit in [original[:-1], original + b"x", same_size]:
            media.write_bytes(edit)
            os.utime(media, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
            assert "versions 1 changes 1" in run(source, code, "preview")
        media.write_bytes(original)
        run(source, code, "poll-edit")
        assert media.read_bytes() == same_size
        index.write_bytes(saved)
        assert "versions 2 changes 0" in run(source, code, "preview")
        assert index.read_bytes() != saved
        index.unlink()
        assert "versions 2 changes 0" in run(source, code, "preview")
        assert index.is_file()
        run(peer, code_for(url, reader))
        assert files(source/"Vault") == files(peer/"Vault")
    print("Archive index passed: restart, tampering, stale cursor, rebuild and multi-part edits")


# A committed upload may lose its baseline write. Preserve edits made after
# that interruption, even when the journal contains no copy of the vault.
with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    admin, source = root/"admin", root/"source"
    vault = source/"Vault"
    vault.mkdir(parents=True)
    attachment = os.urandom(1024 * 1024)
    (vault/"Media.bin").write_bytes(attachment)
    (vault/"Note.md").write_text("published")
    writer = pair(admin, "init", "writer", "http://127.0.0.1:47392")
    with server(root/"db", admin/"grants.json") as url:
        code = code_for(url, writer)
        run(source, code, "interrupt-upload")
        journal, = (source/"State").rglob("pending.bin")
        assert 28 < journal.stat().st_size < 1024
        (vault/"Note.md").write_text("edited after publication")
        assert "versions 1" in run(source, code)
        assert not journal.exists()
        assert (vault/"Note.md").read_text() == "published"
        assert (vault/"Note recovered 1.md").read_text() == "edited after publication"
        assert (vault/"Media.bin").read_bytes() == attachment
        assert "versions 1 changes 1" in run(source, code, "preview")
        # With an identical local vault, only the baseline needs to advance.
        peer = root/"peer"
        (peer/"Vault").mkdir(parents=True)
        (peer/"Vault"/"Note.md").write_text("published")
        (peer/"Vault"/"Media.bin").write_bytes(attachment)
        run(peer, code, "interrupt-baseline")
        marker, = (peer/"State").rglob("pending.bin")
        assert 28 < marker.stat().st_size < 1024
        assert "versions 1 changes 0" in run(peer, code)
        assert not marker.exists()
        # Replace a note and add another while leaving a large attachment untouched.
        (vault/"Note.md").write_text("updated")
        (vault/"New.md").write_text("added")
        run(source, code)
        run(peer, code, "stale-download")
        run(peer, code, "interrupt-download")
        assert 28 < marker.stat().st_size < 1024
        assert files(peer/"Vault") == files(vault)
        (peer/"Vault"/"Note.md").write_text("after download")
        run(peer, code)
        assert not marker.exists()
        assert (peer/"Vault"/"Note.md").read_text() == "updated"
        assert (peer/"Vault"/"Note recovered 2.md").read_text() == "after download"
        assert (peer/"Vault"/"New.md").read_text() == "added"
        assert (peer/"Vault"/"Media.bin").read_bytes() == attachment
        delayed = root/"delayed"
        (delayed/"Vault").mkdir(parents=True)
        run(delayed, code)
        (vault/"New.md").rename(vault/"Journal.md")
        run(source, code, "interrupt-upload")
        assert "move New.md -> Journal.md" in run(source, code)
        assert not journal.exists()
        # Download both revisions together, then lose the baseline write.
        (vault/"New.md").write_text("replacement")
        run(source, code)
        run(delayed, code, "interrupt-download")
        pending, = (delayed/"State").rglob("pending.bin")
        installed = pending.read_bytes()
        # Another failure while saving the baseline must keep the installed plan.
        run(delayed, code, "interrupt-baseline")
        assert pending.read_bytes() == installed
        assert "verified rename New.md -> Journal.md" in run(delayed, code)
        assert not pending.exists()
        assert (delayed/"Vault"/"Journal.md").read_bytes() == b"added"
        assert (delayed/"Vault"/"New.md").read_bytes() == b"replacement"
        assert files(delayed/"Vault") == files(vault)
    print("Recovery passed: compact upload and download journals, deferred installs and racing edits")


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
    with server(root/"group.sqlite", admin/"grants.json") as url:
        first = code_for(url, first)
        def control(code, *args):
            return subprocess.check_output(["target/vault-sync-probe", owner, *args],
                                           input=code, text=True, timeout=20)

        def api(code, change=None, path="members", epoch=None):
            auth = json.loads(base64.b64decode(code))
            headers = {"X-Cairn-Scope": "folder", "Content-Type": "application/json"}
            if epoch is not None:
                headers["X-Cairn-Epoch"] = str(epoch)
            body = json.dumps(change).encode() if change else None
            return call(url, f"/v1/shares/{auth['share']}/{path}", auth["token"], body,
                        method="POST" if change else "GET", headers=headers, timeout=5)[:2]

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
        codes = "\n".join(code.strip() for code in (first, remaining, second)) + "\n"
        assert "Live collaboration passed" in member(owner, codes, "live")
        with sqlite3.connect(root/"group.sqlite") as con:
            ops = con.execute("SELECT data FROM live_ops_v1").fetchall()
            assert len(ops) == 2 and all("🪨".encode() not in data for data, in ops)
        print("Encrypted coediting passed: simultaneous edits, cursors, viewer and rejoin")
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
        with subprocess.Popen(["target/vault-sync-probe", guest, "socket-watch", "Incoming"],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as client:
            try:
                client.stdin.write(second)
                client.stdin.flush()
                assert client.stdout.readline().strip() == "ready"
                control(first, "revoke", "guest")
                client.communicate("check\n", timeout=15)
                assert client.returncode == 0
            finally:
                client.kill()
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
        member(owner, first, "retire")
        with sqlite3.connect(root/"group.sqlite") as con:
            assert con.execute("SELECT retired_head FROM live_rooms_v1 WHERE retired_at IS NOT NULL").fetchall() == [(1,)]
        member(keeper, remaining, "sync")
        assert files(keeper/"Vault"/"Incoming") == {"Plan.md": b"preserved live"}
        # Both clients start with the same installed snapshot. Preserve the
        # room across unrelated commits, concurrent offline edits and restarts.
        (shared/"Other.md").write_text("outside the room")
        member(owner, first, "continuous")
        member(keeper, remaining, "continuous")
        other = keeper/"Vault"/"Incoming"
        (shared/"Plan.md").write_text("🪨preserved live")
        (other/"Plan.md").write_text("preserved live!")
        member(owner, first, "continuous")
        member(keeper, remaining, "continuous")
        member(owner, first, "continuous")
        assert (shared/"Plan.md").read_text() == (other/"Plan.md").read_text() == "🪨preserved live!"
        member(owner, first, "compact")
        with sqlite3.connect(root/"group.sqlite") as con:
            assert (128, 132, 5) in con.execute(
                "SELECT min(seq),max(seq),count(*) FROM live_ops_v1 GROUP BY room").fetchall()
        member(keeper, remaining, "continuous")
        assert (other/"Plan.md").read_text() == "🪨preserved live!" + 132 * "x"
        member(owner, first, "move")
        member(keeper, remaining, "continuous")
        assert (other/"Renamed.md").is_file() and not (other/"Plan.md").exists()
        member(owner, first, "trash")
        member(keeper, remaining, "continuous")
        assert not (other/"Renamed.md").exists()
        assert any((keeper/"Vault"/".trash").rglob("Renamed.md"))
        print("Persistent CRDT, offline edits, socket compaction, rename and trash passed")
        manage("revoke", "owner")
        member(owner, first, "revoked")
    print("Shared folder passed: scope, viewer, promotion, mid-preview downgrade and revocation")

# A headless device receives private snapshots from the actual Apple publisher.
with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    admin, source, replica = root/"admin", root/"apple", root/"replica"
    database = root/"headless.sqlite"
    shutil.copytree("tests/fixtures/Vault", source/"Vault")
    (source/"Vault"/"Media.bin").write_bytes(os.urandom(900_000))
    (source/"Vault"/"Empty.md").touch()
    first = pair(admin, "init", "apple", "http://127.0.0.1:47392")
    with server(database, admin/"grants.json") as url:
        writer = code_for(url, first)
        viewer = subprocess.check_output(["python3", "deploy/pair.py", "issue", "agent",
            "--viewer", "--directory", admin, "--server", url], text=True)
        command = ["target/debug/cairn", "--replica", replica, "--json"]

        def pull(code=viewer, failure=None):
            result = subprocess.run([*command, "sync"], input=code, text=True,
                                    capture_output=True, timeout=30)
            assert code.strip() not in result.stdout + result.stderr
            if failure:
                assert result.returncode and failure in result.stderr, result.stderr
                return result.stderr
            assert result.returncode == 0, result.stderr
            return json.loads(result.stdout)

        pull(writer, "requires a private --viewer")
        assert pull()["snapshot"] is None
        run(source, writer)
        initial = pull()
        assert initial["status"] == "installed"
        assert files(replica/"Vault") == files(source/"Vault")
        assert pull()["status"] == "up to date"
        assert not (replica/"Vault"/".obsidian").exists()
        assert all(b"Trail journal" not in f.read_bytes() for f in (replica/".cairn").iterdir())
        assert json.loads(subprocess.check_output([*command, "search", "sunrise"]))["paths"] == ["Welcome.md"]
        with subprocess.Popen([*command, "mcp"], stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, text=True) as client:
            def rpc(method, params, number=None):
                data = dict(jsonrpc="2.0", method=method, params=params)
                if number is not None:
                    data["id"] = number
                client.stdin.write(json.dumps(data) + "\n")
                client.stdin.flush()
                if number is not None:
                    return json.loads(client.stdout.readline())["result"]

            def read(number):
                return rpc("tools/call", dict(name="note_read", arguments=dict(path="Welcome.md")),
                           number)["structuredContent"]["body"]
            try:
                rpc("initialize", dict(protocolVersion="2025-11-25", capabilities={},
                    clientInfo=dict(name="test", version="1")), 1)
                rpc("notifications/initialized", {})
                def ranked(number, query):
                    return rpc("tools/call", dict(name="note_retrieve", arguments=dict(query=query, limit=1)),
                               number)["structuredContent"]["hits"][0]

                assert "sunrise" in read(2)
                prior = ranked(20, "sunrise")
                assert prior["path"] == "Welcome.md" and "sunrise" in prior["excerpt"]
                (source/"Vault"/"Welcome.md").write_text("Updated in Cairn")
                run(source, writer)
                old = (replica/"Vault"/"Welcome.md").read_bytes()
                (replica/"Vault"/"Welcome.md").write_text("local change")
                pull(failure="changed locally")
                assert read(3) == "local change"
                (replica/"Vault"/"Welcome.md").write_bytes(old)
                assert pull()["sequence"] > initial["sequence"]
                assert read(4) == "Updated in Cairn"
                latest = ranked(21, "Updated in Cairn")
                assert latest["excerpt"] == "Updated in Cairn"
                assert latest["revision"] != prior["revision"]
                assert files(replica/"Vault") == files(source/"Vault")
            finally:
                client.stdin.close()
                client.wait(timeout=5)
        # A second sync must not race a polling process. Kill between polls to
        # exercise startup from the persisted cursor without re-fetching history.
        with subprocess.Popen([*command, "sync", "--watch", "1"], stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, text=True) as watcher:
            try:
                watcher.stdin.write(viewer)
                watcher.stdin.close()
                assert select.select([watcher.stdout], [], [], 10)[0]
                assert json.loads(watcher.stdout.readline())["status"] == "up to date"
                pull(failure="another sync")
                (source/"Vault"/"New.md").write_text("published while watching")
                run(source, writer)
                for _ in range(10):
                    assert select.select([watcher.stdout], [], [], 10)[0]
                    if json.loads(watcher.stdout.readline())["status"] == "installed":
                        break
                else:
                    raise AssertionError("Watcher never reported installed")
                assert files(replica/"Vault") == files(source/"Vault")
            finally:
                watcher.kill()
        assert pull()["status"] == "up to date"
        # A broken trailing record must not strand the preceding valid commit.
        nested = source/"Vault"/"North"/"Trips"/"July.md"
        nested.parent.mkdir()
        nested.write_text("authenticated before a damaged record")
        run(source, writer)
        with sqlite3.connect(database) as con:
            con.execute("INSERT INTO ops SELECT share, ?, max(seq)+1, ? FROM ops",
                        (os.urandom(16).hex(), os.urandom(64)))
        assert "Replica installed" in pull(failure="authentication")
        assert files(replica/"Vault") == files(source/"Vault"), "good snapshot stranded"
        assert "Replica up to date" in pull(failure="authentication")
        with sqlite3.connect(database) as con:
            con.execute("DELETE FROM ops WHERE seq=(SELECT max(seq) FROM ops)")
        assert pull()["status"] == "up to date"
        damaged = sorted((replica/".cairn").glob("0*"))[0]
        original = damaged.read_bytes()
        damaged.write_bytes(original[:-1] + bytes([original[-1] ^ 1]))
        pull(failure="authentication")
        damaged.write_bytes(original)
        with sqlite3.connect(database) as con:
            con.execute("DELETE FROM ops WHERE seq=(SELECT max(seq) FROM ops)")
        pull(failure="lost the saved cursor")
        subprocess.check_call(["python3", "deploy/pair.py", "revoke", "agent", "--directory", admin])
        pull(failure="revoked")
        assert files(replica/"Vault") == files(source/"Vault")
    print("Headless replica passed: encrypted Apple snapshots, live MCP refresh, local edits, tampering, rollback and revocation")
# Retention requires an authenticated, self-contained checkpoint and a recent
# acknowledgement from every credential. Test a fresh bootstrap after pruning.
with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    admin, database = root/"admin", root/"log.sqlite"
    owner = pair(admin, "init", "owner", "http://127.0.0.1:47392")
    other = pair(admin, "issue", "other", "http://127.0.0.1:47392")
    share = json.loads(base64.b64decode(owner))["share"]
    source, dest = root/"source", root/"dest"
    (source/"Vault").mkdir(parents=True)
    (dest/"Vault").mkdir(parents=True)
    note = source/"Vault"/"Plan.md"
    note.write_text("one")
    (source/"Vault"/"Image.bin").write_bytes(os.urandom(420000))
    with server(database, admin/"grants.json") as url:
        code = code_for(url, owner)
        run(source, code)
        note.write_text("two")
        run(source, code)
        base, snapshot = run(source, code, "checkpoint").strip().split()
        cli = ["target/debug/cairn-server", "admin"]
        store = ["--db", database, "--grants", admin/"grants.json"]
        def plan():
            return json.loads(subprocess.check_output(cli + ["retention", "plan", *store, "--json"]))
        assert not plan()["items"]
        # Advance only the disposable checkpoint age. The second grant still blocks cleanup.
        with sqlite3.connect(database) as con:
            con.execute("UPDATE checkpoints_v1 SET created=unixepoch()-91*86400 WHERE snapshot=?", (snapshot,))
        assert not plan()["items"]
        run(dest, code_for(url, other))
        note.write_text("three")
        run(source, code)
    reviewed = plan()
    assert [(i["share"], i["target"]) for i in reviewed["items"]] == [(share, base)]
    with sqlite3.connect(database) as con:
        assert con.execute("SELECT min(seq) FROM ops").fetchone() == (1,)
    subprocess.run(cli + ["retention", "apply", *store, "--plan", reviewed["digest"],
                          "--backup-dir", root/"backups"], check=True)
    backup, = (root/"backups").glob("*.sqlite")
    subprocess.run(cli + ["backup", "verify", backup], check=True)
    with sqlite3.connect(database) as con:
        assert con.execute("SELECT id FROM ops ORDER BY seq LIMIT 1").fetchone() == (base,)
    with sqlite3.connect(backup) as con:
        assert con.execute("SELECT min(seq) FROM ops").fetchone() == (1,)
    cold = root/"cold"
    (cold/"Vault").mkdir(parents=True)
    with server(database, admin/"grants.json") as url:
        assert "versions 2 " in run(cold, code_for(url, owner))
        assert files(cold/"Vault") == files(source/"Vault")
        (cold/"Vault"/"Plan.md").write_text("four")
        run(cold, code_for(url, owner))
        assert "versions 3 " in run(cold, code_for(url, owner), "preview")
    print("Checkpoint passed: blocked stale device, backup, pruning, cold restore and append")

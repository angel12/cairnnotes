"""Check deploy/pair.py: hashed tokens in recovery.json and grants merged, not regenerated."""
import base64
import hashlib
import json
from pathlib import Path
import stat
import subprocess
import tempfile

SERVER = "https://notes.example.org"


def run(admin, *args, check=True):
    result = subprocess.run(["python3", "deploy/pair.py", *args, "--directory", admin],
                            capture_output=True, text=True)
    if check:
        assert result.returncode == 0, result.stderr
    return result


def token(code):
    return json.loads(base64.b64decode(code))["token"]


def digest(value):
    return hashlib.sha256(value.encode()).hexdigest()


def grants(path):
    return {g["token_hash"]: g for g in json.loads(path.read_text())}


with tempfile.TemporaryDirectory() as tmp:
    admin = Path(tmp)/"admin"
    mac = token(run(admin, "init", "mac", "--server", SERVER).stdout)
    phone = token(run(admin, "issue", "phone", "--server", SERVER).stdout)
    recovery = (admin/"recovery.json").read_text()
    # Only hashes are stored; the pairing code is the one place a token appears.
    assert mac not in recovery and phone not in recovery
    devices = json.loads(recovery)["devices"]
    assert {d["token_hash"] for d in devices.values()} == {digest(mac), digest(phone)}
    assert all("token" not in d for d in devices.values())
    file = admin/"grants.json"
    assert set(grants(file)) == {digest(mac), digest(phone)}
    assert stat.S_IMODE(file.stat().st_mode) == 0o600
    share = json.loads(recovery)["share"]

    # A grant the tool did not create (here a console-created folder) survives every action.
    foreign = dict(share="f" * 32, write=True, folder_only=True, owner=True, token_hash="a" * 64)
    file.write_text(json.dumps([*json.loads(file.read_text()), foreign]))
    tablet = token(run(admin, "issue", "tablet", "--server", SERVER).stdout)
    assert grants(file)[foreign["token_hash"]] == foreign
    assert digest(tablet) in grants(file)

    # A grant revoked on the server (admin access revoke) is not re-enabled by export.
    file.write_text(json.dumps([g for g in json.loads(file.read_text())
                                if g["token_hash"] != digest(phone)]))
    exported = run(admin, "export")
    assert exported.stdout == ""
    assert "'phone'" in exported.stderr and "revoke phone" in exported.stderr
    assert set(grants(file)) == {digest(mac), digest(tablet), foreign["token_hash"]}

    # Revoking removes the grant, remembers the hash and keeps foreign grants.
    run(admin, "revoke", "tablet")
    assert set(grants(file)) == {digest(mac), foreign["token_hash"]}
    assert digest(tablet) in json.loads((admin/"recovery.json").read_text())["revoked"]
    # Even a stale copy that still holds the revoked grant loses it on export.
    stale = Path(tmp)/"server-grants.json"
    stale.write_text(json.dumps([dict(share=share, write=True, token_hash=digest(tablet)),
                                 dict(share=share, write=True, token_hash=digest(mac))]))
    run(admin, "export", "--grants", str(stale))
    assert set(grants(stale)) == {digest(mac)}

    # Without a grants file, export regenerates every grant from recovery.json.
    file.unlink()
    run(admin, "export")
    assert set(grants(file)) == {digest(mac), digest(phone)}

    # A malformed grants file is refused rather than overwritten.
    file.write_text("{")
    broken = run(admin, "issue", "laptop", "--server", SERVER, check=False)
    assert broken.returncode == 2 and "not a grants list" in broken.stderr
    assert file.read_text() == "{"

with tempfile.TemporaryDirectory() as tmp:
    # recovery.json written by earlier versions holds raw tokens: still readable, then hashed.
    admin = Path(tmp)/"legacy"
    admin.mkdir(mode=0o700)
    share, old = "0" * 32, "1" * 64
    (admin/"recovery.json").write_text(json.dumps(dict(
        share=share, key=base64.b64encode(b"k" * 32).decode(), folder_only=False,
        devices={"mac": dict(share=share, token=old, write=True)})))
    (admin/"grants.json").write_text(json.dumps([dict(share=share, write=True, token_hash=digest(old))]))
    exported = run(admin, "export")
    assert "Replaced raw device tokens" in exported.stderr
    recovery = (admin/"recovery.json").read_text()
    assert old not in recovery and json.loads(recovery)["devices"]["mac"]["token_hash"] == digest(old)
    assert set(grants(admin/"grants.json")) == {digest(old)}
    run(admin, "revoke", "mac")
    assert grants(admin/"grants.json") == {}

print("pair.py passed: hashed recovery tokens, merged grants, legacy recovery files")

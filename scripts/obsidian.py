"""Open only a verified synthetic round-trip result under a disposable Obsidian profile."""
import base64
import json
import re
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time


root = Path(__file__).resolve().parents[1]
fixture = root / "tests/fixtures/Vault"
expected = (fixture / "Welcome.md").read_bytes().replace(b"sunrise", b"dawn").replace(
    b"lake", "lake 🌲".encode())
source = Path(sys.argv[1])
merged = (source / "Welcome.md").read_bytes()
local = "--local" in sys.argv
tokens = [b"field/trips", b"Pack%20list.md"]
if local:
    image, = source.glob("Image-*.png")
    assert re.fullmatch(r"Image-[A-F0-9-]{36}\.png", image.name)
    assert image.read_bytes() == (fixture / "Flag.png").read_bytes()
    expected = (fixture / "Welcome.md").read_bytes().replace(
        b"North/Camp#Map", b"Base camp#Map")
    expected += f"\nRecovered after restart\n\n![[{image.name}]]\n".encode()
    tokens.extend([b"Base camp#Map", image.name.encode()])
else:
    tokens.append(b"North/Camp#Map")
if merged != expected:
    raise ValueError("Expected a synthetic Welcome note")

with tempfile.TemporaryDirectory() as temp:
    work = Path(temp)
    profile = work / "profile"
    profile.mkdir()
    vault = work / "Vault"
    shutil.copytree(fixture, vault)
    (vault / "Welcome.md").write_bytes(merged)
    if "--daily" in sys.argv:
        # Accept only the seven fixed test cases, never arbitrary vault content.
        log = (source.parent / "mac.log").read_bytes()
        daily = vault / "Daily"
        daily.mkdir()
        for n in range(1, 8):
            day = f"2026-01-0{n}"
            marker = f"CAIRN_DAILY {day} ".encode()
            encoded, = [line[len(marker):] for line in log.splitlines() if line.startswith(marker)]
            data = base64.b64decode(encoded, validate=True)
            expected_note = (f"---\ntags: [cairn/trial]\nday: {day}\ndone: true\n---\n"
                             f"# {day}\n\n- [x] ==Review== [[Welcome]]\n").encode()
            if data != expected_note:
                raise ValueError("Unexpected daily note")
            (daily / f"{day}.md").write_bytes(data)
            tokens.append(day.encode())
        tokens.append(b"cairn/trial")
    if local:
        moved = Path("Routes/Base camp.md")
        assert (source / moved).read_bytes() == (fixture / "North/Camp.md").read_bytes().replace(
            b"[[Camp]]", b"[[Base camp]]")
        (vault / "North/Camp.md").unlink()
        (vault / moved).parent.mkdir()
        shutil.copyfile(source / moved, vault / moved)
        shutil.copyfile(image, vault / image.name)
    content = {f: f.read_bytes() for f in vault.rglob("*")
               if f.is_file() and ".obsidian" not in f.parts}
    config = {"vaults": {"cafe000000000001": {
        "path": str(vault), "ts": int(time.time() * 1000), "open": True}},
        "updateDisabled": True}
    (profile / "obsidian.json").write_text(json.dumps(config))
    leaf = {"id": "cafe000000000004", "type": "leaf", "state": {
        "type": "markdown", "state": {"file": "Welcome.md", "mode": "source", "source": False}}}
    tabs = {"id": "cafe000000000003", "type": "tabs", "children": [leaf]}
    workspace = vault / ".obsidian/workspace.json"
    workspace.write_text(json.dumps({"main": {"id": "cafe000000000002", "type": "split",
        "children": [tabs], "direction": "vertical"}, "active": leaf["id"],
        "lastOpenFiles": ["Welcome.md"]}))
    with subprocess.Popen(["/Applications/Obsidian.app/Contents/MacOS/Obsidian",
                           f"--user-data-dir={profile}", "--disable-updates"]) as app:
        try:
            deadline = time.monotonic() + 30
            while time.monotonic() < deadline:
                if app.poll() is not None:
                    raise RuntimeError("Isolated Obsidian instance closed early")
                # These are evidence of indexing, not a supported Obsidian API.
                logs = b"".join(f.read_bytes() for f in (profile / "IndexedDB").rglob("*.log"))
                if all(token in logs for token in tokens) and '"Welcome"' in workspace.read_text():
                    break
                time.sleep(0.25)
            else:
                raise TimeoutError("Could not verify Obsidian's workspace and metadata cache")
        finally:
            app.terminate()
            app.wait(timeout=15)
    for path, original in content.items():
        if path.read_bytes() != original:
            raise ValueError(f"Content changed in {path.name}")
    print(f"Obsidian indexed Welcome and preserved {len(content)} content files")

"""Exercise restart, retry and rename with two independent disposable vaults."""
from contextlib import contextmanager
from pathlib import Path
import shutil
import subprocess
import tempfile
import time


@contextmanager
def relay():
    with subprocess.Popen(["target/debug/relay", "--ephemeral"], stdout=subprocess.PIPE,
                          text=True) as server:
        try:
            url = server.stdout.readline().strip()
            assert url.startswith("http://127.0.0.1:")
            yield url
        finally:
            server.terminate()


def restart(client):
    with subprocess.Popen(["target/exchange", client, "checkpoint"]) as worker:
        try:
            deadline = time.monotonic() + 10
            while not (client / "ready").exists():
                assert worker.poll() is None and time.monotonic() < deadline
                time.sleep(0.01)
        finally:
            worker.kill()
    assert worker.returncode == -9


def run(root, reverse, external):
    a, b = root / "a", root / "b"
    for client in (a, b):
        shutil.copytree("tests/fixtures", client)
    left = a / "Vault/Dawn.md"
    right = b / "Vault/Welcome.md"
    (a / "Vault/Welcome.md").rename(left)
    base = right.read_bytes()
    left.write_bytes(base.replace(b"sunrise", b"dawn"))
    right.write_bytes(base.replace(b"lake", "lake 🌲".encode()))
    restart(b)
    if external:
        right.write_bytes(right.read_bytes().replace(b"Meet", b"Gather"))
    expected = right.read_bytes().replace(b"sunrise", b"dawn")
    # Conventional line-oriented three-way merge on exactly the same input.
    baseline = subprocess.run(["git", "merge-file", "-p", left,
                               "tests/fixtures/Vault/Welcome.md", right], capture_output=True)
    assert baseline.returncode == 1 and b"<<<<<<<" in baseline.stdout
    first, second = (b, a) if reverse else (a, b)
    with relay() as server:
        for client in (first, second, first, second):
            subprocess.run(["target/exchange", client, server], check=True, timeout=15)
    for client in (a, b):
        assert not (client / "Vault/Welcome.md").exists()
        assert (client / "Vault/Dawn.md").read_bytes() == expected
        for other in Path("tests/fixtures/Vault").rglob("*"):
            if other.is_file() and other.name != "Welcome.md":
                assert (client / other.relative_to("tests/fixtures")).read_bytes() == other.read_bytes()
    print(f"First {first.name}, external={external} · Yrs converged, git merge-file conflicted")


for reverse_order in (False, True):
    for outside_edit in (False, True):
        with tempfile.TemporaryDirectory() as directory:
            run(Path(directory), reverse_order, outside_edit)

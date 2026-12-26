"""Kill the local writer immediately after its durable draft checkpoint."""
from pathlib import Path
import shutil
import subprocess
import tempfile
import time

root = Path(tempfile.mkdtemp(dir="build", prefix="recovery."))
vault = root / "Vault"
shutil.copytree("tests/fixtures/Vault", vault)
with subprocess.Popen(["target/local-probe", vault, "checkpoint"]) as process:
    try:
        deadline = time.monotonic() + 15
        while not (root / "ready").exists():
            assert process.poll() is None and time.monotonic() < deadline
            time.sleep(0.02)
    finally:
        process.kill()
assert process.returncode == -9
assert (vault / "Welcome.md").read_bytes() == Path("tests/fixtures/Vault/Welcome.md").read_bytes()
subprocess.run(["target/local-probe", vault, "recover"], check=True)
png, = vault.glob("Image-*.png")
assert png.read_bytes() == Path("tests/fixtures/Vault/Flag.png").read_bytes()
print("Local vault:", vault)
assert (root / "Recovery").is_dir()
assert not list((root / "Recovery").rglob("*.draft"))

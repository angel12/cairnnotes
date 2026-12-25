"""Worker failures must fail the load run even when replay matches every acknowledgment."""
from http.client import IncompleteRead
import json
from pathlib import Path
import runpy
import threading
from types import SimpleNamespace
from unittest.mock import patch

run = runpy.run_path(str(Path(__file__).resolve().parents[1] / "scripts/load-test.py"))["run"]


def simulate(failing, *, readers=1, undercount=0):
    args = SimpleNamespace(seed=7, min_bytes=32, max_bytes=32, writers=1, ops=1, readers=readers,
                           max_p95_ms=None)
    saved = {}
    requests = []

    def call(url, path, token, body=None):
        if path != "/ops/v1/status":
            requests.append(path)
        if failing == "outage":
            raise TimeoutError("offline")
        if body is not None:
            if failing == "writer":
                raise TimeoutError("append timed out")
            saved.update(id=path.split("/")[-1], body=body)
            return 200, b"", {}
        if path == "/ops/v1/status":
            if failing == "status truncated":
                raise IncompleteRead(b"{", 10)
            if failing == "status json":
                return 200, b"{", {}
            # The server snapshot excludes the status request itself.
            status = dict(requests=len(requests) - undercount, errors=0, latency_seconds={},
                          storage=dict(payload_bytes=len(saved.get("body", b""))))
            if failing == "status missing":
                del status["storage"]["payload_bytes"]
            if failing == "status type":
                status["requests"] = "3"
            return 200, json.dumps(status).encode(), {}
        replay = threading.current_thread() is threading.main_thread()
        if replay and failing == "replay truncated":
            raise IncompleteRead(b"partial", 10)
        if not replay and failing == "reader":
            raise TimeoutError("read timed out")
        if saved and (path.endswith("/start") or (failing == "cycle" and requests.count(path) <= 2)):
            headers = {"x-cairn-id": saved["id"], "x-cairn-sequence": "1"}
            if replay and failing == "missing id":
                del headers["x-cairn-id"]
            if replay and failing == "bad sequence":
                headers["x-cairn-sequence"] = "oops"
            return 200, saved["body"], headers
        return 204, b"", {}

    with patch.dict(run.__globals__, call=call):
        return run(args, "unused", [("share", "test")], "metrics")


assert simulate(None)["ok"]
for worker in ("reader", "writer"):
    result = simulate(worker)
    assert not result["ok"] and any(worker in failure for failure in result["failures"])
    assert result["ops_acknowledged"] == (0 if worker == "writer" else 1)
    assert result["payload_bytes"] == (0 if worker == "writer" else 32)

outage = simulate("outage")
assert not outage["ok"]
for phase in ("writer", "reader", "replay", "/ops/v1/status"):
    assert any(phase in failure and "offline" in failure for failure in outage["failures"])

cycle = simulate("cycle")
for phase in ("reader", "replay"):
    assert any(phase in failure and "repeated cursor" in failure for failure in cycle["failures"])

assert simulate(None, readers=0)["ok"]
for missing in (1, 2):
    result = simulate(None, readers=0, undercount=missing)
    assert not result["ok"]
    assert result["failures"] == [f"server counted {3 - missing} < 3 requests"]

for fault, phase, detail in (
    ("replay truncated", "replay share", "IncompleteRead"),
    ("missing id", "replay share", "x-cairn-id"),
    ("bad sequence", "replay share", "ValueError"),
    ("status truncated", "/ops/v1/status", "IncompleteRead"),
    ("status json", "/ops/v1/status", "JSONDecodeError"),
    ("status missing", "/ops/v1/status", "payload_bytes"),
    ("status type", "/ops/v1/status", "requests"),
):
    result = simulate(fault, readers=0)
    assert not result["ok"] and result["ops_acknowledged"] == 1
    assert any(phase in failure and detail in failure for failure in result["failures"]), result

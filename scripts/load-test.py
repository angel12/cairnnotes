#!/usr/bin/env python3
"""Repeatable load test for a Cairn server.

By default it starts `target/debug/cairn-server` (CAIRN_SERVER overrides) on a fresh
temporary store, so two runs with the same arguments do identical work. Writers append
deterministic envelopes to several shares concurrently while readers drain each share
from `start`; afterwards every share is replayed and compared byte for byte, and the
server's own /ops/v1/status counters are checked against what the client sent.

Prints one JSON summary and exits non-zero when any check or threshold fails:

    scripts/load-test.py --shares 4 --writers 8 --ops 200 --readers 4 --max-p95-ms 250
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import random
import secrets
import subprocess
import tempfile
import threading
import time
from urllib.error import HTTPError
from urllib.request import Request, urlopen

os.umask(0o077)

TIMEOUT = 30


def call(url, path, token, body=None, method=None):
    req = Request(url + path, data=body, method=method or ("GET" if body is None else "PUT"),
                  headers={"Authorization": f"Bearer {token}"})
    try:
        with urlopen(req, timeout=TIMEOUT) as response:
            return response.status, response.read(), response.headers
    except HTTPError as error:
        return error.code, error.read(), error.headers


def envelope(seed, share_index, writer, n, size):
    """Deterministic opaque payload of `size` bytes (at least the 28-byte minimum)."""
    stream = hashlib.sha256(f"{seed}:{share_index}:{writer}:{n}".encode()).digest()
    return (stream * (size // len(stream) + 1))[:max(size, 28)]


def op_id(seed, share_index, writer, n):
    return hashlib.sha256(f"id:{seed}:{share_index}:{writer}:{n}".encode()).hexdigest()[:32]


class Stats:
    def __init__(self):
        self.lock = threading.Lock()
        self.latency = {"append": [], "next": []}
        self.status = {}

    def add(self, kind, seconds, status):
        with self.lock:
            self.latency[kind].append(seconds)
            self.status[status] = self.status.get(status, 0) + 1


def percentile(values, q):
    if not values:
        return None
    ordered = sorted(values)
    return ordered[min(len(ordered) - 1, int(q * len(ordered)))]


def run(args, url, shares, metrics_token):
    rng = random.Random(args.seed)
    sizes = [rng.randint(args.min_bytes, args.max_bytes) for _ in range(args.writers * args.ops)]
    stats, expected, failures = Stats(), {s: set() for s, _ in shares}, []
    done = threading.Event()

    def writer(w):
        share_index = w % len(shares)
        share, token = shares[share_index]
        for n in range(args.ops):
            body = envelope(args.seed, share_index, w, n, sizes[w * args.ops + n])
            ident = op_id(args.seed, share_index, w, n)
            started = time.perf_counter()
            status, _, _ = call(url, f"/v1/shares/{share}/ops/{ident}", token, body)
            stats.add("append", time.perf_counter() - started, status)
            if status != 200:
                failures.append(f"append {ident}: {status}")
                continue
            with stats.lock:
                expected[share].add((ident, hashlib.sha256(body).hexdigest()))

    def reader(r):
        share, token = shares[r % len(shares)]
        cursor = "start"
        while True:
            started = time.perf_counter()
            status, _, headers = call(url, f"/v1/shares/{share}/next/{cursor}", token)
            stats.add("next", time.perf_counter() - started, status)
            if status == 200:
                cursor = headers["x-cairn-id"]
            elif status == 204:
                if done.is_set():
                    return
                time.sleep(0.005)
            else:
                failures.append(f"next {cursor}: {status}")
                return

    threads = [threading.Thread(target=writer, args=(w,)) for w in range(args.writers)]
    readers = [threading.Thread(target=reader, args=(r,)) for r in range(args.readers)]
    started = time.perf_counter()
    for t in threads + readers:
        t.start()
    for t in threads:
        t.join()
    write_seconds = time.perf_counter() - started
    done.set()
    for t in readers:
        t.join()

    # Replay every share and compare with what was acknowledged.
    for share, token in shares:
        seen, cursor, seqs = set(), "start", []
        while True:
            status, body, headers = call(url, f"/v1/shares/{share}/next/{cursor}", token)
            if status == 204:
                break
            if status != 200:
                failures.append(f"replay {share}: {status}")
                break
            cursor = headers["x-cairn-id"]
            seqs.append(int(headers["x-cairn-sequence"]))
            seen.add((cursor, hashlib.sha256(body).hexdigest()))
        if seen != expected[share]:
            failures.append(f"replay {share}: {len(seen)} ops differ from {len(expected[share])} acknowledged")
        if seqs != sorted(seqs) or len(set(seqs)) != len(seqs):
            failures.append(f"replay {share}: sequence not strictly increasing")

    appends = stats.latency["append"]
    summary = {
        "seed": args.seed,
        "shares": len(shares), "writers": args.writers, "readers": args.readers,
        "ops_acknowledged": sum(len(v) for v in expected.values()),
        "payload_bytes": sum(sizes),
        "write_seconds": round(write_seconds, 3),
        "appends_per_second": round(len(appends) / write_seconds, 1) if write_seconds else None,
        "append_ms": {q: round(1000 * percentile(appends, v), 2) if appends else None
                      for q, v in (("p50", .5), ("p95", .95), ("p99", .99))},
        "next_requests": len(stats.latency["next"]),
        "status_counts": {str(k): v for k, v in sorted(stats.status.items())},
    }
    if metrics_token:
        status, body, _ = call(url, "/ops/v1/status", metrics_token)
        if status == 200:
            server = json.loads(body)
            summary["server"] = {k: server[k] for k in ("requests", "errors", "latency_seconds")}
            summary["server"]["payload_bytes"] = server["storage"]["payload_bytes"]
            client_requests = sum(stats.status.values())
            if server["requests"] < client_requests:
                failures.append(f"server counted {server['requests']} < {client_requests} requests")
            if server["errors"]:
                failures.append(f"server reported {server['errors']} errors")
        else:
            failures.append(f"/ops/v1/status: {status}")
    if any(int(code) >= 500 for code in summary["status_counts"]):
        failures.append("server errors during load")
    p95 = summary["append_ms"]["p95"]
    if args.max_p95_ms is not None and p95 is not None and p95 > args.max_p95_ms:
        failures.append(f"append p95 {p95} ms exceeds {args.max_p95_ms} ms")
    summary["failures"] = failures[:20]
    summary["ok"] = not failures
    return summary


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--shares", type=int, default=4)
    parser.add_argument("--writers", type=int, default=8)
    parser.add_argument("--ops", type=int, default=100, help="appends per writer")
    parser.add_argument("--readers", type=int, default=4)
    parser.add_argument("--min-bytes", type=int, default=64)
    parser.add_argument("--max-bytes", type=int, default=4096)
    parser.add_argument("--seed", type=int, default=7)
    parser.add_argument("--max-p95-ms", type=float)
    parser.add_argument("--keep", type=Path, metavar="DIR",
                        help="keep the store in DIR, which must be new or empty")
    args = parser.parse_args()
    # The test writes cairn.sqlite and grants.json, the names a restored store uses.
    if args.keep and args.keep.exists() and (not args.keep.is_dir() or any(args.keep.iterdir())):
        parser.error(f"--keep {args.keep} must be a new or empty directory; "
                     "it would replace cairn.sqlite and grants.json there")
    binary = os.environ.get("CAIRN_SERVER", "target/debug/cairn-server")
    metrics_token = secrets.token_hex(32)
    with tempfile.TemporaryDirectory() as tmp:
        root = args.keep or Path(tmp)
        root.mkdir(parents=True, exist_ok=True)
        shares = [(hashlib.sha256(f"share:{args.seed}:{i}".encode()).hexdigest()[:32], secrets.token_hex(32))
                  for i in range(args.shares)]
        (root / "grants.json").write_text(json.dumps([
            {"share": s, "token_hash": hashlib.sha256(t.encode()).hexdigest(), "write": True}
            for s, t in shares]))
        env = dict(os.environ, CAIRN_PORT="0", CAIRN_WEB_ORIGIN="", CAIRN_METRICS_TOKEN=metrics_token)
        with subprocess.Popen([binary, root / "cairn.sqlite", root / "grants.json"], env=env,
                              text=True, stdout=subprocess.PIPE) as proc:
            try:
                url = proc.stdout.readline().strip()
                assert url.startswith("http://"), url
                summary = run(args, url, shares, metrics_token)
            finally:
                proc.terminate()
    print(json.dumps(summary, indent=2))
    raise SystemExit(0 if summary["ok"] else 1)


if __name__ == "__main__":
    main()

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
from concurrent.futures import ThreadPoolExecutor
import hashlib
from http.client import HTTPException
import json
import os
from pathlib import Path
import random
import re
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
    return (stream * (size // len(stream) + 1))[:size]


def op_id(seed, share_index, writer, n):
    return hashlib.sha256(f"id:{seed}:{share_index}:{writer}:{n}".encode()).hexdigest()[:32]


def next_id(headers, visited):
    ident = headers["x-cairn-id"]
    if not ident or not re.fullmatch(r"[0-9a-f]{32}", ident):
        raise ValueError("invalid x-cairn-id")
    if ident in visited:
        raise ValueError("repeated cursor")
    visited.add(ident)
    return ident


def parse_status(body):
    server = json.loads(body)
    result = {k: server[k] for k in ("requests", "errors", "latency_seconds")}
    result["payload_bytes"] = server["storage"]["payload_bytes"]
    for key in ("requests", "errors", "payload_bytes"):
        if type(result[key]) is not int or result[key] < 0:
            raise ValueError(f"invalid {key}")
    if not isinstance(result["latency_seconds"], dict):
        raise ValueError("invalid latency_seconds")
    return result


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
    ordered = sorted(values)
    return ordered[min(len(ordered) - 1, int(q * len(ordered)))]


def run(args, url, shares, metrics_token):
    rng = random.Random(args.seed)
    sizes = [rng.randint(args.min_bytes, args.max_bytes) for _ in range(args.writers * args.ops)]
    stats, expected, failures = Stats(), {s: set() for s, _ in shares}, []
    done = threading.Event()
    payload_bytes = 0

    def writer(w):
        nonlocal payload_bytes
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
                payload_bytes += len(body)
                expected[share].add((ident, hashlib.sha256(body).hexdigest()))

    def reader(r):
        share, token = shares[r % len(shares)]
        cursor, visited = "start", set()
        while True:
            started = time.perf_counter()
            status, _, headers = call(url, f"/v1/shares/{share}/next/{cursor}", token)
            stats.add("next", time.perf_counter() - started, status)
            if status == 200:
                cursor = next_id(headers, visited)
            elif status == 204:
                if done.is_set():
                    return
                time.sleep(0.005)
            else:
                failures.append(f"next {cursor}: {status}")
                return

    def collect(tasks, kind):
        for index, task in enumerate(tasks):
            try:
                task.result()
            except Exception as error:
                failures.append(f"{kind} {index}: {type(error).__name__}: {error}")

    started = time.perf_counter()
    with ThreadPoolExecutor(max_workers=args.writers + args.readers) as pool:
        writers = [pool.submit(writer, w) for w in range(args.writers)]
        try:
            readers = [pool.submit(reader, r) for r in range(args.readers)]
            collect(writers, "writer")
            write_seconds = time.perf_counter() - started
        finally:
            done.set()
        collect(readers, "reader")

    acknowledged = sum(len(v) for v in expected.values())
    if acknowledged != len(sizes):
        failures.append(f"acknowledged {acknowledged} of {len(sizes)} operations")

    # Replay every share and compare with what was acknowledged.
    replay_requests = 0
    for share, token in shares:
        seen, cursor, visited, previous = set(), "start", set(), 0
        while True:
            try:
                status, body, headers = call(url, f"/v1/shares/{share}/next/{cursor}", token)
                replay_requests += 1
                if status == 204:
                    break
                if status != 200:
                    failures.append(f"replay {share}: {status}")
                    break
                cursor = next_id(headers, visited)
                sequence = int(headers["x-cairn-sequence"])
                if sequence <= previous:
                    raise ValueError("sequence not strictly increasing")
                previous = sequence
                seen.add((cursor, hashlib.sha256(body).hexdigest()))
            except (OSError, HTTPException, KeyError, TypeError, ValueError) as error:
                failures.append(f"replay {share}: {type(error).__name__}: {error}")
                break
        if seen != expected[share]:
            failures.append(f"replay {share}: {len(seen)} ops differ from {len(expected[share])} acknowledged")

    appends = stats.latency["append"]
    summary = {
        "seed": args.seed,
        "shares": len(shares), "writers": args.writers, "readers": args.readers,
        "ops_acknowledged": acknowledged,
        "payload_bytes": payload_bytes,
        "write_seconds": round(write_seconds, 3),
        "appends_per_second": round(len(appends) / write_seconds, 1) if write_seconds else None,
        "append_ms": {q: round(1000 * percentile(appends, v), 2) if appends else None
                      for q, v in (("p50", .5), ("p95", .95), ("p99", .99))},
        "next_requests": len(stats.latency["next"]),
        "status_counts": {str(k): v for k, v in sorted(stats.status.items())},
    }
    try:
        status, body, _ = call(url, "/ops/v1/status", metrics_token)
        if status != 200:
            failures.append(f"/ops/v1/status: {status}")
        else:
            server = parse_status(body)
            summary["server"] = server
            if server["payload_bytes"] != payload_bytes:
                failures.append(f"stored payload size differs from {payload_bytes} acknowledged bytes")
            client_requests = sum(stats.status.values()) + replay_requests
            if server["requests"] < client_requests:
                failures.append(f"server counted {server['requests']} < {client_requests} requests")
            if server["errors"]:
                failures.append(f"server reported {server['errors']} errors")
    except (OSError, HTTPException, KeyError, TypeError, ValueError, RecursionError) as error:
        failures.append(f"/ops/v1/status: {type(error).__name__}: {error}")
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
    if min(args.shares, args.writers, args.ops) < 1 or args.readers < 0:
        parser.error("shares, writers and ops must be positive and readers nonnegative")
    if not 28 <= args.min_bytes <= args.max_bytes <= 1024 * 1024:
        parser.error("require 28 <= min-bytes <= max-bytes <= 1048576")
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

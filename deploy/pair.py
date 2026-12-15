#!/usr/bin/env python3
"""Issue separate device tokens offline. Only the grants file goes on the server."""
import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import secrets
import tempfile
from urllib.parse import urlsplit


def save(path, value):
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as out:
        json.dump(value, out, indent=2)
        out.flush()
        os.fsync(out.fileno())
    os.replace(out.name, path)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["init", "issue", "revoke", "export"])
    parser.add_argument("device", nargs="?", help="unique device name")
    parser.add_argument("--server", help="HTTPS URL for the pairing code")
    parser.add_argument("--viewer", action="store_true")
    parser.add_argument("--directory", type=Path, default=Path.home()/".cairn-admin")
    args = parser.parse_args()
    if bool(args.device) != (args.action != "export"):
        parser.error("Supply a device for init, issue or revoke. Export takes no device.")
    os.umask(0o077)
    directory = args.directory
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    recovery = directory/"recovery.json"
    grants = directory/"grants.json"
    if args.action == "init":
        if recovery.exists() or grants.exists():
            parser.error("Refusing to replace an existing share")
        data = dict(share=secrets.token_hex(16), key=base64.b64encode(secrets.token_bytes(32)).decode(),
                    devices={})
    else:
        if not recovery.is_file():
            parser.error("Missing recovery.json. Run init for a new share or restore your offline recovery file.")
        data = json.loads(recovery.read_text())
    devices = data["devices"]
    if args.action == "revoke":
        if args.device not in devices:
            parser.error("Unknown device")
        del devices[args.device]
    elif args.action != "export":
        url = urlsplit(args.server or "")
        if not url.hostname or url.username or url.password or url.fragment or url.query or not (
                url.scheme == "https" or (url.scheme == "http" and url.hostname == "127.0.0.1")):
            parser.error("Provide --server https://your-host or http://127.0.0.1:47392")
        if args.device in devices:
            parser.error("Choose a different name or revoke the previous token")
        devices[args.device] = dict(share=data["share"], token=secrets.token_hex(32), write=not args.viewer)
    if args.action != "export":
        save(recovery, data)
    save(grants, [dict(share=g["share"], write=g["write"],
                       token_hash=hashlib.sha256(g["token"].encode()).hexdigest())
                  for g in devices.values()])
    if args.action in ("init", "issue"):
        pair = dict(server=args.server, share=data["share"], key=data["key"],
                    token=devices[args.device]["token"])
        print(base64.b64encode(json.dumps(pair).encode()).decode())


if __name__ == "__main__":
    main()

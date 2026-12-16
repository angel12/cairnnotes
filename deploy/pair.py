#!/usr/bin/env python3
"""Issue separate device tokens offline. Only the grants file goes on the server.

recovery.json keeps the share key and the SHA-256 of each device token, never the
token itself: a token is shown once, inside the pairing code. Files written by
earlier versions held raw tokens; the next command that reads one rewrites it.

The grants file is updated, not regenerated. Grants for other shares, and grants
this tool did not issue, are kept as they are. A device whose grant is missing
from an existing grants file (for example after `cairn-server admin access
revoke`) is not added back.
"""
import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import secrets
import sys
import tempfile
from urllib.parse import urlsplit


def save(path, value):
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as out:
        json.dump(value, out, indent=2)
        out.flush()
        os.fsync(out.fileno())
    os.replace(out.name, path)


def digest(token):
    return hashlib.sha256(token.encode()).hexdigest()


def hash_tokens(data):
    """Replaces raw tokens from earlier versions by their hashes. Returns whether any changed."""
    changed = False
    for device in data["devices"].values():
        if "token" in device:
            device["token_hash"] = digest(device.pop("token"))
            changed = True
    return changed


def read_grants(path, parser):
    """Returns the grants already in `path`, or None if it does not exist."""
    if not path.exists():
        return None
    try:
        existing = json.loads(path.read_text())
    except ValueError:
        existing = None
    if not isinstance(existing, list) or not all(isinstance(g, dict) for g in existing):
        parser.error(f"{path} is not a grants list. Repair it or move it aside to regenerate it.")
    return existing


def update_grants(path, data, issued, existing):
    """Writes this share's grants into `path`, keeping every grant the tool does not manage."""
    shared = data.get("folder_only", False)
    devices = data["devices"]
    ours = {d["token_hash"] for d in devices.values()} | set(data.get("revoked", []))
    present = {g.get("token_hash") for g in existing or [] if g.get("share") == data["share"]}
    grants = [g for g in existing or []
              if not (g.get("share") == data["share"] and g.get("token_hash") in ours)]
    for name, device in devices.items():
        if existing is not None and name not in issued and device["token_hash"] not in present:
            print(f"warning: {path} has no grant for device {name!r}, so it stays without one. "
                  f"It may have been revoked on the server. Run `pair.py revoke {name}` to record "
                  "that, or move the grants file aside to regenerate every grant.", file=sys.stderr)
            continue
        grants.append(dict(share=data["share"], write=device["write"],
                           **({"folder_only": True, "owner": True} if shared else {}),
                           token_hash=device["token_hash"]))
    save(path, grants)


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("action", choices=["init", "issue", "revoke", "export"])
    parser.add_argument("device", nargs="?", help="unique device name")
    parser.add_argument("--server", help="HTTPS URL for the pairing code")
    parser.add_argument("--viewer", action="store_true", help="read-only private device")
    parser.add_argument("--shared-folder", action="store_true", help="init a new folder-only share")
    parser.add_argument("--directory", type=Path, default=Path.home()/".cairn-admin")
    parser.add_argument("--grants", type=Path,
                        help="grants file to update (default: grants.json in --directory), "
                             "for example a copy of the server's current file")
    args = parser.parse_args()
    if bool(args.device) != (args.action != "export"):
        parser.error("Supply a device except for export.")
    if args.shared_folder and args.action != "init":
        parser.error("Use --shared-folder only when initializing a new share.")
    if args.viewer and (args.action not in ("init", "issue") or args.shared_folder):
        parser.error("Use --viewer only for private devices.")
    os.umask(0o077)
    directory = args.directory
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    recovery = directory/"recovery.json"
    grants = args.grants or directory/"grants.json"
    migrated = False
    if args.action == "init":
        if recovery.exists() or grants.exists():
            parser.error("Refusing to replace an existing share")
        data = dict(share=secrets.token_hex(16), key=base64.b64encode(secrets.token_bytes(32)).decode(),
                    devices={}, folder_only=args.shared_folder)
    else:
        if not recovery.is_file():
            parser.error("Missing recovery.json. Run init for a new share or restore your offline recovery file.")
        data = json.loads(recovery.read_text())
        migrated = hash_tokens(data)
    devices = data["devices"]
    shared = data.get("folder_only", False)
    if args.action == "issue" and shared:
        parser.error("Use Members in the Apple app to issue a single-use invitation.")
    token = None
    if args.action == "revoke":
        if args.device not in devices:
            parser.error("Unknown device")
        revoked = data.setdefault("revoked", [])
        revoked.append(devices.pop(args.device)["token_hash"])
    elif args.action != "export":
        url = urlsplit(args.server or "")
        if not url.hostname or url.username or url.password or url.fragment or url.query or not (
                url.scheme == "https" or (url.scheme == "http" and url.hostname == "127.0.0.1")):
            parser.error("Provide --server https://your-host or http://127.0.0.1:47392")
        if args.device in devices:
            parser.error("Choose a different name or revoke the previous token")
        token = secrets.token_hex(32)
        devices[args.device] = dict(share=data["share"], token_hash=digest(token), write=not args.viewer)
    # Refuse a malformed grants file before recovery.json changes, so a failed
    # run never records a device that got no grant and no pairing code.
    existing = read_grants(grants, parser)
    if args.action != "export" or migrated:
        save(recovery, data)
    update_grants(grants, data, {args.device} if token else set(), existing)
    if token:
        pair = dict(server=args.server, share=data["share"], key=data["key"], token=token)
        if shared:
            pair.update(folderOnly=True, owner=True)
        print(base64.b64encode(json.dumps(pair).encode()).decode())
    if migrated:
        print(f"Replaced raw device tokens in {recovery} with their hashes. Refresh its offline "
              "backup and destroy older copies, which still hold the tokens.", file=sys.stderr)
    if args.action == "export":
        # Grants never go to stdout, where they could land in logs or history.
        print(f"Wrote {grants} (mode 0600). Copy only this file to the server over a private "
              "channel and install it with mode 0600.", file=sys.stderr)


if __name__ == "__main__":
    main()

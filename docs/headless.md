# Phase 6D · Headless encrypted replicas

Run Cairn on a Linux host or Mac without the desktop app. A private viewer device
pulls committed snapshots from the existing [private sync service](private-sync.md).
The local CLI and MCP server can read the latest installed Markdown even when the
server is offline. Changes appear after a writer publishes and the next pull succeeds.

**Choose a dedicated private share for the agent.** A viewer receives the whole
share, including attachments and encrypted history. To expose only a folder,
pair that folder as its own private share on the Apple writer. A Phase 4 membership
invitation uses a different key protocol and is unsupported here. The headless
client refuses editor tokens. It never uploads, accepts proposals, or approves
changes. [Mac review](phase-6.md#phase-6c--review-changes-on-mac) remains local.

## 1. Provision a viewer

On the trusted administrator machine, use the same pairing directory and server
as the existing private share. The example uses the default admin directory.
Choose a new device name and a new output file outside the repository.

```sh
umask 077
python3 deploy/pair.py issue hermes-vps --viewer --server https://notes.example.org > "$HOME/hermes-vps.pair"
```

Install the updated `grants.json` on the server as described in
[provisioning](private-sync.md#provisioning). Transfer only the new pairing file
privately to the replica host. It contains a reusable bearer token and the share
key. Keep it outside the replica and restrict it to the account running sync.
Never copy the admin recovery file to the replica or server.

## 2. Fetch the first snapshot

From a source checkout on the headless host, install the CLI with stable Rust
and a C compiler. The examples assume the pairing file is in the home directory.

```sh
cargo install --locked --path agent
chmod 600 "$HOME/hermes-vps.pair"
cairn --replica "$HOME/cairn-research" sync < "$HOME/hermes-vps.pair"
cairn --replica "$HOME/cairn-research" list --json
```

Use a **new directory** or an empty directory with mode `0700`. Do not use a
working vault. If the result says “waiting for first snapshot”, preview and apply
a private sync on the Apple device, then pull again. Only committed snapshots
become visible. A repeat pull resumes from the last authenticated record.
Add `--json` for status, file count, snapshot UUID, and sequence.

For continuous polling, run this command under the same local account.

```sh
cairn --replica "$HOME/cairn-research" sync --watch 60 < "$HOME/hermes-vps.pair"
```

One process owns sync for each replica. The first pull runs immediately.
Stop with Ctrl-C. A failed pull exits with nonzero status. If a complete authenticated
snapshot is available after viewer confirmation, stderr reports whether the replica
was installed or already up to date before printing the error. Incomplete snapshots
stay out of the vault. When using a service manager, redirect the pairing file into standard
input on every start. Investigate failures before restarting, especially a lost
cursor, invalid ciphertext or a denied device.

## 3. Connect Hermes

Merge this entry into the host's Hermes configuration. Replace both paths with
absolute paths. Use the replica root so each tool call opens the current snapshot.

```yaml
mcp_servers:
  cairn_research:
    command: "/home/hermes/.cargo/bin/cairn"
    args: ["--replica", "/home/hermes/cairn-research", "mcp"]
```

Run `hermes mcp test cairn_research` after the first install. Expect eight read tools.
Run `cairn install-model` under the MCP account to enable [local semantic ranking](phase-6.md#phase-6e--semantic-retrieval).
Try `cairn --replica "$HOME/cairn-research" retrieve "trip planning" --json`.
The model and passage vectors are local to the reader and never enter sync history.
No pairing code goes into the MCP arguments or tool calls. MCP runs separately
from the polling process. A long-running session sees the next complete snapshot
on its next call. Several calls can span more than one revision.

## Storage, recovery and limits

- `.cairn/` holds the share ID and authenticated ciphertext. The CLI reads the
  pairing code from stdin and does not save it. `Vault/` holds **plaintext** notes
  and attachments. Protect the host, its logs, filesystem permissions and backups.
  A model provider may receive the content the agent reads. An agent with shell
  access under the same account could independently read local files and credentials.
- The client uses HTTPS with native certificate roots, except for HTTP on
  `127.0.0.1` in tests. Redirects are rejected. It checks AES-GCM authentication,
  sequence numbers, snapshot ancestry, SHA-256 references and relative paths.
  Private sync remains experimental and has the same [protocol limits](private-sync.md#protocol-and-limits)
  as the Apple client.
- Use a local filesystem supporting advisory locks and atomic directory exchange.
  The client stages a complete tree before switching. Allow space for ciphertext
  plus two copies of the files. A forced stop or conflicting edit can leave a
  private `.stage-*` directory. Check it for unsaved local work before cleanup.
- Keep the replica read-only in normal use. Local edits can be visible to readers
  and block refresh. Preserve changes outside the replica and pull to a fresh
  directory. For a missing server anchor, verify server recovery before reconnecting.
  Never discard a destination to force a refresh.
- This preview caps encrypted history and each materialized snapshot at 256 MiB
  each, manifests at 16 MiB and individual agent Markdown reads at 4 MiB. Startup
  authenticates the cached history in memory. Polling checks installed file bytes.
  There is no compaction.
- To revoke a device, run `python3 deploy/pair.py revoke hermes-vps` in the same
  admin setup and replace server grants. Future pulls fail. Previously downloaded
  content remains readable offline. Stop the local MCP process and remove access
  to the replica and pairing file separately.

## Verification

On Mac, run `./scripts/prepare.sh` followed by `./scripts/private-sync.sh`.
The disposable server test publishes with the Apple client and compares every
visible file, exercises polling, restarts and a live MCP session, then tests
conflicts, tampering, missing history and revocation.

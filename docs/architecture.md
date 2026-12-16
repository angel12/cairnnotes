# Architecture

This page describes the repository as it is. It began as the milestone 0 proposal; the rationale that still applies is kept below, and [departures from the proposal](#departures-from-the-original-proposal) lists what changed. The [roadmap](roadmap.md) tracks what each phase has demonstrated.

## Repository layout

| Path | Contents |
| --- | --- |
| `apps/apple/` | One SwiftUI app for Mac, iPhone and iPad: vault browsing, the TextKit source editor, panes and workspaces, file sync, coediting, account and agent settings. `apps/apple/Ink/` holds handwritten notes |
| `apps/linux/` | `cairn-linux`, a Linux desktop preview. The window opens a vault and edits Markdown. Scanning, links and merges stay in `src/`. See [Linux](linux.md) |
| `src/` | The `cairn` Rust core crate, linked into the apps. `src/bin/bindings.rs` generates the Swift bindings; `src/bin/relay.rs` is a debug-only sample relay |
| `server/` | `cairn-server`: the Axum sync service, its admin CLI and the web console (`server/web/`, compiled into the binary) |
| `agent/` | `cairn-agent`, which builds the `cairn` CLI: read-only vault access, local MCP, semantic retrieval, Mac-reviewed proposals and headless replicas |
| `deploy/` | Dockerfile, Docker Compose file, Caddy reverse proxy and pairing helper |
| `scripts/` | Build, check and end-to-end test drivers |
| `tests/` | Rust integration tests, Python end-to-end tests, Swift probes, app-hosted XCTest suites (`tests/apple/`) and the fixture vault (`tests/fixtures/`) |
| `skills/` | The Hermes agent skill |

The Rust code is one Cargo workspace: the root `cairn` crate plus the `server`, `agent` and `apps/linux` members.

## Clients

The Rust core runs **inside** each app, so a vault works offline without a localhost service. One multiplatform SwiftUI app has platform-specific scenes and editor controls. This keeps vault semantics consistent across platforms while letting each OS handle files, text input and accessibility.

| Boundary | Responsibility |
| --- | --- |
| SwiftUI and AppKit/UIKit | Navigation, tabs, panes, commands, drag and drop, file picker, access grants, Keychain, coordinated I/O and lifecycle |
| TextKit editor | Wraps NSTextView and UITextView. Keeps a responsive local buffer, composition and undo, and defers remote coediting changes during marked text input |
| Swift vault services | Coordinated reads and compare-before-replace writes (`NoteFile`), scoped disk mutations and Trash (`VaultDisk`), and an in-memory note index refreshed from disk (`VaultIndex`) |
| Swift sync | File-sync snapshots, plans and installation (`PrivateSync`, `SyncArchive`, `SyncPlan`, `SyncVault`), coediting transport (`LiveSync`, `LiveWire`), shared-folder membership and account sign-in. Content is encrypted on the device with CryptoKit AES-GCM before upload |
| Rust core (`cairn`) | Vault scanning, Markdown spans and tables, link resolution and note indexing, frontmatter, graph layout, Canvas and Bases, handwritten-note files, Yrs document replicas, three-way Markdown merge and coediting anchors |
| Bindings | [UniFFI](https://mozilla.github.io/uniffi-rs/latest/) generates `Generated/cairn.swift` and a module map. Each app links the core's static library, `libcairn.a`, built per platform and per configuration |

Text ranges are UTF-16 at the Apple boundary. Coediting documents use UTF-16 offsets, and Rust converts carets to Yrs sticky positions and back (`live_anchor`, `live_offset`). Exported functions exchange strings and byte buffers; replica state crosses the boundary as encoded Yrs updates. The core catches panics while decoding untrusted CRDT data and reports them as errors, so release builds keep `panic = "unwind"`.

The Linux preview is a separate shell in `apps/linux`. It is not linked into the Apple targets. `project.yml` still compiles only `apps/apple`. Reads and writes there follow the same rules as `NoteFile` at a smaller scale: a regular file, no symbolic-link escape, compare-before-replace, and a rename in the same directory. They do not use Apple file coordination. The window is egui; the session API is what a later toolkit would keep. See [Linux](linux.md).

## Disk contract

These are the design rules the apps are held to. The [user guide](../README.md) and phase records state what is tested.

- Markdown files and attachments are the portable user data. Cairn state lives outside the vault. Search indexes are disposable and separate from sync identities, last common versions, pending edits and recovery snapshots. Rebuilding search must never reset sync.
- Start with user-selected local directories and app-managed mobile storage, using [Apple directory access](https://developer.apple.com/documentation/uikit/providing-access-to-directories) and coordinated reads and writes. Never silently move a vault.
- Preserve original bytes outside edited ranges, including line endings, BOM and unknown syntax. Avoid whole-file YAML serialization. Ignore `.obsidian` and other hidden configuration for sync by default.
- Journal edits durably before indicating a local save. Check the expected disk version during coordinated replacement. Replay interrupted work idempotently. If the disk changed, merge the common base, local buffer and external file, and keep both versions when uncertain.
- Missing permissions, unavailable providers and incomplete scans never imply deletion. Detect case and Unicode collisions and names unsupported on other platforms. Reject path traversal and symlink escapes.
- Use one sync engine per folder. Local editing remains available when sync is paused.

## Cairn server

`cairn-server` is a separately deployable Rust service built on Axum. All server state is in one SQLite database (`rusqlite`, bundled SQLite, `PRAGMA synchronous=FULL`): the append-only log of encrypted envelopes per share, checkpoints, live coediting rooms and their tombstones, memberships, device pairings, access records, quotas, the audit log and web-console accounts and sessions. Attachments travel as encrypted chunk records in the same log; there is no separate blob directory. Grants (token hashes) are read from a JSON file that must not be readable by group or others.

The HTTP API is versioned under `/v1/shares/{share}/…` for appends, cursor reads, membership, device pairing, live rooms, presence and retirement, with a WebSocket for live rooms. `/healthz` sits outside the load-shedding limit. The same binary provides `cairn-server admin …` for local administration and `--healthcheck` for container probes. See [server administration](server-admin.md) and [operations](operations.md).

The server never sees plaintext. It sees membership, timing, sizes and opaque share and room identifiers. Losing every device and recovery key makes the encrypted backup unreadable, and revocation cannot retract copies already delivered. Independent protocol review is still needed.

Cairn owns its protocol, accounts and storage. It borrows ideas from the earlier VaultMesh project (stable document IDs, folder shares, durable acknowledgments and reconnect testing), but no VaultMesh installation or Obsidian plugin is required, and VaultMesh endpoints are outside the compatibility target.

### Sync and coediting

- **File sync** uses an installed snapshot for its three-way merge. A foreground timer or an iOS refresh task checks the selected scope. A generation check prevents a preview made during typing from installing over the editor. A file lock, per-file byte comparisons and a recovery journal protect installation. See [private sync](private-sync.md) and [Phase 7](phase-7.md).
- **Coediting** uses Yrs with independent actors, shared initial item IDs and relative UTF-16 selection anchors. The room digest binds the share, stable file ID and document lineage to the current key. Encrypted snapshots carry compatible document history across offline sessions. A WebSocket notifies peers of committed changes and presence; HTTP polling covers reconnects. Both transports recheck permissions.
- **Delivery** uses conditional append. AES-GCM binds each edit to the room and expected sequence, and a competing writer retries after pulling the winner. Eligible writers periodically replace earlier operations with a complete encrypted state in a single transaction. The app still saves ordinary Markdown through its draft pipeline.
- **Retention** uses a self-contained encrypted checkpoint. The server checks client capabilities and cursors before removing an older prefix. Live rooms retire only after a matching snapshot is installed and the server confirms the same head. See [checkpoint retention](snapshot-retention.md).

## Agent access

The `cairn` CLI (crate `cairn-agent`) reads saved Markdown from one selected folder through its own Rust vault API, serves the same tools over MCP on standard input and output, and ranks passages with a local embedding model. Proposals are queued under a Mac-issued grant; only the Mac app approves and applies them. On a headless host it can keep a pull-only, read-only replica of a private share and decrypt it locally. See [Phase 6](phase-6.md) and [headless replicas](headless.md).

## Build

`scripts/prepare.sh` builds the core, generates the bindings and runs XcodeGen on `project.yml`. Debug builds link the `debug` copy of `libcairn.a` and Release builds the `release` copy, which `./scripts/prepare.sh --release` builds. The Mac app links `target/<profile>/libcairn.a`, built for the host architecture only; the iOS targets link `target/<triple>/<profile>/libcairn.a`. `rust-toolchain.toml` pins the compiler. The server image is built from `deploy/Dockerfile` with digest-pinned base images.

## Failure matrix

| Exercise | Required result |
| --- | --- |
| Two offline writers, repeated and reordered delivery, emoji edits | Both replicas converge, preserve independent insertions and retain recoverable history |
| External editor saves while remote changes arrive | Merge disjoint edits, expose ambiguous ones, no endless write loop |
| Rename versus edit, delete versus edit, case-only collision | Stable identity or explicit recovery copy, no silent overwrite |
| Process killed before and after local save or server acknowledgment | Durable work survives replay without duplicate files |
| Phone sleeps mid-upload, server restarts, partial blob arrives | Resume and verify bytes before exposing the attachment |
| Folder access disappears or a cloud placeholder is evicted | Pause affected operations without broadcasting deletes |
| Viewer attempts a write or offline member returns after revocation | Server refuses unauthorized changes, local work remains exportable |
| Restore backup on a new host and pair a clean client | Recover expected files and links, flag stale server state before applying deletes |

## Departures from the original proposal

| Proposed | Built |
| --- | --- |
| Separate `crates/vault`, `crates/sync`, `crates/protocol` and `crates/bindings` | One root crate, `cairn`, with modules under `src/`. Sync and protocol logic live in the Swift app, the server and the agent |
| Metadata and full-text index in SQLite FTS5 | An in-memory index in the app (`VaultIndex`), refreshed from disk; the agent reads saved files directly and caches only embedding vectors |
| SQLite plus a blob directory on the server | One SQLite database; attachments are encrypted chunk records in the log |
| An XCFramework | A static library per platform and configuration, linked through `OTHER_LDFLAGS` |
| Shared wire types between server and client | The server stores opaque envelopes; the Swift client and the Rust agent each implement the client side |

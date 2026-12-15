# Proposed architecture

The Apple-first rollout and independent Cairn server are product decisions. The implementation choices below are proposals to validate in milestone 0.

## Clients

Use a Rust library **inside** each client. It runs offline without a localhost service. Build one multiplatform SwiftUI app with platform-specific scenes and editor controls. This keeps vault semantics consistent across platforms while letting each OS handle files, text input and accessibility.

| Boundary | Responsibility |
| --- | --- |
| SwiftUI and AppKit/UIKit | Navigation, tabs, commands, drag and drop, share sheet, Keychain, file picker, access grants, coordinated I/O, change notifications and lifecycle |
| TextKit editor | Wrap NSTextView and UITextView. Maintain a responsive local buffer, composition and undo. Send incremental edits tagged with a document revision. Defer remote patches during active composition and rebase selection |
| Rust vault core | Parse Markdown with source ranges, resolve links, plan renames, maintain a backlink graph, index metadata and full text in SQLite FTS5, reconcile external edits and maintain local history |
| Rust sync client | Stable identities, pending operations, text merge, attachment transfers, encryption if selected, retry and resume |
| Bindings | Generate Swift and later Kotlin APIs with [UniFFI](https://mozilla.github.io/uniffi-rs/latest/). Package Apple builds as an XCFramework. Expose document handles, batched changes, paged queries and asynchronous events |

Define text ranges in UTF-16 at the Apple boundary and test conversion to Rust byte offsets. Reject stale range edits and resynchronize the buffer without discarding local text. Keep parsing, indexing, network calls and disk waits off the main thread. Share one document session across panes.

## Disk contract

- Markdown files and attachments are the portable user data. Store Cairn state outside the vault. Separate disposable search indexes from durable sync identities, last common versions, pending edits and recovery snapshots. Rebuilding search must never reset sync.
- Start with user-selected local directories and app-managed mobile storage. Use [Apple directory access](https://developer.apple.com/documentation/uikit/providing-access-to-directories) and coordinated reads/writes. Validate provider behavior before enabling writes. Offer an explicit copy when in-place access is unavailable. Never silently move a vault.
- Preserve original bytes outside edited ranges, including line endings, BOM and unknown syntax. Avoid whole-file YAML serialization. Detect invalid encodings and open read-only until resolved. Ignore .obsidian and other hidden configuration for sync by default.
- Journal edits durably before indicating local save. Check the expected disk version during coordinated replacement, write safely, then mark the operation materialized. Replay interrupted work idempotently. If the disk changed, merge the common base, local buffer and external file. Keep both versions when uncertain.
- Reconcile on startup, resume and watcher events. Missing permissions, unavailable providers and incomplete scans never imply deletion. Preview linked-file changes before a rename and journal the entire operation for recovery. Detect case and Unicode collisions and names unsupported on other platforms. Reject path traversal and symlink escapes.
- Warn about overlapping sync engines. Use separate local copies per device with one sync engine per folder. Local editing remains available if sync is paused.

## Cairn server

Build a separately deployable Rust service with Axum, SQLite on persistent local storage and a blob directory. Start with a single self-hosted instance and a Docker Compose example. Keep server and client in one repository with shared wire types and independent version negotiation. A server outage must never block editing.

Borrow stable document IDs, folder shares, durable acknowledgments and reconnect testing from [VaultMesh](https://git.spencermcguire.com/spencer/vaultmesh) and its [protocol notes](https://git.spencermcguire.com/spencer/vaultmesh/src/branch/main/docs/architecture/protocol-v0.md). Cairn owns its protocol, accounts and storage. No VaultMesh installation or Obsidian plugin is required. Existing VaultMesh endpoints are outside the compatibility target.

### Phase 7 implementation

Cairn encrypts filenames, note contents, attachments, Yrs updates and presence on the client. The relay sees membership, timing, sizes and opaque room identifiers. Local vaults, drafts and recovery exports remain readable on the device. Losing every device and recovery key makes the encrypted backup unreadable. Revocation cannot retract existing copies. Independent protocol review is still needed.

- **File sync** uses an installed snapshot for its three-way merge. A foreground timer or an iOS refresh task checks the selected scope. A generation check prevents a preview made during typing from installing over the editor. A file lock, per-file byte comparisons and a recovery journal protect installation.
- **Coediting** uses Yrs with independent actors, shared initial item IDs and relative UTF-16 selection anchors. The room digest binds the share, stable file ID and document lineage to the current key. Encrypted snapshots carry compatible document history across offline sessions. A WebSocket notifies peers of committed changes and presence. HTTP polling covers reconnects. Both transports recheck permissions.
- **Delivery** uses conditional append. AES-GCM binds each edit to the room and expected sequence, and a competing writer retries after pulling the winner. An encrypted local checkpoint preserves item identities across retries. Eligible writers periodically replace earlier operations with a complete encrypted state in a single transaction. The app still saves ordinary Markdown through its draft pipeline.
- **Retention** uses a self-contained encrypted checkpoint. A client reuploads every referenced chunk and records its boundary inside the authenticated snapshot. The server checks client capabilities and cursors before removing an older prefix. Live rooms can retire only after a matching snapshot is installed and the server confirms the same head. See [checkpoint retention](snapshot-retention.md) and [the setup guide](phase-7.md).

### Longer-term sync lifecycle targets

1. Add a server URL in Settings, authenticate, pair the device and select a vault or folder. Preview upload, download and collisions before linking populated folders. Forbid overlapping shares initially. Warn when an embedded file is outside the share.
2. Use HTTPS for account, device, snapshot and resumable blob operations. Use a WebSocket for foreground updates and ephemeral presence. Negotiate versions and reject incompatible writes. Support catch-up from a persisted per-share sequence number after suspension. Treat [mobile background execution](https://developer.apple.com/documentation/backgroundtasks/choosing-background-strategies-for-your-app) as opportunistic.
3. Give each file an ID independent of path. Record creates, moves, tombstones and versions in a share manifest. Try [Yrs](https://docs.rs/yrs/latest/yrs/) for collaborative text. Compare against a three-way merge baseline for memory, offline behavior and recovery. Preserve concurrent changes to binary files and unsupported structured documents as separate revisions.
4. Persist outgoing operations locally with unique IDs. Deduplicate retries on the server, assign a per-share sequence and acknowledge only after durable commit. Verify complete blobs before publishing their references. Scope deduplication to a share. Advance the receiving cursor only after durable local capture. Distinguish saved locally, queued, synced, paused and needs attention in the UI.
5. Resolve concurrent renames deterministically and retain the alternative in history. Recover edited content after a concurrent delete. Never let a stale client recreate a deleted tree silently. Use verified snapshots and a resync path for clients older than retained history. Preserve unsent edits before resetting a replica.
6. Provide version history, trash, independent backups and restore drills. Back up database and referenced blobs consistently. Verify restore with a fresh client and recovery material. Sync alone cannot protect against a deletion propagated everywhere.

### Failure matrix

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

## Suggested repository layout

- `apps/apple/` — shared Swift packages, platform scenes, editor and file adapters
- `crates/vault/` — document model, parsing, links, storage and search
- `crates/sync/` and `crates/protocol/` — client state machine and versioned messages
- `crates/bindings/` — small mobile and desktop API
- `server/` and `deploy/` — Cairn service, migrations, deployment and recovery
- `tests/fixtures/` and `tests/convergence/` — portable vault corpus and deterministic failure simulations

Create these as the first experiments require them. Keep the vault crate independent of networking and Apple frameworks.

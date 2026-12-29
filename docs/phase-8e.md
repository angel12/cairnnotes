# Phase 8E · Production readiness

## Server upgrade · 2026-12-29

Upgraded the internal server from `0da3d68` to `ffc3e3a`. No new quota was enabled.
On an isolated copy with matching grants, the new server migrated the
database. The previous binary then opened that same migrated copy and
passed its health check. This rehearsal did not include post-upgrade writes.
Pre-upgrade and post-upgrade backups passed SQLite integrity checks.
All snapshot operations, live edits and claimed private pairings matched.
One expired, unclaimed code was removed. An earlier rehearsal with empty
grants pruned every pairing on a disposable copy. Follow the
[restore procedure](operations.md#restore) to preserve pairings.

Trusted internal HTTPS served the dashboard with setup closed. Unauthenticated
sync and WebSocket requests returned 401 and a dummy bearer returned 403.
Two spot checks within four minutes of startup reported no restarts, application errors or proxy 5xx responses.
These checks do not establish authenticated sync or recovery after host loss.

## Repeatable release checks

Use disposable credentials. Keep logs local because they can contain test tokens.

| Command | Evidence |
| --- | --- |
| `scripts/private-sync.sh` | Backup, recovery, paired device replay, stale cursors, offline edits and fresh-client attachment bytes |
| `scripts/roundtrip.sh <iPhone-simulator-UDID>` | Mac and phone coediting, live folders and recovery of the other client's snapshot with fresh viewer credentials |
| `scripts/roundtrip.sh <iPad-simulator-UDID>` | Repeat the paired test on a tablet simulator |

## Validation record · 2026-12-29

The recovery drill passed with invalid inherited service settings. A device
claimed before backup replayed the same bytes after restore. Two offline
clients changed the same word. In both reconnect orders they converged on
the first writer's note and a recovered copy of the other version.

Clients built from `ffc3e3a` ran on macOS 27.2.1 and the iPhone 18 Pro
and iPad simulators (both 27.0). Both Mac-to-simulator runs passed, including the fresh viewer restore in
each direction. Each main run had 249 tests per platform and zero failures.
The iPhone and iPad simulators each skipped one unsupported dictation test.

Obsidian 1.13.7 indexed the synthetic Mac and iPhone round-trip vault under
a disposable profile. All eight content files were byte-identical afterward.
The real vault and its separate local baseline matched by SHA-256 at the
start of validation. The seven-day field trial remains open.

## Remaining device checks

Record the build, OS, device, elapsed time and result for each run. Keep vault
contents, credentials, filenames and device identifiers out of this record.

- [ ] Confirm existing Mac and iPhone pairings work without re-enrollment.
  Use a disposable note and attachment. Sync in each direction and compare
  file hashes. Check the iPad separately.
- [ ] On a test share, edit the same paragraph offline on two devices.
  Reconnect in both orders and confirm both versions remain recoverable.
- [ ] Lock the phone and iPad with pending changes. Record actual background
  refresh, foreground catch-up, battery use and memory pressure. Test file
  provider eviction and permission loss on a disposable vault.
- [ ] Restore to an isolated destination and compare a fresh client's files
  with known hashes. Verify off-host backup availability separately.
- [ ] Use a backed-up vault for seven days. Compare daily changes against
  the baseline and expected edits. Reopen a copy in Obsidian and verify
  links, attachments and unchanged files. Record any unexpected changes.

# Resource baseline for #197

Synthetic inputs at `610f3bf`, Apple M4, macOS 27.2.1, Rust 1.100.1.
In a fresh `git archive` extraction, run
`cargo build --locked --release -p cairn --lib -p cairn-server --bin cairn-server`.
Other builds were running, so wall time includes substantial scheduling
delays. Peak RSS comes from `/usr/bin/time -l` and includes process setup.
All memory and storage figures are in MiB.

## Canvas inspection and replica editing

| Input | CPU ms | Wall ms | Peak live | Total requested | Peak RSS |
| --- | ---: | ---: | ---: | ---: | ---: |
| 2,000 nodes | 0.15 | 0.15 | 0.169 | 0.200 | 2.4 |
| 2,001 nodes | 0.14 | 0.14 | 0.169 | 0.200 | 2.4 |
| 100,000 nodes | 5.75 | 24.59 | 8.867 | 10.867 | 15.9 |
| 1,000,000 nodes | 58.09 | 431.19 | 84.665 | 100.665 | 192.7 |
| Edit 4 KiB | 0.25 | 0.25 | 0.620 | 0.872 | 3.2 |
| Edit 64 KiB | 3.18 | 3.68 | 4.753 | 8.477 | 13.3 |
| Edit 512 KiB | 20.43 | 147.31 | 38.003 | 55.289 | 232.6 |

Link an optimized Rust driver to the release library. Run one process per row.
Wrap Rust's system allocator with atomic counters.
Count requested sizes on allocation and the full new size on reallocation.
Subtract freed or replaced sizes from live bytes. Reset totals and the live
high water mark at entry, then report peak live bytes above the entry level.
Take medians of 11 calls after two warmups, using `Instant` and
`CLOCK_PROCESS_CPUTIME_ID` through return. Drop the result afterward.
Input construction is outside the counters.

- Pass `{"nodes":[{},{},…]}` without spaces to `inspect_canvas`. Empty
  objects isolate list overhead. At 2,000 they are skipped. Larger lists
  return the display-limit error after parsing, even well below 16 MiB.
- For each body of N ASCII `a`s, reuse `edit(&[], &body, "n").unwrap().bytes`
  as the starting state. Append one `b` to the target and call
  `edit(&state, &target, "n")`. This includes restore, diff and both
  snapshots. It cannot attribute a fraction of the cost to either snapshot.

## SQLite compaction

| Rows inserted | DB before → after (logical) | Scratch | WAL | Peak disk incl. DB | Peak RSS |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 1,024 | 64.8 → 48.7 | 48.7 | 49.3 | 162.9 | 9.9 |
| 4,096 | 258.5 → 193.9 | 208.1 | 208.0 | 688.6 | 9.6 |
| 8,192 | 516.7 → 387.6 | 400.9 | 400.0 | 1,329.7 | 9.7 |

With bundled SQLite 3.55.0 in an isolated directory, initialize each empty file with
`cairn-server admin compact --db FILE`. Use SQLite with 4 KiB pages,
substituting the row count for N, and close the connection.

```sql
PRAGMA journal_mode=WAL;
WITH RECURSIVE t(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM t WHERE i<N)
INSERT INTO ops SELECT 's',printf('%d',i),i,zeroblob(65536) FROM t;
DELETE FROM ops WHERE seq%4=0;
```

Run compact once with `SQLITE_TMPDIR` and `TMPDIR` pointing to a private
scratch directory. Interpose `close` and `ftruncate` and record `fstat`
sizes before each call. At close of SQLite's already unlinked `etilqs_*`
file, sum blocks allocated to the database, WAL, shared memory and scratch
file (`st_blocks × 512`) for observed peak disk use. Directory scans miss
the temporary file. All three runs passed `PRAGMA quick_check` and retained
75% of the rows.

Scratch and WAL each grew to roughly the compacted database size.
Only scratch would use Compose’s memory-backed `/tmp`. The WAL stays on
the database volume. These runs used disk-backed scratch. They do not
show whether compaction would exhaust the container’s 512 MiB limit.

## Phase 8B · Incremental index updates

The first comparison uses the original 5,000-note Mac fixture at `2ea8a07`. Each note links
to the next one in a ring. The fixture spans 40 folders. The benchmark builds
the index once and takes five samples, each on a fresh value copy of that index.
Each sample searches for a word in every note, adds a new image in an existing
folder and adds a uniquely named note linking to an existing note. The update
timings exclude reading and writing the files, image conversion and UI rendering.

Apple M4, macOS 27.2.1, Debug, baseline `fc78644`. Times are medians in
milliseconds except for the single index build. Use these local observations for comparison only.

| Operation | Baseline | Selective link updates |
| --- | ---: | ---: |
| Build index from disk | 4,009 | 4,007 |
| Search for `moraine` | 9.99 | 10.36 |
| Add unreferenced PNG to index | 189.29 | 0.036 |
| Add uniquely named note to index | 207.84 | 19.12 |

### Opening and updating larger vaults

The expanded fixture adds a link from every note to a missing `Hub` note.
Creating that note last exercises the case where every source needs another
link lookup. The note and image columns use new names with no incoming links.
The edit column times 100 in-memory saves of one note. It excludes disk writes.
Each search matches every note, so the cost includes materializing all results.

On the same Mac, the 10,000-note fixture took 8.22 s to build and 8.10 s to
reopen before concurrent reads. With up to four readers, the corresponding
times were 5.80 s and 5.66 s. Median unique note insertion fell from 27.18 ms
to 1.08 ms when only the affected sidebar branch was updated. These are
development measurements before the final foreground refresh changes.
A separate 10k Mac run at `723c03b` with no concurrent benchmark took
5.62 s to build, 5.61 s to reopen and 147 MiB peak RSS. These benchmarks
measure initial builds and in-memory updates only. The periodic
foreground check still enumerates the entire vault.

The following sweep ran Mac and iPhone 18 Pro Simulator (iOS 27.0)
jobs on the same M4. In particular, the Mac 10k run overlapped the simulator
50k run. The times below include that contention. In an earlier Mac 50k
run, the first build took 28.02 s and peak RSS was 287 MiB. The difference
between runs is large enough that these numbers should not be used as limits.

| Host | Notes | First build (s) | Reopen (s) | Peak RSS (MiB) | Search (ms) | PNG (ms) | Note (ms) | 100 edits (ms) | Hub (s) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Mac | 1,000 | 1.05 | 0.98 | 117 | 2.07 | 0.029 | 0.17 | 1.71 | 0.06 |
| Mac | 10,000 | 10.54 | 10.66 | 141 | 21.28 | 0.042 | 1.38 | 1.99 | 0.62 |
| Mac | 50,000 | 51.22 | 33.96 | 218 | 107.72 | 0.045 | 8.65 | 3.24 | 3.10 |
| iPhone Simulator | 1,000 | 0.91 | 0.74 | 398 | 2.01 | 0.018 | 0.12 | 1.61 | 0.06 |
| iPhone Simulator | 10,000 | 8.91 | 9.52 | 417 | 19.70 | 0.034 | 1.16 | 1.80 | 0.59 |
| iPhone Simulator | 50,000 | 58.67 | 67.86 | 388 | 102.02 | 0.045 | 6.99 | 2.96 | 3.04 |

Search, PNG, note and edit times are medians of five samples. First build,
reopen and hub insertion are single samples in one process. The first build
starts after creating the fixture, so the OS may already cache the files.
Reopen constructs another index from disk. Peak RSS covers the entire test
host through the hub insertion, including fixture creation, both builds and
the test runtime. The simulator runs on the Mac and shares its resources.
Some runs overlapped builds or other tests. Use physical devices for battery,
memory pressure and app launch measurements.

### Reproduction

On a prepared checkout, run one size per process and read the `8B` lines.
Use `1000`, `10000` or `50000`. The normal test uses 5,000 notes without the
timing loop. To compare an earlier implementation, keep the fixture and
timing code identical on both revisions.

```sh
TEST_RUNNER_CAIRN_INDEX_BENCHMARK=10000 xcodebuild -project Cairn.xcodeproj \
  -configuration Debug -scheme CairnMac -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath build/mac -only-testing:MacTests/IndexUpdateTests/testLargeVaultSearchAndUpdates test

TEST_RUNNER_CAIRN_INDEX_BENCHMARK=10000 xcodebuild -project Cairn.xcodeproj \
  -configuration Debug -scheme CairnMobile -destination "platform=iOS Simulator,id=$UDID" \
  -derivedDataPath build/mobile ARCHS=arm64 \
  -only-testing:MobileTests/IndexUpdateTests/testLargeVaultSearchAndUpdates test
```

### Remaining costs

The reverse index holds source paths for every referenced filename, including
missing or ambiguous ones. A popular name can still affect the entire vault.
The sidebar falls back to a rebuild for missing ancestors or sort ties.
Foreground checks still enumerate file metadata. Unknown structural changes
still trigger a full rebuild, and opening a vault still reads each note.

## Phase 8C · Automatic sync

### What changes on the next poll

- Automatic previews retain up to 16 MiB of local file contents across at
  most 4,096 paths per engine. A poll starting 60 seconds after cache creation
  starts over. A manual preview or pending journal also clears this cache.
  Each hit still requires a coordinated read grant, validation, exact path
  bytes, local storage, a non-iCloud file, matching file and generation IDs,
  size and modification date. Missing identifiers force a read. Applying a
  plan still checks fresh file bytes.
- With no pending plan and an installed baseline equal to the latest revision,
  the engine can reuse one validated snapshot manifest. Indexing another
  snapshot clears it. The eligibility limit is 4 MiB of encoded JSON. Decoded
  memory can be larger. Manual previews and restores load the stored manifest.
- The polling Keychain lookup runs on a worker. The main actor checks the
  connection generation and vault identity before publishing the result.
  Opening a note and synchronous save paths remain separate work under #121.
- After a move, removal or sync install, a structural scan still reads files
  and resolves links against the new namespace. Unchanged Markdown reuses
  parsed links, tags and task states after comparing the full UTF-8 bytes.
- Live Markdown uses a Yrs writer per editing session. If its previous clock
  is missing or different, the writer starts a new identity. The Rust regression
  verifies two identities after 500 consecutive inserts (seed and writer),
  then merges a rollback branch and a second writer. Independent sessions and
  standalone edits can still add identities. This does not compact old history.

### Mac measurements

A temporary instrumented debug build of the vault sync probe compared
`63eda91` and Phase 8C on a loopback Cairn server. Each run synced 100
four-byte Markdown files and an 8 MiB attachment, then made eight automatic
previews on one client. The changed previews did not publish. The final
preview reset the note and replaced the attachment. Counts below cover
local file body reads, excluding metadata and encrypted archive records.

| Preview | Before | Phase 8C | Before elapsed | Phase 8C elapsed |
| --- | ---: | ---: | ---: | ---: |
| Cold | 8,389,008 B | 8,389,008 B | 243 ms | 195 ms |
| Idle, median of five | 8,389,008 B | 0 B | 228 ms | 163 ms |
| Same-size note edit | 8,389,008 B | 4 B | 487 ms | 150 ms |
| Attachment and note reset | 8,389,008 B | 8,388,612 B | 577 ms | 166 ms |

Both runs transferred zero HTTP body bytes during previews. Requests and
headers still went over the network. Peak process RSS from `/usr/bin/time -l`
was 60.7 MiB before and 59.7 MiB after. Combined user and system CPU time
was 0.85 s before and 0.98 s after. Concurrent builds affected scheduling.
These single runs demonstrate read avoidance, not a reliable speedup or
energy saving. The client still hashes local bytes and reads collaborative
replicas. Large shares can exceed the cache and still need a full working set.

### Verification and limits

Run `scripts/private-sync.sh` for same-size attachment edits with restored
timestamps, baseline advancement and second-client verification.
`scripts/roundtrip.sh <simulator-UDID>` covers paired Apple clients.
The native cache test verifies replacement, in-place writes and deletion.
Physical-device energy, memory pressure, file-provider behavior and
background scheduling remain release checks. Polling intervals are unchanged.

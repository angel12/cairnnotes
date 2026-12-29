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

The first measurement uses the existing 5,000-note Mac fixture. Each note links
to the next one in a ring. The fixture spans 40 folders. The benchmark builds
the index once and takes five samples, each on a fresh value copy of that index.
Each sample searches for a word in every note, adds a new image in an existing
folder and adds a uniquely named note linking to an existing note. The update
timings exclude reading and writing the files, image conversion and UI rendering.

Apple M4, macOS 27.2.1, Debug, baseline `fc78644`. Times are medians in
milliseconds except for the single index build. These are local observations,
not performance thresholds.

| Operation | Baseline | Selective link updates |
| --- | ---: | ---: |
| Build index from disk | 4,009 | 4,007 |
| Search for `moraine` | 9.99 | 10.36 |
| Add unreferenced PNG to index | 189.29 | 0.036 |
| Add uniquely named note to index | 207.84 | 19.12 |

To repeat on a prepared checkout, run the following from the repository root.
The normal suite keeps the correctness checks enabled without the timing loop.

```sh
TEST_RUNNER_CAIRN_INDEX_BENCHMARK=1 xcodebuild -project Cairn.xcodeproj \
  -configuration Debug -scheme CairnMac -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath build/mac -only-testing:MacTests/IndexUpdateTests/testLargeVaultSearchAndUpdates test
```

Look for the `8B` lines. To compare with the baseline, use the same timing
block in that revision's large-vault test.

The index stores source paths by the filename each link mentions, including
missing and ambiguous targets. Adding a file now revisits only sources that
could resolve to that name. Creating a note still rebuilds the sidebar tree.
The reverse index costs additional memory, and a popular filename can still
affect many notes. Next measure peak memory, repeated saves, heavily linked
names, search and cold and warm opens at 1k, 10k and 50k notes on Mac and mobile.

//! Consistent backups that can be taken while the server runs, plus verification.
//!
//! `VACUUM INTO` copies one read transaction, so the copy is consistent even under
//! concurrent writes. A manifest records a hash chain over every stored operation;
//! verification recomputes it from the copy and checks the live database still
//! holds the same prefix, which proves the copy contains what it claims.
use crate::admin::{file_stamp, has_table, now, open_read_only};
use anyhow::{Context, Result, bail, ensure};
use rusqlite::Connection;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::BTreeMap,
    fs::{self, File, OpenOptions},
    io::{self, Write},
    os::unix::fs::{DirBuilderExt, OpenOptionsExt},
    path::{Path, PathBuf},
};

/// Manifest format identifier; bump on incompatible changes.
const FORMAT: &str = "cairn-backup/1";

/// The snapshot log of one share in a backup.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct LogSummary {
    pub ops: i64,
    pub first: i64,
    pub head: i64,
    /// SHA-256 chain over (sequence, ID, SHA-256 of envelope) in order.
    pub chain: String,
}

/// One live room in a backup.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RoomSummary {
    pub head: i64,
    pub chain: String,
}

/// What a backup contains, recomputable from the copy itself.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Summary {
    pub shares: BTreeMap<String, LogSummary>,
    /// Keyed by `share/room`.
    pub rooms: BTreeMap<String, RoomSummary>,
    pub members: i64,
}

/// A copied file and its digest.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct FileDigest {
    pub file: String,
    pub bytes: u64,
    pub sha256: String,
}

/// The `.json` file stored beside every backup.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Manifest {
    pub format: String,
    pub created_at: i64,
    pub source: String,
    pub database: FileDigest,
    pub grants: Option<FileDigest>,
    pub summary: Summary,
}

/// Creates a backup of `db` (and `grants`) in `out`, verifies it and returns its path.
///
/// The directory is created with mode 0700 and every file with mode 0600. Existing
/// files are never overwritten.
///
/// # Errors
/// Fails, leaving any partial files clearly unverified (no manifest), if copying,
/// integrity checks or the comparison with the live database fail.
pub fn create(db: &Path, grants: Option<&Path>, out: &Path) -> Result<PathBuf> {
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(out)
        .with_context(|| format!("creating {}", out.display()))?;
    let created_at = now();
    // VACUUM INTO accepts an empty file; creating it first fixes its permissions.
    let (stem, target) = (0..100)
        .find_map(|attempt| {
            let stem = match attempt {
                0 => format!("cairn-{}", file_stamp(created_at)),
                n => format!("cairn-{}-{n}", file_stamp(created_at)),
            };
            let target = out.join(format!("{stem}.sqlite"));
            new_private_file(&target).ok().map(|_| (stem, target))
        })
        .with_context(|| format!("cannot create a new backup file in {}", out.display()))?;
    let source = open_read_only(db)?;
    source
        .execute(
            "VACUUM INTO ?1",
            [target.to_str().context("backup path is not UTF-8")?],
        )
        .context("copying the database")?;
    File::open(&target)?.sync_all()?;
    let copy = open_read_only(&target)?;
    check_integrity(&copy)?;
    let summary = summarize(&copy)?;
    drop(copy);
    contained_in(&source, &summary).context("comparing the backup with the live database")?;
    let grants = grants
        .map(|path| -> Result<FileDigest> {
            let bytes = fs::read(path).with_context(|| format!("reading {}", path.display()))?;
            crate::parse_grants(&bytes)
                .map_err(|err| anyhow::anyhow!("{err}"))
                .with_context(|| format!("validating {}", path.display()))?;
            let name = format!("{stem}.grants.json");
            write_private(&out.join(&name), &bytes)?;
            Ok(FileDigest {
                file: name,
                bytes: bytes.len() as u64,
                sha256: hex(&Sha256::digest(&bytes)),
            })
        })
        .transpose()?;
    let manifest = Manifest {
        format: FORMAT.to_owned(),
        created_at,
        source: db.display().to_string(),
        database: digest_file(&target)?,
        grants,
        summary,
    };
    write_private(
        &manifest_path(&target),
        &serde_json::to_vec_pretty(&manifest)?,
    )?;
    File::open(out)?.sync_all()?;
    verify(&target)?;
    Ok(target)
}

/// Checks a backup's file digests, SQLite integrity and contents against its manifest.
///
/// # Errors
/// Fails on any mismatch or a missing manifest.
pub fn verify(file: &Path) -> Result<Manifest> {
    let manifest_file = manifest_path(file);
    let manifest: Manifest = serde_json::from_slice(
        &fs::read(&manifest_file)
            .with_context(|| format!("reading manifest {}", manifest_file.display()))?,
    )
    .context("parsing manifest")?;
    ensure!(
        manifest.format == FORMAT,
        "unsupported backup format {}",
        manifest.format
    );
    let actual = digest_file(file)?;
    ensure!(
        actual.sha256 == manifest.database.sha256 && actual.bytes == manifest.database.bytes,
        "database file does not match its manifest"
    );
    if let Some(grants) = &manifest.grants {
        let path = file.with_file_name(&grants.file);
        ensure!(
            digest_file(&path)?.sha256 == grants.sha256,
            "grants copy does not match its manifest"
        );
    }
    let copy = open_read_only(file)?;
    check_integrity(&copy)?;
    ensure!(
        summarize(&copy)? == manifest.summary,
        "backup contents do not match its manifest"
    );
    Ok(manifest)
}

/// Recomputes the content summary of a database.
///
/// # Errors
/// Returns SQLite errors.
pub fn summarize(db: &Connection) -> Result<Summary> {
    let tx = db.unchecked_transaction()?;
    let mut summary = Summary::default();
    {
        let mut stmt = tx.prepare("SELECT share,seq,id,envelope FROM ops ORDER BY share,seq")?;
        let mut rows = stmt.query([])?;
        let mut current: Option<(String, LogSummary, Sha256)> = None;
        while let Some(row) = rows.next()? {
            let share: String = row.get(0)?;
            let seq: i64 = row.get(1)?;
            if current.as_ref().is_none_or(|(s, ..)| *s != share) {
                if let Some((s, log, hasher)) = current.take() {
                    summary.shares.insert(s, finish_log(log, hasher));
                }
                current = Some((
                    share.clone(),
                    LogSummary {
                        ops: 0,
                        first: seq,
                        head: 0,
                        chain: String::new(),
                    },
                    Sha256::new(),
                ));
            }
            let (_, log, hasher) = current.as_mut().expect("set above");
            log.ops += 1;
            log.head = seq;
            chain_op(
                hasher,
                seq,
                &row.get::<_, String>(2)?,
                row.get_ref(3)?.as_blob()?,
            );
        }
        if let Some((s, log, hasher)) = current {
            summary.shares.insert(s, finish_log(log, hasher));
        }
    }
    if has_table(&tx, "live_ops_v1")? {
        let mut stmt =
            tx.prepare("SELECT share,room,seq,id,data FROM live_ops_v1 ORDER BY share,room,seq")?;
        let mut rows = stmt.query([])?;
        let mut current: Option<(String, i64, Sha256)> = None;
        while let Some(row) = rows.next()? {
            let key = format!("{}/{}", row.get::<_, String>(0)?, row.get::<_, String>(1)?);
            let seq: i64 = row.get(2)?;
            if current.as_ref().is_none_or(|(k, ..)| *k != key) {
                if let Some((k, head, hasher)) = current.take() {
                    summary.rooms.insert(k, finish_room(head, hasher));
                }
                current = Some((key, 0, Sha256::new()));
            }
            let (_, head, hasher) = current.as_mut().expect("set above");
            *head = seq;
            chain_op(
                hasher,
                seq,
                &row.get::<_, String>(3)?,
                row.get_ref(4)?.as_blob()?,
            );
        }
        if let Some((k, head, hasher)) = current {
            summary.rooms.insert(k, finish_room(head, hasher));
        }
    }
    if has_table(&tx, "members_v1")? {
        summary.members = tx.query_row("SELECT COUNT(*) FROM members_v1", [], |r| r.get(0))?;
    }
    tx.finish()?;
    Ok(summary)
}

/// Proves that `source` still holds every operation and live-room prefix in `summary`.
///
/// Operations are append-only, so a matching prefix chain means the backup holds
/// exactly what the live database held when the copy was taken.
///
/// # Errors
/// Fails if any share or room differs.
pub fn contained_in(source: &Connection, summary: &Summary) -> Result<()> {
    let tx = source.unchecked_transaction()?;
    for (share, log) in &summary.shares {
        let mut stmt = tx.prepare_cached(
            "SELECT seq,id,envelope FROM ops WHERE share=?1 AND seq<=?2 ORDER BY seq",
        )?;
        let mut rows = stmt.query(rusqlite::params![share, log.head])?;
        let mut hasher = Sha256::new();
        let mut count = 0;
        let mut first = None;
        while let Some(row) = rows.next()? {
            let seq: i64 = row.get(0)?;
            first.get_or_insert(seq);
            count += 1;
            chain_op(
                &mut hasher,
                seq,
                &row.get::<_, String>(1)?,
                row.get_ref(2)?.as_blob()?,
            );
        }
        let live = finish_log(
            LogSummary {
                ops: count,
                first: first.unwrap_or(0),
                head: log.head,
                chain: String::new(),
            },
            hasher,
        );
        if live != *log {
            bail!("share {share} differs between the backup and the live database");
        }
    }
    for (key, room) in &summary.rooms {
        let (share, name) = key.split_once('/').context("malformed room key")?;
        let mut stmt = tx.prepare_cached(
            "SELECT seq,id,data FROM live_ops_v1 WHERE share=?1 AND room=?2 AND seq<=?3 ORDER BY seq",
        )?;
        let mut rows = stmt.query(rusqlite::params![share, name, room.head])?;
        let mut hasher = Sha256::new();
        while let Some(row) = rows.next()? {
            chain_op(
                &mut hasher,
                row.get(0)?,
                &row.get::<_, String>(1)?,
                row.get_ref(2)?.as_blob()?,
            );
        }
        if finish_room(room.head, hasher) != *room {
            bail!("live room {key} differs between the backup and the live database");
        }
    }
    tx.finish()?;
    Ok(())
}

/// SHA-256 over one room's operations, as used in summaries and retention fingerprints.
///
/// # Errors
/// Returns SQLite errors.
pub fn room_summary(db: &Connection, share: &str, room: &str) -> rusqlite::Result<RoomSummary> {
    let mut stmt = db.prepare_cached(
        "SELECT seq,id,data FROM live_ops_v1 WHERE share=?1 AND room=?2 ORDER BY seq",
    )?;
    let mut rows = stmt.query(rusqlite::params![share, room])?;
    let mut hasher = Sha256::new();
    let mut head = 0;
    while let Some(row) = rows.next()? {
        head = row.get(0)?;
        chain_op(
            &mut hasher,
            head,
            &row.get::<_, String>(1)?,
            row.get_ref(2)?.as_blob()?,
        );
    }
    Ok(finish_room(head, hasher))
}

fn chain_op(hasher: &mut Sha256, seq: i64, id: &str, data: &[u8]) {
    hasher.update(seq.to_be_bytes());
    hasher.update((id.len() as u64).to_be_bytes());
    hasher.update(id.as_bytes());
    hasher.update(Sha256::digest(data));
}

fn finish_log(mut log: LogSummary, hasher: Sha256) -> LogSummary {
    log.chain = hex(&hasher.finalize());
    log
}

fn finish_room(head: i64, hasher: Sha256) -> RoomSummary {
    RoomSummary {
        head,
        chain: hex(&hasher.finalize()),
    }
}

fn check_integrity(db: &Connection) -> Result<()> {
    let result: String = db.query_row("PRAGMA integrity_check", [], |r| r.get(0))?;
    ensure!(result == "ok", "SQLite integrity check failed: {result}");
    Ok(())
}

/// Lowercase hex encoding.
pub fn hex(bytes: &[u8]) -> String {
    use std::fmt::Write as _;
    bytes
        .iter()
        .fold(String::with_capacity(bytes.len() * 2), |mut out, b| {
            write!(out, "{b:02x}").expect("writing to a String cannot fail");
            out
        })
}

fn manifest_path(file: &Path) -> PathBuf {
    let mut name = file.as_os_str().to_owned();
    name.push(".json");
    PathBuf::from(name)
}

fn digest_file(path: &Path) -> Result<FileDigest> {
    let mut file = File::open(path).with_context(|| format!("reading {}", path.display()))?;
    let mut hasher = Sha256::new();
    let bytes = io::copy(&mut file, &mut hasher)?;
    Ok(FileDigest {
        file: path
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_default(),
        bytes,
        sha256: hex(&hasher.finalize()),
    })
}

fn new_private_file(path: &Path) -> Result<File> {
    OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(path)
        .with_context(|| format!("creating {} (it must not exist)", path.display()))
}

fn write_private(path: &Path, bytes: &[u8]) -> Result<()> {
    let mut file = new_private_file(path)?;
    file.write_all(bytes)?;
    file.sync_all()?;
    Ok(())
}

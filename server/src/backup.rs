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
    io::{self, BufRead, Write},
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
/// Fails if copying, integrity checks or the comparison with the live database fail.
/// Every file this attempt created is removed again, so failures leave no orphans.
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
    let mut created = vec![target.clone()];
    let attempt = Attempt {
        db,
        grants,
        out,
        stem: &stem,
        target: &target,
        created_at,
    };
    let result = attempt.run(&mut created);
    if result.is_err() {
        for file in created.iter().rev() {
            let _ = fs::remove_file(file);
        }
    }
    result.map(|()| target)
}

/// Creates a backup like [`create`] and pins it, so [`prune`] never removes it.
///
/// Retention and purges take their mandatory backup this way: it may be the only
/// copy of the data they delete, so only an operator decides when it goes.
///
/// # Errors
/// As [`create`], or if the pin file cannot be written.
pub fn create_pinned(
    db: &Path,
    grants: Option<&Path>,
    out: &Path,
    reason: &str,
) -> Result<PathBuf> {
    let target = create(db, grants, out)?;
    write_private(&pin_path(&target), format!("{reason}\n").as_bytes())
        .context("pinning the backup")?;
    File::open(out)?.sync_all()?;
    Ok(target)
}

/// One backup attempt into a database file that [`create`] has just reserved.
struct Attempt<'a> {
    db: &'a Path,
    grants: Option<&'a Path>,
    out: &'a Path,
    stem: &'a str,
    target: &'a Path,
    created_at: i64,
}

impl Attempt<'_> {
    /// Copies, checks and records the backup, adding each new file to `created`.
    fn run(&self, created: &mut Vec<PathBuf>) -> Result<()> {
        let source = open_read_only(self.db)?;
        source
            .execute(
                "VACUUM INTO ?1",
                [self.target.to_str().context("backup path is not UTF-8")?],
            )
            .context("copying the database")?;
        File::open(self.target)?.sync_all()?;
        let copy = open_read_only(self.target)?;
        check_integrity(&copy)?;
        let summary = summarize(&copy)?;
        drop(copy);
        contained_in(&source, &summary).context("comparing the backup with the live database")?;
        let grants = self
            .grants
            .map(|path| -> Result<FileDigest> {
                let bytes =
                    fs::read(path).with_context(|| format!("reading {}", path.display()))?;
                crate::parse_grants(&bytes)
                    .map_err(|err| anyhow::anyhow!("{err}"))
                    .with_context(|| format!("validating {}", path.display()))?;
                let name = format!("{}.grants.json", self.stem);
                write_new(&self.out.join(&name), &bytes, created)?;
                Ok(FileDigest {
                    file: name,
                    bytes: bytes.len() as u64,
                    sha256: hex(&Sha256::digest(&bytes)),
                })
            })
            .transpose()?;
        let manifest = Manifest {
            format: FORMAT.to_owned(),
            created_at: self.created_at,
            source: self.db.display().to_string(),
            database: digest_file(self.target)?,
            grants,
            summary,
        };
        write_new(
            &manifest_path(self.target),
            &serde_json::to_vec_pretty(&manifest)?,
            created,
        )?;
        File::open(self.out)?.sync_all()?;
        verify(self.target)?;
        Ok(())
    }
}

/// What [`prune`] removed, or would remove in a dry run.
#[derive(Debug, Default)]
pub struct Pruned {
    /// Older backups whose operations and live rooms the newest verified backup also holds.
    pub removed: Vec<PathBuf>,
    /// Older backups kept, with the reason: pinned, or holding data the newest backup
    /// lacks (for example history that retention removed since).
    pub kept: Vec<(PathBuf, &'static str)>,
    /// Database copies without a manifest, left by an interrupted backup.
    pub orphans: Vec<PathBuf>,
}

/// The console keeps this many newest backups when `CAIRN_WEB_BACKUP_KEEP` is unset.
pub const DEFAULT_KEEP: usize = 14;

/// Database copies without a manifest count as leftovers only after this long, so a
/// backup that another process is still writing is never touched.
const ORPHAN_AGE: std::time::Duration = std::time::Duration::from_secs(24 * 3600);

/// Removes old backups from `dir`, keeping the `keep` newest verified ones.
///
/// An older backup is removed only if it is not pinned (see [`create_pinned`]) and the
/// newest backup, verified first, still holds every snapshot-log and live-room operation
/// the older one recorded. A backup taken before retention or a purge removed data
/// therefore stays until an operator deletes it. Copies without a manifest that are
/// older than a day are leftovers of interrupted backups and are removed. Other files,
/// and backups whose manifest cannot be read, are never touched.
///
/// # Errors
/// Fails, removing nothing, if `keep` is 0 or the newest backup does not verify.
pub fn prune(dir: &Path, keep: usize, mode: crate::admin::Mode) -> Result<Pruned> {
    ensure!(keep > 0, "keep at least one backup");
    let mut pruned = Pruned::default();
    if !dir.try_exists()? {
        return Ok(pruned);
    }
    let mut complete = Vec::new();
    for entry in fs::read_dir(dir).with_context(|| format!("reading {}", dir.display()))? {
        let entry = entry?;
        let name = entry.file_name().to_string_lossy().into_owned();
        if !(name.starts_with("cairn-") && name.ends_with(".sqlite"))
            || !entry.file_type()?.is_file()
        {
            continue;
        }
        let path = entry.path();
        match fs::read(manifest_path(&path)) {
            Ok(bytes) => {
                if let Ok(manifest) = serde_json::from_slice::<Manifest>(&bytes)
                    && manifest.format == FORMAT
                {
                    complete.push(((manifest.created_at, attempt(&name)), path, manifest));
                }
            }
            Err(err) if err.kind() == io::ErrorKind::NotFound => {
                let age = entry.metadata()?.modified()?.elapsed().unwrap_or_default();
                if age >= ORPHAN_AGE {
                    pruned.orphans.push(path);
                }
            }
            Err(err) => return Err(err).context("reading a backup manifest"),
        }
    }
    // Newest first; backups taken in the same second are numbered in order.
    complete.sort_by_key(|a| std::cmp::Reverse(a.0));
    let mut doomed = Vec::new();
    if complete.len() > keep {
        let newest = &complete[0].1;
        verify(newest).with_context(|| {
            format!(
                "the newest backup {} does not verify; nothing was pruned",
                newest.display()
            )
        })?;
        let reference = open_read_only(newest)?;
        for (_, path, manifest) in &complete[keep..] {
            if pin_path(path).try_exists()? {
                pruned.kept.push((path.clone(), "pinned"));
            } else if contained_in(&reference, &manifest.summary).is_ok() {
                pruned.removed.push(path.clone());
                doomed.push((path, manifest));
            } else {
                pruned
                    .kept
                    .push((path.clone(), "holds data the newest backup lacks"));
            }
        }
    }
    if mode == crate::admin::Mode::Apply {
        for (path, manifest) in doomed {
            // The manifest goes first: an interruption leaves a manifest-less copy,
            // which a later run removes as a leftover.
            fs::remove_file(manifest_path(path))?;
            // Only a plain name beside the backup: a manifest must not be able
            // to point this at another directory.
            if let Some(grants) = &manifest.grants
                && Path::new(&grants.file).file_name() == Some(grants.file.as_ref())
            {
                remove_if_present(&path.with_file_name(&grants.file))?;
            }
            fs::remove_file(path)?;
        }
        for path in &pruned.orphans {
            if let Some(stem) = path
                .file_name()
                .and_then(|n| n.to_str())
                .and_then(|n| n.strip_suffix(".sqlite"))
            {
                remove_if_present(&path.with_file_name(format!("{stem}.grants.json")))?;
            }
            remove_if_present(path)?;
        }
        File::open(dir)?.sync_all()?;
    }
    Ok(pruned)
}

/// The `-N` suffix [`create`] adds to a second backup within the same second.
fn attempt(name: &str) -> u32 {
    name.trim_end_matches(".sqlite")
        .rsplit_once('-')
        .and_then(|(_, n)| n.parse().ok())
        .unwrap_or(0)
}

fn remove_if_present(path: &Path) -> Result<()> {
    match fs::remove_file(path) {
        Err(err) if err.kind() != io::ErrorKind::NotFound => {
            Err(err).with_context(|| format!("removing {}", path.display()))
        }
        _ => Ok(()),
    }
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
/// Snapshot operations are append-only, so a matching prefix chain means the backup
/// holds exactly what the live database held when the copy was taken. A live room can
/// also be compacted: a checkpoint replaces every earlier operation with one complete
/// update at the next sequence. The room's record names that checkpoint, so a room
/// still starting at it counts as held.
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
        if finish_room(room.head, hasher) != *room && !compacted(&tx, share, name, room.head)? {
            bail!("live room {key} differs between the backup and the live database");
        }
    }
    tx.finish()?;
    Ok(())
}

/// Whether a checkpoint has replaced every operation of a room up to `head`.
fn compacted(db: &Connection, share: &str, room: &str, head: i64) -> rusqlite::Result<bool> {
    db.query_row(
        "SELECT EXISTS(SELECT 1 FROM live_rooms_v1 WHERE share=?1 AND room=?2 AND checkpoint>?3
           AND checkpoint=(SELECT MIN(seq) FROM live_ops_v1 WHERE share=?1 AND room=?2))",
        rusqlite::params![share, room, head],
        |r| r.get(0),
    )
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

fn pin_path(file: &Path) -> PathBuf {
    let mut name = file.as_os_str().to_owned();
    name.push(".pin");
    PathBuf::from(name)
}

fn digest_file(path: &Path) -> Result<FileDigest> {
    let file = File::open(path).with_context(|| format!("reading {}", path.display()))?;
    let mut reader = io::BufReader::new(file);
    let mut hasher = Sha256::new();
    let mut bytes = 0;
    loop {
        let chunk = match reader.fill_buf() {
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            result => result?,
        };
        if chunk.is_empty() {
            break;
        }
        hasher.update(chunk);
        let count = chunk.len();
        bytes += count as u64;
        reader.consume(count);
    }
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

/// Like [`write_private`], recording the file in `created` as soon as it exists.
fn write_new(path: &Path, bytes: &[u8], created: &mut Vec<PathBuf>) -> Result<()> {
    let mut file = new_private_file(path)?;
    created.push(path.to_owned());
    file.write_all(bytes)?;
    file.sync_all()?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::admin::Mode;

    #[test]
    fn digest_counts_and_hashes_a_partial_final_buffer() {
        let dir = Scratch::new("digest");
        let path = dir.0.join("sample");
        fs::write(&path, vec![b'a'; 65_537]).unwrap();
        let digest = digest_file(&path).unwrap();
        assert_eq!(digest.bytes, 65_537);
        assert_eq!(
            digest.sha256,
            "008ffc88d3c96a9f307524eb361e47c5222a887fc45fa0c1fb8d429c5c23b430"
        );
    }

    struct Scratch(PathBuf);

    impl Scratch {
        fn new(name: &str) -> Self {
            let dir = std::env::temp_dir()
                .join(format!("cairn-backup-test-{name}-{}", std::process::id()));
            let _ = fs::remove_dir_all(&dir);
            fs::create_dir_all(&dir).unwrap();
            Self(dir)
        }
    }

    impl Drop for Scratch {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn database(path: &Path) -> Connection {
        let db = Connection::open(path).unwrap();
        crate::initialize(&db).unwrap();
        db
    }

    const SHARE: &str = "0123456789abcdef0123456789abcdef";

    fn append(db: &Connection, seq: i64) {
        db.execute(
            "INSERT INTO ops(share,id,seq,envelope) VALUES(?1,?2,?3,randomblob(32))",
            rusqlite::params![
                "0123456789abcdef0123456789abcdef",
                format!("{seq:032x}"),
                seq
            ],
        )
        .unwrap();
    }

    fn backups(dir: &Path) -> Vec<String> {
        let mut names: Vec<_> = fs::read_dir(dir)
            .unwrap()
            .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
            .collect();
        names.sort();
        names
    }

    #[test]
    fn failed_backup_leaves_no_files() {
        let scratch = Scratch::new("failed");
        let db_path = scratch.0.join("log.sqlite");
        let db = database(&db_path);
        append(&db, 1);
        let grants = scratch.0.join("grants.json");
        fs::write(&grants, b"not json").unwrap();
        let out = scratch.0.join("backups");
        assert!(create(&db_path, Some(&grants), &out).is_err());
        assert!(backups(&out).is_empty(), "left {:?}", backups(&out));
    }

    #[test]
    fn prune_keeps_newest_pinned_and_unique_backups() {
        let scratch = Scratch::new("prune");
        let db_path = scratch.0.join("log.sqlite");
        let out = scratch.0.join("backups");
        let db = database(&db_path);
        append(&db, 1);
        append(&db, 2);
        // Taken before history is removed: holds operations no later backup holds.
        let before_retention = create(&db_path, None, &out).unwrap();
        let pinned = create_pinned(&db_path, None, &out, "retention apply test").unwrap();
        db.execute("DELETE FROM ops WHERE seq=1", []).unwrap();
        let mut redundant = Vec::new();
        for seq in 3..6 {
            append(&db, seq);
            redundant.push(create(&db_path, None, &out).unwrap());
        }
        let newest = redundant.pop().unwrap();
        // prune lists newest first.
        redundant.reverse();

        let dry = prune(&out, 1, Mode::DryRun).unwrap();
        assert_eq!(dry.removed, redundant);
        assert!(
            redundant.iter().all(|p| p.exists()),
            "a dry run removes nothing"
        );

        let applied = prune(&out, 1, Mode::Apply).unwrap();
        assert_eq!(applied.removed, redundant);
        assert!(
            redundant
                .iter()
                .all(|p| !p.exists() && !manifest_path(p).exists())
        );
        let kept: Vec<_> = applied.kept.iter().map(|(p, r)| (p.clone(), *r)).collect();
        assert!(kept.contains(&(pinned.clone(), "pinned")));
        assert!(kept.contains(&(
            before_retention.clone(),
            "holds data the newest backup lacks"
        )));
        for path in [&newest, &pinned, &before_retention] {
            verify(path).unwrap();
        }
        assert!(prune(&out, 0, Mode::Apply).is_err());
    }

    fn append_live(db: &Connection, seq: i64) {
        db.execute(
            "INSERT INTO live_ops_v1(share,room,seq,id,data) VALUES(?1,?2,?3,?4,randomblob(32))",
            rusqlite::params![
                "0123456789abcdef0123456789abcdef",
                "ab".repeat(32),
                seq,
                format!("{seq:032x}")
            ],
        )
        .unwrap();
    }

    #[test]
    fn prune_removes_backups_from_before_a_live_room_was_compacted() {
        let scratch = Scratch::new("compacted");
        let db_path = scratch.0.join("log.sqlite");
        let out = scratch.0.join("backups");
        let db = database(&db_path);
        (1..=3).for_each(|seq| append_live(&db, seq));
        let old = create(&db_path, None, &out).unwrap();
        // A checkpoint replaces every earlier operation in one transaction.
        db.execute("DELETE FROM live_ops_v1", []).unwrap();
        append_live(&db, 4);
        crate::storage::room_compacted(&db, SHARE, &"ab".repeat(32), 4).unwrap();
        create(&db_path, None, &out).unwrap();
        assert_eq!(prune(&out, 1, Mode::DryRun).unwrap().removed, [old]);
    }

    #[test]
    fn prune_keeps_backups_of_removed_or_damaged_live_rooms() {
        // In the last case later operations survive, as they do after a compaction.
        for (name, loss, later) in [
            ("room-removed", "seq<=3", false),
            ("room-damaged", "seq=1", false),
            ("room-prefix-lost", "seq<=3", true),
        ] {
            let scratch = Scratch::new(name);
            let db_path = scratch.0.join("log.sqlite");
            let out = scratch.0.join("backups");
            let db = database(&db_path);
            (1..=3).for_each(|seq| append_live(&db, seq));
            let old = create(&db_path, None, &out).unwrap();
            if later {
                append_live(&db, 4);
            }
            db.execute(&format!("DELETE FROM live_ops_v1 WHERE {loss}"), [])
                .unwrap();
            create(&db_path, None, &out).unwrap();
            let pruned = prune(&out, 1, Mode::DryRun).unwrap();
            assert!(pruned.removed.is_empty(), "{name}");
            assert_eq!(pruned.kept[0].0, old);
        }
    }

    #[test]
    fn a_long_read_such_as_a_backup_does_not_block_writes() {
        let scratch = Scratch::new("wal");
        let db_path = scratch.0.join("log.sqlite");
        let db = crate::open_database(&db_path).unwrap();
        append(&db, 1);
        let reader = open_read_only(&db_path).unwrap();
        let tx = reader.unchecked_transaction().unwrap();
        let count = || -> i64 {
            tx.query_row("SELECT count(*) FROM ops", [], |r| r.get(0))
                .unwrap()
        };
        assert_eq!(count(), 1);
        db.busy_timeout(std::time::Duration::ZERO).unwrap();
        append(&db, 2);
        assert_eq!(count(), 1, "the reader keeps its snapshot");
        assert!(!crate::fold_wal(&db).unwrap(), "a reader holds the log");
        tx.finish().unwrap();
        // Operations still in the write-ahead log are part of the backup, and the
        // copy stands alone: it can be verified on read-only media.
        let backup = create(&db_path, None, &scratch.0.join("backups")).unwrap();
        let manifest = verify(&backup).unwrap();
        assert_eq!(manifest.summary.shares.values().next().unwrap().head, 2);
        assert_eq!(fs::read(&backup).unwrap()[18..20], [1, 1]);
        assert_eq!(backups(&scratch.0.join("backups")).len(), 2);
    }

    #[test]
    fn prune_refuses_when_the_newest_backup_is_damaged() {
        let scratch = Scratch::new("damaged");
        let db_path = scratch.0.join("log.sqlite");
        let out = scratch.0.join("backups");
        let db = database(&db_path);
        append(&db, 1);
        let old = create(&db_path, None, &out).unwrap();
        append(&db, 2);
        let newest = create(&db_path, None, &out).unwrap();
        let mut bytes = fs::read(&newest).unwrap();
        let last = bytes.len() - 1;
        bytes[last] ^= 0xff;
        fs::write(&newest, bytes).unwrap();
        assert!(prune(&out, 1, Mode::Apply).is_err());
        assert!(old.exists());
    }

    #[test]
    fn prune_removes_old_leftovers_only() {
        let scratch = Scratch::new("orphans");
        let out = scratch.0.join("backups");
        fs::create_dir_all(&out).unwrap();
        let fresh = out.join("cairn-20260101T000000Z.sqlite");
        let stale = out.join("cairn-20250101T000000Z.sqlite");
        let stale_grants = out.join("cairn-20250101T000000Z.grants.json");
        let unrelated = out.join("notes.sqlite");
        for path in [&fresh, &stale, &stale_grants, &unrelated] {
            fs::write(path, b"partial").unwrap();
        }
        let old = std::time::SystemTime::now() - ORPHAN_AGE * 2;
        for path in [&stale, &unrelated] {
            File::options()
                .write(true)
                .open(path)
                .unwrap()
                .set_modified(old)
                .unwrap();
        }
        let pruned = prune(&out, 3, Mode::Apply).unwrap();
        assert_eq!(pruned.orphans, vec![stale.clone()]);
        assert!(fresh.exists() && unrelated.exists());
        assert!(!stale.exists() && !stale_grants.exists());
    }
}

//! Build in a private sibling and publish the whole directory in one filesystem operation.
use super::Archive;
use anyhow::{Context, Result, bail, ensure};
use cairn::link_key;
use rustix::fs::{RenameFlags, renameat_with};
use serde::Serialize;
use std::{
    collections::{HashMap, hash_map},
    fs::{self, DirBuilder, File},
    io::Write,
    os::unix::fs::{DirBuilderExt, MetadataExt as _},
    path::{Path, PathBuf},
};
use tempfile::TempDir;
use uuid::Uuid;
use walkdir::{WalkDir, os::unix::MetadataExt as _};

pub const MARKER: &str = ".cairn-snapshot";

#[derive(Serialize)]
pub struct Report {
    pub status: &'static str,
    pub sequence: usize,
    pub snapshot: Option<Uuid>,
    pub files: usize,
    /// Unix seconds of the last pull that reached the end of server history.
    pub last_pull: Option<u64>,
    /// Newer authenticated snapshot that was skipped because its paths conflict.
    pub rejected: Option<Uuid>,
}

/// Finder and desktop metadata files. Their names are hidden, so the reader never
/// exposes them and no manifest can contain them; a refresh discards them.
/// A `._name` file counts only beside the `name` it describes, as AppleDouble
/// writes it; any other `._` file may be someone's work.
fn os_metadata(path: &Path) -> bool {
    let Some(name) = path.file_name().and_then(|name| name.to_str()) else {
        return false;
    };
    matches!(name, ".DS_Store" | ".localized" | ".directory")
        || name.strip_prefix("._").is_some_and(|owner| {
            !owner.is_empty() && path.with_file_name(owner).symlink_metadata().is_ok()
        })
}

pub fn prepare(root: &Path, share: &str) -> Result<PathBuf> {
    if !root.try_exists()? {
        DirBuilder::new().mode(0o700).create(root)?;
    }
    let metadata = root.symlink_metadata()?;
    ensure!(
        metadata.is_dir() && metadata.mode() & 0o077 == 0,
        "use a dedicated private replica directory (mode 0700)"
    );
    let root = root.canonicalize()?;
    let cache = root.join(".cairn");
    let binding = cache.join(".share");
    if !cache.try_exists()? {
        ensure!(
            root.read_dir()?.next().is_none(),
            "refusing to initialize a nonempty replica directory"
        );
        DirBuilder::new().mode(0o700).create(&cache)?;
    }
    if unbound(&root, &cache, &binding)? {
        bind(&root, &cache, &binding, share)?;
    }
    ensure!(
        cache.symlink_metadata()?.is_dir()
            && binding.symlink_metadata()?.is_file()
            && fs::read_to_string(binding)? == share,
        "replica belongs to another share or is incomplete"
    );
    Ok(root)
}

/// An initialisation interrupted before the share was bound leaves `.cairn`
/// with no records and no (or an empty) `.share`, and nothing else in the root.
/// Such a directory never held another share's data, so binding it is safe.
fn unbound(root: &Path, cache: &Path, binding: &Path) -> Result<bool> {
    if !cache.symlink_metadata()?.is_dir() {
        return Ok(false);
    }
    match binding.symlink_metadata() {
        Ok(metadata) if !(metadata.is_file() && metadata.len() == 0) => return Ok(false),
        Err(error) if error.kind() != std::io::ErrorKind::NotFound => return Err(error.into()),
        _ => (),
    }
    for entry in cache.read_dir()? {
        if !entry?.file_name().to_string_lossy().starts_with('.') {
            return Ok(false);
        }
    }
    for entry in root.read_dir()? {
        if entry?.file_name() != ".cairn" {
            return Ok(false);
        }
    }
    Ok(true)
}

/// Publish the binding with one rename so a crash leaves it absent or complete.
fn bind(root: &Path, cache: &Path, binding: &Path, share: &str) -> Result<()> {
    let mut temp = tempfile::Builder::new()
        .prefix(".share-")
        .tempfile_in(cache)?;
    temp.write_all(share.as_bytes())?;
    temp.as_file().sync_all()?;
    temp.persist(binding)?;
    File::open(cache)?.sync_all()?;
    File::open(root)?.sync_all()?;
    Ok(())
}

fn write_new(path: &Path, bytes: &[u8]) -> Result<()> {
    let mut file = File::create_new(path)?;
    file.write_all(bytes)?;
    file.sync_all()?;
    Ok(())
}

// Check the actual paths and bytes against the previously authenticated snapshot.
// Never follow a link or silently discard an unexpected local file. Names are
// compared by `link_key`, because filesystems may fold case or rewrite Unicode.
fn verify(dir: &Path, archive: &Archive) -> Result<(Uuid, usize)> {
    let marker = dir.join(MARKER);
    ensure!(
        dir.symlink_metadata()?.is_dir() && marker.symlink_metadata()?.is_file(),
        "invalid replica directory"
    );
    let current = Uuid::parse_str(&fs::read_to_string(marker)?)?;
    let mut paths = HashMap::new();
    for item in WalkDir::new(dir).min_depth(1).follow_root_links(false) {
        let item = item?;
        let path = item.path().strip_prefix(dir)?;
        if path == Path::new(MARKER) || (item.file_type().is_file() && os_metadata(item.path())) {
            continue;
        }
        ensure!(
            item.file_type().is_dir()
                || (item.file_type().is_file() && item.metadata()?.nlink() == 1),
            "unexpected replica file type at {}",
            path.display()
        );
        let name = path
            .to_str()
            .with_context(|| format!("unexpected local file {}", path.display()))?;
        match paths.entry(link_key(name)) {
            hash_map::Entry::Vacant(slot) => {
                slot.insert(path.to_owned());
            }
            hash_map::Entry::Occupied(slot) => bail!(
                "unexpected local file {} (collides with {})",
                path.display(),
                slot.get().display()
            ),
        }
    }
    let count = archive.visit(current, |path, bytes| {
        let actual = paths
            .remove(&link_key(path))
            .with_context(|| format!("missing replica file {path}"))?;
        for (end, _) in path.match_indices('/') {
            paths.remove(&link_key(&path[..end]));
        }
        let file = dir.join(actual);
        ensure!(
            file.metadata()?.len() == bytes.len() as u64 && fs::read(file)? == bytes,
            "local bytes changed in {path}"
        );
        Ok(())
    })?;
    if let Some(path) = paths.values().min() {
        bail!("unexpected local file {}", path.display());
    }
    Ok((current, count))
}

pub fn install(root: &Path, archive: &Archive) -> Result<Report> {
    let mut report = Report {
        status: "waiting for first snapshot",
        sequence: archive.sequence(),
        snapshot: archive.head,
        files: 0,
        last_pull: None,
        rejected: archive.rejected.as_ref().map(|(id, _)| *id),
    };
    let current = root.join("Vault");
    let existing = match current.symlink_metadata() {
        Ok(_) => Some(
            verify(&current, archive)
                .context("replica changed locally, preserve it and sync to a fresh directory")?,
        ),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => None,
        Err(error) => return Err(error.into()),
    };
    let Some(head) = archive.head else {
        return Ok(report);
    };
    if let Some((version, count)) = existing
        && version == head
    {
        report.status = "up to date";
        report.files = count;
        return Ok(report);
    }
    let stage = tempfile::Builder::new()
        .prefix(".stage-")
        .tempdir_in(root)?;
    report.files = archive.visit(head, |path, bytes| {
        let target = stage.path().join(path);
        fs::create_dir_all(target.parent().context("missing parent")?)?;
        write_new(&target, bytes)
    })?;
    write_new(&stage.path().join(MARKER), head.to_string().as_bytes())?;
    // Persist every child directory entry before publishing the parent tree.
    for entry in WalkDir::new(stage.path()).contents_first(true) {
        let entry = entry?;
        if entry.file_type().is_dir() {
            File::open(entry.path())?.sync_all()?;
        }
    }
    let lock = File::open(root)?;
    lock.lock()?;
    let flags = if existing.is_some() {
        RenameFlags::EXCHANGE
    } else {
        RenameFlags::NOREPLACE
    };
    let path = swap(&lock, stage, flags)?;
    lock.sync_all()?;
    if existing.is_some() {
        let displaced = verify(&path, archive)
            .with_context(|| format!("concurrent local change preserved at {}", path.display()))?;
        ensure!(
            Some(displaced) == existing,
            "previous copy retained at {}",
            path.display()
        );
        fs::remove_dir_all(path)?;
    }
    report.status = "installed";
    Ok(report)
}

/// Move the staged tree to `Vault`. If the rename fails, dropping the stage
/// removes its plaintext. After an exchange the stage path holds the displaced
/// copy, which is kept until we can rule out edits made during staging.
fn swap(lock: &File, stage: TempDir, flags: RenameFlags) -> Result<PathBuf> {
    renameat_with(
        lock,
        stage.path().file_name().context("stage path")?,
        lock,
        "Vault",
        flags,
    )
    .context("cannot atomically install snapshot, check filesystem support")?;
    Ok(stage.keep())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::{PermissionsExt, symlink};

    #[test]
    fn only_initialize_a_private_empty_directory_and_pin_its_share() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("agent");
        fs::create_dir(&root).unwrap();
        fs::set_permissions(&root, fs::Permissions::from_mode(0o755)).unwrap();
        assert!(prepare(&root, "one").is_err());
        fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
        fs::write(root.join("Personal.md"), b"private").unwrap();
        assert!(prepare(&root, "one").is_err());
        assert!(!root.join(".cairn").exists());
        let clean = temp.path().join("clean");
        prepare(&clean, "one").unwrap();
        prepare(&clean, "one").unwrap();
        assert!(prepare(&clean, "two").is_err());
        let alias = temp.path().join("alias");
        symlink(&clean, &alias).unwrap();
        assert!(prepare(&alias, "one").is_err());
    }

    use crate::sync::archive::fixture::{Writer, archive, share};

    fn replica() -> (tempfile::TempDir, PathBuf) {
        let temp = tempfile::tempdir().unwrap();
        let root = prepare(&temp.path().join("replica"), &share()).unwrap();
        (temp, root)
    }

    fn stages(root: &Path) -> Vec<String> {
        fs::read_dir(root)
            .unwrap()
            .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
            .filter(|name| name.starts_with(".stage-"))
            .collect()
    }

    fn message(result: Result<Report>) -> String {
        format!("{:#}", result.err().expect("install should fail"))
    }

    #[test]
    fn os_metadata_never_blocks_refresh_and_is_not_carried_forward() {
        let (_temp, root) = replica();
        let mut writer = Writer::default();
        let mut archive = archive();
        writer.snapshot(&[("Notes/a.md", b"one"), ("b.md", b"two")]);
        writer.feed(&mut archive);
        assert_eq!(install(&root, &archive).unwrap().status, "installed");
        let vault = root.join("Vault");
        for path in [".DS_Store", "Notes/.DS_Store", "Notes/._a.md"] {
            fs::write(vault.join(path), b"finder").unwrap();
        }
        assert_eq!(install(&root, &archive).unwrap().status, "up to date");
        writer.snapshot(&[("Notes/a.md", b"three")]);
        writer.feed(&mut archive);
        let report = install(&root, &archive).unwrap();
        assert_eq!((report.status, report.files), ("installed", 1));
        assert!(!vault.join(".DS_Store").exists());
        assert!(!vault.join("Notes/.DS_Store").exists());
        assert_eq!(fs::read(vault.join("Notes/a.md")).unwrap(), b"three");
        assert!(stages(&root).is_empty());
    }

    #[test]
    fn local_changes_still_block_refresh_and_name_the_path() {
        let (_temp, root) = replica();
        let mut writer = Writer::default();
        let mut archive = archive();
        writer.snapshot(&[("Notes/a.md", b"one")]);
        writer.feed(&mut archive);
        install(&root, &archive).unwrap();
        let vault = root.join("Vault");
        fs::write(vault.join("Notes/todo.txt"), b"mine").unwrap();
        assert!(message(install(&root, &archive)).contains("Notes/todo.txt"));
        fs::remove_file(vault.join("Notes/todo.txt")).unwrap();
        // Hidden files other than OS metadata may be someone's work.
        fs::write(vault.join(".plan.md"), b"mine").unwrap();
        assert!(message(install(&root, &archive)).contains(".plan.md"));
        fs::remove_file(vault.join(".plan.md")).unwrap();
        // So may a `._` file that sits beside nothing of that name.
        fs::write(vault.join("Notes/._draft.md"), b"mine").unwrap();
        assert!(message(install(&root, &archive)).contains("._draft.md"));
        fs::remove_file(vault.join("Notes/._draft.md")).unwrap();
        let alias = root.join("alias.md");
        fs::hard_link(vault.join("Notes/a.md"), &alias).unwrap();
        assert!(
            message(install(&root, &archive))
                .contains("unexpected replica file type at Notes/a.md")
        );
        fs::remove_file(alias).unwrap();
        fs::write(vault.join("Notes/a.md"), b"edit").unwrap();
        assert!(message(install(&root, &archive)).contains("local bytes changed in Notes/a.md"));
        fs::remove_file(vault.join("Notes/a.md")).unwrap();
        assert!(message(install(&root, &archive)).contains("missing replica file Notes/a.md"));
    }

    #[test]
    fn verify_matches_names_rewritten_by_the_filesystem() {
        let (_temp, root) = replica();
        let mut writer = Writer::default();
        let mut archive = archive();
        writer.snapshot(&[("Journal/Cr\u{e9}te.md", b"one")]);
        writer.feed(&mut archive);
        install(&root, &archive).unwrap();
        // HFS+ stores decomposed names; emulate it on any filesystem.
        let journal = root.join("Vault/Journal");
        fs::remove_file(journal.join("Cr\u{e9}te.md")).unwrap();
        fs::write(journal.join("Cre\u{301}te.md"), b"one").unwrap();
        assert_eq!(install(&root, &archive).unwrap().status, "up to date");
    }

    #[test]
    fn conflicting_snapshot_keeps_the_installed_tree_until_a_usable_one() {
        let (_temp, root) = replica();
        let mut writer = Writer::default();
        let mut archive = archive();
        let good = writer.snapshot(&[("A.md", b"one")]);
        writer.feed(&mut archive);
        install(&root, &archive).unwrap();
        let bad = writer.snapshot(&[("A", b"x"), ("a/b.md", b"y")]);
        writer.feed(&mut archive);
        let report = install(&root, &archive).unwrap();
        assert_eq!(
            (report.status, report.snapshot, report.rejected),
            ("up to date", Some(good), Some(bad))
        );
        writer.snapshot(&[("a/b.md", b"y")]);
        writer.feed(&mut archive);
        let report = install(&root, &archive).unwrap();
        assert_eq!((report.status, report.rejected), ("installed", None));
        assert_eq!(fs::read(root.join("Vault/a/b.md")).unwrap(), b"y");
    }

    #[test]
    fn failed_swap_removes_the_staged_plaintext() {
        let (_temp, root) = replica();
        fs::create_dir(root.join("Vault")).unwrap();
        let stage = tempfile::Builder::new()
            .prefix(".stage-")
            .tempdir_in(&root)
            .unwrap();
        fs::write(stage.path().join("secret.md"), b"plaintext").unwrap();
        let lock = File::open(&root).unwrap();
        assert!(swap(&lock, stage, RenameFlags::NOREPLACE).is_err());
        assert!(stages(&root).is_empty());
    }

    #[test]
    fn interrupted_initialization_resumes() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("replica");
        let half = |root: &Path| {
            DirBuilder::new().mode(0o700).create(root).unwrap();
            DirBuilder::new()
                .mode(0o700)
                .create(root.join(".cairn"))
                .unwrap();
        };
        // Killed after creating .cairn, before or while writing .share.
        half(&root);
        fs::write(root.join(".cairn/.share-x1"), b"").unwrap();
        prepare(&root, "one").unwrap();
        assert_eq!(
            fs::read_to_string(root.join(".cairn/.share")).unwrap(),
            "one"
        );
        assert!(prepare(&root, "two").is_err());
        let empty = temp.path().join("empty");
        half(&empty);
        fs::write(empty.join(".cairn/.share"), b"").unwrap();
        prepare(&empty, "one").unwrap();
        // Records or other files mean this is not a fresh initialization.
        let records = temp.path().join("records");
        half(&records);
        fs::write(records.join(".cairn/000000000001-x"), b"").unwrap();
        assert!(prepare(&records, "one").is_err());
        let files = temp.path().join("files");
        half(&files);
        fs::write(files.join("Personal.md"), b"").unwrap();
        assert!(prepare(&files, "one").is_err());
        assert!(!files.join(".cairn/.share").exists());
    }
}

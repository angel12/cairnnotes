//! Build in a private sibling and publish the whole directory in one filesystem operation.
use super::Archive;
use anyhow::{Context, Result, ensure};
use rustix::fs::{RenameFlags, renameat_with};
use serde::Serialize;
use std::{
    collections::HashSet,
    fs::{self, DirBuilder, File},
    io::Write,
    os::unix::fs::{DirBuilderExt, MetadataExt},
    path::{Path, PathBuf},
};
use uuid::Uuid;
use walkdir::WalkDir;

const MARKER: &str = ".cairn-snapshot";

#[derive(Serialize)]
pub struct Report {
    pub status: &'static str,
    pub sequence: usize,
    pub snapshot: Option<Uuid>,
    pub files: usize,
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
        write_new(&binding, share.as_bytes())?;
    }
    ensure!(
        cache.symlink_metadata()?.is_dir()
            && binding.symlink_metadata()?.is_file()
            && fs::read_to_string(binding)? == share,
        "replica belongs to another share or is incomplete"
    );
    Ok(root)
}

fn write_new(path: &Path, bytes: &[u8]) -> Result<()> {
    let mut file = File::create_new(path)?;
    file.write_all(bytes)?;
    file.sync_all()?;
    Ok(())
}

// Check the actual paths and bytes against the previously authenticated snapshot.
// Never follow a link or silently discard an unexpected local file.
fn verify(dir: &Path, archive: &Archive) -> Result<(Uuid, usize)> {
    let marker = dir.join(MARKER);
    ensure!(
        dir.symlink_metadata()?.is_dir() && marker.symlink_metadata()?.is_file(),
        "invalid replica directory"
    );
    let current = Uuid::parse_str(&fs::read_to_string(marker)?)?;
    let mut paths = HashSet::new();
    for item in WalkDir::new(dir).min_depth(1).follow_root_links(false) {
        let item = item?;
        let path = item.path().strip_prefix(dir)?;
        if path == Path::new(MARKER) {
            continue;
        }
        ensure!(
            item.file_type().is_dir()
                || (item.file_type().is_file() && item.metadata()?.nlink() == 1),
            "unexpected replica file type"
        );
        paths.insert(path.to_owned());
    }
    let count = archive.visit(current, |path, bytes| {
        let relative = Path::new(path);
        ensure!(paths.remove(relative), "missing replica file");
        for parent in relative.ancestors().skip(1) {
            paths.remove(parent);
        }
        let file = dir.join(relative);
        ensure!(
            file.metadata()?.len() == bytes.len() as u64 && fs::read(file)? == bytes,
            "local bytes changed"
        );
        Ok(())
    })?;
    ensure!(paths.is_empty(), "unexpected local files");
    Ok((current, count))
}

pub fn install(root: &Path, archive: &Archive) -> Result<Report> {
    let mut report = Report {
        status: "waiting for first snapshot",
        sequence: archive.sequence(),
        snapshot: archive.head,
        files: 0,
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
    // Keep the displaced copy until we can rule out edits made during staging.
    let path = stage.keep();
    renameat_with(
        &lock,
        path.file_name().context("stage path")?,
        &lock,
        "Vault",
        flags,
    )
    .context("cannot atomically install snapshot, check filesystem support")?;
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
}

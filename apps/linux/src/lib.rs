//! Linux vault session for Cairn Notes.
//!
//! Scanning, link resolution, search metadata and three-way Markdown merge come
//! from the shared [`cairn`] crate. This module only opens a folder and reads
//! or replaces Markdown bytes. It does not reimplement vault parsing, and it
//! does not sync.

use cairn::{Failure, ScanReport};
use rustix::fs::{self as posix, FlockOperation, Mode, OFlags};
use std::fs::{self, File};
use std::io::{self, Read, Write};
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

/// Notes larger than this are refused and left untouched.
pub const MAX_NOTE_BYTES: u64 = 16 * 1024 * 1024;

const DIRECTORY: OFlags = OFlags::RDONLY
    .union(OFlags::DIRECTORY)
    .union(OFlags::NOFOLLOW)
    .union(OFlags::CLOEXEC);
const READ_FILE: OFlags = OFlags::RDONLY
    .union(OFlags::NOFOLLOW)
    .union(OFlags::NONBLOCK)
    .union(OFlags::CLOEXEC);
const NEW_FILE: OFlags = OFlags::WRONLY
    .union(OFlags::CREATE)
    .union(OFlags::EXCL)
    .union(OFlags::NOFOLLOW)
    .union(OFlags::CLOEXEC);

/// A folder the user chose to open. Paths stay inside it, and symbolic links
/// are not followed.
#[derive(Debug)]
pub struct Vault {
    root: PathBuf,
}

/// Markdown paths from [`cairn::scan_report`], plus warnings for entries the
/// scan could not read. Hidden folders are already omitted by the core.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NoteList {
    pub paths: Vec<String>,
    pub warnings: Vec<String>,
}

/// One UTF-8 note. `original` is the bytes last read from disk. `text` is the
/// editor buffer. A save writes `text` only when those bytes differ, and only
/// when the file still matches `original`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OpenNote {
    pub path: String,
    pub original: Vec<u8>,
    pub text: String,
}

impl OpenNote {
    /// True when the buffer differs from the bytes last read.
    pub fn dirty(&self) -> bool {
        self.text.as_bytes() != self.original.as_slice()
    }

    /// Whether the shared core sees an open task in the buffer.
    pub fn has_open_tasks(&self) -> bool {
        cairn::index_note(&self.text).has_open_tasks
    }
}

/// A link the core parsed, and the note it resolved to, if any.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ResolvedLink {
    pub target: String,
    pub note: Option<String>,
    pub wiki: bool,
    pub embed: bool,
}

/// Result of comparing an open buffer with the file on disk.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Reload {
    /// The file still matches the bytes this note was opened from.
    Current,
    /// The file changed. `original` is the new disk bytes. `text` is the
    /// buffer, or a merge of the buffer with the file when both changed.
    Updated(OpenNote),
    /// Both sides changed and the core could not merge them safely. Nothing
    /// was written.
    Conflict,
}

/// Failures a person can hit while opening or saving a note.
#[derive(Debug, thiserror::Error)]
pub enum SessionError {
    #[error("Cannot open {path}: {reason}")]
    Inaccessible { path: String, reason: String },
    #[error("This path is not a Markdown note inside the vault")]
    UnsafePath,
    #[error("This file is not UTF-8 Markdown")]
    NotUtf8,
    #[error("This note exceeds the {MAX_NOTE_BYTES} byte reading limit")]
    TooLarge,
    #[error("The file changed on disk. Copy your edits before reloading")]
    Changed,
    #[error("No such note")]
    NotFound,
    #[error("A note already exists at this path")]
    AlreadyExists,
    #[error("{0}")]
    Io(io::Error),
}

/// Delete a sibling file on drop unless [`Temporary::keep`] is set.
///
/// Saves use this for the temporary name, which a successful rename already
/// removes. Creates use it for the new note so a failed write does not leave
/// a partial file.
struct Temporary<'a> {
    dir: &'a File,
    name: String,
    keep: bool,
}

impl Drop for Temporary<'_> {
    fn drop(&mut self) {
        if self.keep {
            return;
        }
        let _ = posix::unlinkat(self.dir, self.name.as_str(), posix::AtFlags::empty());
    }
}

fn classify_errno(error: rustix::io::Errno) -> SessionError {
    match error {
        rustix::io::Errno::NOENT => SessionError::NotFound,
        rustix::io::Errno::EXIST => SessionError::AlreadyExists,
        // A symbolic link, a non-directory along the path, or a hard-link
        // limit. Opening with O_NOFOLLOW reports a link as ELOOP.
        rustix::io::Errno::LOOP
        | rustix::io::Errno::NOTDIR
        | rustix::io::Errno::ISDIR
        | rustix::io::Errno::MLINK => SessionError::UnsafePath,
        other => SessionError::Io(other.into()),
    }
}

fn classify_io(error: io::Error) -> SessionError {
    match error.raw_os_error() {
        Some(code) if code == rustix::io::Errno::NOENT.raw_os_error() => SessionError::NotFound,
        Some(code) if code == rustix::io::Errno::EXIST.raw_os_error() => {
            SessionError::AlreadyExists
        }
        Some(code)
            if code == rustix::io::Errno::LOOP.raw_os_error()
                || code == rustix::io::Errno::NOTDIR.raw_os_error()
                || code == rustix::io::Errno::ISDIR.raw_os_error()
                || code == rustix::io::Errno::MLINK.raw_os_error() =>
        {
            SessionError::UnsafePath
        }
        _ => SessionError::Io(error),
    }
}

fn open_root(path: &Path) -> Result<File, SessionError> {
    posix::open(path, DIRECTORY, Mode::empty())
        .map(File::from)
        .map_err(|error| SessionError::Inaccessible {
            path: path.display().to_string(),
            reason: error.to_string(),
        })
}

fn open_child(dir: &File, name: &str, flags: OFlags) -> Result<File, SessionError> {
    posix::openat(dir, name, flags, Mode::empty())
        .map(File::from)
        .map_err(classify_errno)
}

/// Vault-relative Markdown paths the shell is willing to open or create.
fn components(relative: &str) -> Result<Vec<&str>, SessionError> {
    if relative.is_empty()
        || relative.starts_with('/')
        || relative.contains('\\')
        || relative.contains('\0')
    {
        return Err(SessionError::UnsafePath);
    }
    let parts: Vec<&str> = relative.split('/').collect();
    let Some(file) = parts.last().copied() else {
        return Err(SessionError::UnsafePath);
    };
    if !file.to_ascii_lowercase().ends_with(".md") {
        return Err(SessionError::UnsafePath);
    }
    for part in &parts {
        if part.is_empty()
            || *part == "."
            || *part == ".."
            || part.starts_with('.')
            || part.starts_with(char::is_whitespace)
            || part.ends_with(char::is_whitespace)
            || part.len() > 255
        {
            return Err(SessionError::UnsafePath);
        }
    }
    Ok(parts)
}

fn descend(root: &Path, relative: &str, create: bool) -> Result<(File, String), SessionError> {
    let parts = components(relative)?;
    let Some((file_name, parents)) = parts.split_last() else {
        return Err(SessionError::UnsafePath);
    };
    let mut dir = open_root(root)?;
    let name = (*file_name).to_owned();
    for part in parents {
        dir = match open_child(&dir, part, DIRECTORY) {
            Ok(child) => child,
            Err(SessionError::NotFound) if create => {
                posix::mkdirat(&dir, *part, Mode::from_bits_truncate(0o755))
                    .map_err(classify_errno)?;
                open_child(&dir, part, DIRECTORY)?
            }
            Err(error) => return Err(error),
        };
    }
    Ok((dir, name))
}

fn read_regular(file: &File) -> Result<Vec<u8>, SessionError> {
    let metadata = file.metadata().map_err(classify_io)?;
    // A hard link can also name this inode outside the vault. Refuse it rather
    // than let a save change that other name. Symbolic links never get here:
    // they are opened with O_NOFOLLOW.
    if !metadata.is_file() || metadata.nlink() != 1 {
        return Err(SessionError::UnsafePath);
    }
    if metadata.len() > MAX_NOTE_BYTES {
        return Err(SessionError::TooLarge);
    }
    let mut bytes = Vec::new();
    file.take(MAX_NOTE_BYTES + 1)
        .read_to_end(&mut bytes)
        .map_err(classify_io)?;
    if bytes.len() as u64 > MAX_NOTE_BYTES {
        return Err(SessionError::TooLarge);
    }
    Ok(bytes)
}

fn temporary_name() -> String {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |duration| duration.as_nanos());
    format!(".cairn-linux-{}-{nanos}.tmp", std::process::id())
}

/// Write `bytes` beside `name` and rename the result into place.
fn replace(dir: &File, name: &str, bytes: &[u8], mode: u32) -> Result<(), SessionError> {
    let temporary = temporary_name();
    let mut file = File::from(
        posix::openat(
            dir,
            temporary.as_str(),
            NEW_FILE,
            Mode::from_bits_truncate(mode),
        )
        .map_err(classify_errno)?,
    );
    let _cleanup = Temporary {
        dir,
        name: temporary.clone(),
        keep: false,
    };
    file.write_all(bytes).map_err(classify_io)?;
    file.sync_all().map_err(classify_io)?;
    drop(file);
    posix::renameat(dir, temporary.as_str(), dir, name).map_err(classify_errno)?;
    // The new name is durable enough for this preview if the file itself was
    // synced. A directory sync failure still leaves the renamed bytes in place.
    let _ = posix::fsync(dir);
    Ok(())
}

fn note_from_bytes(path: &str, bytes: Vec<u8>) -> Result<OpenNote, SessionError> {
    let text = String::from_utf8(bytes).map_err(|_| SessionError::NotUtf8)?;
    Ok(OpenNote {
        path: path.to_owned(),
        original: text.as_bytes().to_vec(),
        text,
    })
}

impl Vault {
    /// Open `root`, following a symbolic link only for the folder the user
    /// selected. Later reads and writes do not follow links inside it.
    ///
    /// # Errors
    /// The path is missing, not a directory, or not reachable.
    pub fn open(root: impl AsRef<Path>) -> Result<Self, SessionError> {
        let requested = root.as_ref();
        let real = fs::canonicalize(requested).map_err(|error| SessionError::Inaccessible {
            path: requested.display().to_string(),
            reason: error.to_string(),
        })?;
        let metadata = fs::symlink_metadata(&real).map_err(|error| SessionError::Inaccessible {
            path: real.display().to_string(),
            reason: error.to_string(),
        })?;
        if !metadata.is_dir() {
            return Err(SessionError::Inaccessible {
                path: real.display().to_string(),
                reason: "Expected a directory".into(),
            });
        }
        open_root(&real)?;
        Ok(Self { root: real })
    }

    pub fn root(&self) -> &Path {
        &self.root
    }

    /// List Markdown notes through the shared scanner.
    ///
    /// # Errors
    /// The vault directory itself cannot be enumerated.
    pub fn list(&self) -> Result<NoteList, SessionError> {
        let root = self
            .root
            .to_str()
            .ok_or_else(|| SessionError::Inaccessible {
                path: self.root.display().to_string(),
                reason: "vault path is not Unicode".into(),
            })?;
        match cairn::scan_report(root) {
            Ok(ScanReport { paths, warnings }) => Ok(NoteList { paths, warnings }),
            Err(Failure::Inaccessible { path, reason }) => {
                Err(SessionError::Inaccessible { path, reason })
            }
            Err(Failure::Invalid { reason }) => Err(SessionError::Inaccessible {
                path: root.to_owned(),
                reason,
            }),
        }
    }

    /// Read one note. `relative` uses `/` separators and must be a Markdown
    /// path inside the vault.
    ///
    /// # Errors
    /// The path escapes the vault, is not a regular unlinked file, is not
    /// UTF-8, or is larger than [`MAX_NOTE_BYTES`].
    pub fn read(&self, relative: &str) -> Result<OpenNote, SessionError> {
        let (dir, name) = descend(&self.root, relative, false)?;
        let file = open_child(&dir, &name, READ_FILE)?;
        note_from_bytes(relative, read_regular(&file)?)
    }

    /// Create a note and any missing parent folders. An existing file, link,
    /// or directory at the final name is left untouched.
    ///
    /// # Errors
    /// The path is unsafe, the note already exists, or the text is too large.
    pub fn create(&self, relative: &str, text: &str) -> Result<OpenNote, SessionError> {
        if text.len() as u64 > MAX_NOTE_BYTES {
            return Err(SessionError::TooLarge);
        }
        let (dir, name) = descend(&self.root, relative, true)?;
        let bytes = text.as_bytes();
        let mut file = File::from(
            posix::openat(
                &dir,
                name.as_str(),
                NEW_FILE,
                Mode::from_bits_truncate(0o644),
            )
            .map_err(classify_errno)?,
        );
        let mut cleanup = Temporary {
            dir: &dir,
            name: name.clone(),
            keep: false,
        };
        file.write_all(bytes).map_err(classify_io)?;
        file.sync_all().map_err(classify_io)?;
        cleanup.keep = true;
        drop(file);
        Ok(OpenNote {
            path: relative.to_owned(),
            original: bytes.to_vec(),
            text: text.to_owned(),
        })
    }

    /// Replace the note when the disk bytes still match `note.original`.
    ///
    /// An unchanged buffer does not touch the file. The lock is advisory and
    /// only coordinates other Cairn processes.
    ///
    /// # Errors
    /// The file changed, disappeared, or is no longer a safe note.
    pub fn save(&self, note: &OpenNote) -> Result<OpenNote, SessionError> {
        if !note.dirty() {
            return Ok(note.clone());
        }
        let (dir, name) = descend(&self.root, &note.path, false)?;
        let file = open_child(&dir, &name, READ_FILE)?;
        posix::flock(&file, FlockOperation::LockExclusive).map_err(classify_errno)?;
        let current = read_regular(&file)?;
        if current != note.original {
            return Err(SessionError::Changed);
        }
        let mode = file.metadata().map_err(classify_io)?.mode() & 0o777;
        replace(&dir, &name, note.text.as_bytes(), mode)?;
        Ok(OpenNote {
            path: note.path.clone(),
            original: note.text.as_bytes().to_vec(),
            text: note.text.clone(),
        })
    }

    /// Reload from disk. Disjoint edits are merged with [`cairn::merge_markdown`].
    /// Overlapping edits return [`Reload::Conflict`] and write nothing.
    ///
    /// # Errors
    /// The note can no longer be read.
    pub fn reconcile(&self, note: &OpenNote) -> Result<Reload, SessionError> {
        let disk = self.read(&note.path)?;
        if disk.original == note.original {
            return Ok(Reload::Current);
        }
        if !note.dirty() {
            return Ok(Reload::Updated(disk));
        }
        let (Ok(base), Ok(remote)) = (
            std::str::from_utf8(&note.original),
            std::str::from_utf8(&disk.original),
        ) else {
            return Ok(Reload::Conflict);
        };
        match cairn::merge_markdown(base, &note.text, remote) {
            Some(merged) => Ok(Reload::Updated(OpenNote {
                path: disk.path,
                original: disk.original,
                text: merged,
            })),
            None => Ok(Reload::Conflict),
        }
    }

    /// Resolve the buffer's links with the shared core. `notes` is the vault's
    /// Markdown list. Attachments that are not notes stay unresolved.
    pub fn links(&self, note: &OpenNote, notes: &[String]) -> Vec<ResolvedLink> {
        cairn::note_links(&note.text)
            .into_iter()
            .map(|link| ResolvedLink {
                note: cairn::resolve(notes, &note.path, &link.target),
                target: link.target,
                wiki: link.wiki,
                embed: link.embed,
            })
            .collect()
    }
}

/// Notes whose comparison key contains `filter`. An empty filter returns every
/// path, in the scanner's order. Matching uses [`cairn::link_key`], so letter
/// case and Unicode compatibility equivalents fold together. This is a
/// substring of the path, not the Apple quick switcher's token search.
pub fn matching_notes<'a>(paths: &'a [String], filter: &str) -> Vec<&'a str> {
    let key = cairn::link_key(filter.trim());
    paths
        .iter()
        .filter(|path| key.is_empty() || cairn::link_key(path).contains(&key))
        .map(String::as_str)
        .collect()
}

/// Path of the last vault opened by the desktop shell.
pub fn recent_vault_file(config_home: &Path) -> PathBuf {
    config_home.join("cairn").join("last-vault")
}

/// Read the last vault path, if one was stored and is non-empty.
pub fn load_recent_vault(config_home: &Path) -> Option<String> {
    let text = fs::read_to_string(recent_vault_file(config_home)).ok()?;
    let path = text.trim();
    if path.is_empty() || path.contains('\0') {
        None
    } else {
        Some(path.to_owned())
    }
}

/// Remember `vault` for the next launch. The file is mode `0600`.
///
/// # Errors
/// The config directory cannot be created or written.
pub fn store_recent_vault(config_home: &Path, vault: &Path) -> Result<(), SessionError> {
    let dir = config_home.join("cairn");
    fs::create_dir_all(&dir).map_err(|error| SessionError::Inaccessible {
        path: dir.display().to_string(),
        reason: error.to_string(),
    })?;
    let destination = recent_vault_file(config_home);
    let temporary = dir.join(format!(".last-vault-{}.tmp", std::process::id()));
    fs::write(&temporary, format!("{}\n", vault.display())).map_err(classify_io)?;
    let mut permissions = fs::metadata(&temporary).map_err(classify_io)?.permissions();
    permissions.set_mode(0o600);
    fs::set_permissions(&temporary, permissions).map_err(classify_io)?;
    fs::rename(&temporary, destination).map_err(classify_io)?;
    Ok(())
}

//! Read-only access to one explicitly selected local Markdown vault.
mod grant;
pub mod model;
pub mod retrieval;
use cairn::{index_note, link_key, note_links, resolve};
pub use grant::{Grant, Receipt};
use rustix::fs::{self, AtFlags, Dir, FileType, Mode, OFlags};
use serde::Serialize;
use sha2::{Digest, Sha256};
use std::collections::BTreeSet;
use std::fs::File;
use std::io::{self, Read};
use std::os::unix::fs::MetadataExt;
use std::path::Path;

const MAX_BYTES: u64 = 4 * 1024 * 1024;
const READ: OFlags = OFlags::RDONLY
    .union(OFlags::NOFOLLOW)
    .union(OFlags::CLOEXEC);
const DIRECTORY: OFlags = READ.union(OFlags::DIRECTORY);

/// A pinned directory. Tool arguments can never select another root.
pub struct Vault(File);

#[derive(Serialize, schemars::JsonSchema)]
pub struct Note {
    pub path: String,
    pub body: String,
    pub revision: String,
}

#[derive(Default, Serialize, schemars::JsonSchema)]
pub struct Matches {
    pub paths: Vec<String>,
    pub warnings: Vec<String>,
}

fn visible(name: &str) -> bool {
    !name.is_empty() && !name.starts_with('.') && !name.contains(['\\', '\0'])
}

fn markdown(name: &str) -> bool {
    Path::new(name)
        .extension()
        .is_some_and(|ext| ext.eq_ignore_ascii_case("md"))
}

fn directory(parent: &File, name: &str) -> io::Result<File> {
    Ok(fs::openat(parent, name, DIRECTORY, Mode::empty())?.into())
}

impl Vault {
    pub fn open(root: &Path) -> io::Result<Self> {
        Ok(Self(fs::open(root, DIRECTORY, Mode::empty())?.into()))
    }

    /// Pin the current headless snapshot and hold off swaps until this read finishes.
    pub fn replica_view(&self) -> io::Result<(File, Self)> {
        let lock = directory(&self.0, ".")?;
        lock.lock_shared()?;
        let vault = Self(directory(&lock, "Vault")?);
        Ok((lock, vault))
    }

    fn parent<'a>(&self, path: &'a str) -> io::Result<(File, &'a str)> {
        if !path.split('/').all(visible) || !markdown(path) {
            return Err(io::Error::other(
                "expected a visible vault-relative .md path",
            ));
        }
        let mut parts = path.split('/');
        let name = parts.next_back().unwrap_or_default();
        let mut parent = self.0.try_clone()?;
        for part in parts {
            parent = directory(&parent, part)?;
        }
        Ok((parent, name))
    }

    /// Walk each component relative to an open directory, including the last one.
    pub fn read(&self, path: &str) -> io::Result<Note> {
        let (parent, name) = self.parent(path)?;
        let file = File::from(fs::openat(
            &parent,
            name,
            READ | OFlags::NONBLOCK,
            Mode::empty(),
        )?);
        let metadata = file.metadata()?;
        if !metadata.is_file() || metadata.nlink() != 1 {
            return Err(io::Error::other("expected a regular, unshared file"));
        }
        let mut body = String::new();
        file.take(MAX_BYTES + 1).read_to_string(&mut body)?;
        if body.len() as u64 > MAX_BYTES {
            return Err(io::Error::other("note exceeds 4 MiB"));
        }
        Ok(Note {
            path: path.to_owned(),
            revision: format!("{:x}", Sha256::digest(body.as_bytes())),
            body,
        })
    }

    pub fn list(&self) -> io::Result<Matches> {
        let mut result = Matches::default();
        scan(&self.0, "", &mut result)?;
        result.paths.sort();
        Ok(result)
    }

    fn filter(&self, mut matches: impl FnMut(&Note, &[String]) -> bool) -> io::Result<Matches> {
        let mut result = self.list()?;
        let mut paths = Vec::new();
        for path in &result.paths {
            match self.read(path) {
                Ok(note) if matches(&note, &result.paths) => paths.push(note.path),
                Ok(_) => (),
                Err(error) => result.warnings.push(format!("{path}: {error}")),
            }
        }
        result.paths = paths;
        Ok(result)
    }

    pub fn search(&self, query: &str) -> io::Result<Matches> {
        let key = link_key(query.trim());
        if key.is_empty() {
            return Err(io::Error::other("provide a nonempty search phrase"));
        }
        self.filter(|note, _| {
            link_key(&note.path).contains(&key) || link_key(&note.body).contains(&key)
        })
    }

    pub fn open_tasks(&self) -> io::Result<Matches> {
        self.filter(|note, _| index_note(&note.body).has_open_tasks)
    }

    pub fn links(&self, path: &str) -> io::Result<Matches> {
        let note = self.read(path)?;
        let mut result = self.list()?;
        let targets: BTreeSet<_> = note_links(&note.body)
            .into_iter()
            .filter_map(|link| resolve(&result.paths, path, &link.target))
            .collect();
        result.paths = targets.into_iter().collect();
        Ok(result)
    }

    pub fn backlinks(&self, path: &str) -> io::Result<Matches> {
        self.read(path)?;
        self.filter(|note, paths| {
            note_links(&note.body)
                .iter()
                .any(|link| resolve(paths, &note.path, &link.target).as_deref() == Some(path))
        })
    }
}

fn scan(dir: &File, prefix: &str, result: &mut Matches) -> io::Result<()> {
    for entry in Dir::read_from(dir)? {
        let entry = entry?;
        let Ok(name) = entry.file_name().to_str() else {
            result
                .warnings
                .push(format!("{prefix}skipped non-UTF-8 filename"));
            continue;
        };
        if !visible(name) {
            continue;
        }
        let path = format!("{prefix}{name}");
        let stat = match fs::statat(dir, name, AtFlags::SYMLINK_NOFOLLOW) {
            Ok(stat) => stat,
            Err(error) => {
                result.warnings.push(format!("{path}: {error}"));
                continue;
            }
        };
        match FileType::from_raw_mode(stat.st_mode) {
            FileType::RegularFile if markdown(name) && stat.st_nlink == 1 => {
                result.paths.push(path)
            }
            FileType::Directory => {
                if let Err(error) =
                    directory(dir, name).and_then(|child| scan(&child, &format!("{path}/"), result))
                {
                    result.warnings.push(format!("{path}: {error}"));
                }
            }
            _ => (),
        }
    }
    Ok(())
}

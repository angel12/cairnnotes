//! Read-only access to one explicitly selected local Markdown vault.
mod grant;
pub mod model;
pub mod retrieval;
use cairn::{index_note, link_key, note_links, resolve};
pub use grant::{Grant, MAX_PENDING, MAX_PENDING_BYTES, Receipt};
use rustix::fs::{self, AtFlags, Dir, FileType, Mode, OFlags};
use serde::Serialize;
use sha2::{Digest, Sha256};
use std::collections::BTreeSet;
use std::fs::File;
use std::io::{self, Read};
use std::os::unix::fs::MetadataExt;
use std::path::Path;
use unicode_general_category::{GeneralCategory, get_general_category};

const MAX_BYTES: u64 = 4 * 1024 * 1024;
/// Paths returned by a list tool when the caller gives no `limit`.
pub const PAGE_DEFAULT: usize = 200;
/// Largest `limit` a list tool accepts.
pub const PAGE_MAX: usize = 1000;
/// Bytes returned by `note_read` when the caller gives no `limit`.
pub const READ_DEFAULT: usize = 64 * 1024;
/// Largest `limit` `note_read` accepts.
pub const READ_MAX: usize = 1024 * 1024;
/// Warnings kept in one page of results.
const MAX_WARNINGS: usize = 50;
const READ: OFlags = OFlags::RDONLY
    .union(OFlags::NOFOLLOW)
    .union(OFlags::CLOEXEC);
const DIRECTORY: OFlags = READ.union(OFlags::DIRECTORY);

fn sha256_hex(bytes: &[u8]) -> String {
    use std::fmt::Write as _;
    let mut hex = String::with_capacity(64);
    for byte in Sha256::digest(bytes) {
        write!(hex, "{byte:02x}").expect("writing to a String cannot fail");
    }
    hex
}

/// A pinned directory. Tool arguments can never select another root.
pub struct Vault(File);

#[derive(Debug, Serialize, schemars::JsonSchema)]
pub struct Note {
    pub path: String,
    pub body: String,
    pub revision: String,
}

/// A byte range of one note. `revision` always covers the whole note.
#[derive(Debug, Serialize, schemars::JsonSchema)]
pub struct NotePage {
    /// The note's path as listed, which may differ in case from the request.
    pub path: String,
    /// The requested part of the note.
    pub body: String,
    /// SHA-256 of the whole note, for `propose_append`.
    pub revision: String,
    /// Byte offset of `body` within the note.
    pub offset: usize,
    /// Size of the whole note in bytes.
    pub size: usize,
    /// One-based line number of the first line in `body`.
    pub start_line: usize,
    /// Pass as `offset` to continue reading. Absent when `body` reaches the end of the note.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub next_offset: Option<usize>,
}

#[derive(Debug, Default, Serialize, schemars::JsonSchema)]
pub struct Matches {
    pub paths: Vec<String>,
    pub warnings: Vec<String>,
    /// Pass as `offset` to fetch the next page. Absent when no more paths remain.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub next_offset: Option<usize>,
}

// Byte offsets just after each CommonMark line ending, preserving the original bytes.
fn line_ends(body: &str) -> impl Iterator<Item = usize> + '_ {
    body.match_indices(['\r', '\n']).filter_map(|(i, ch)| {
        (ch == "\n" || body.as_bytes().get(i + 1) != Some(&b'\n')).then_some(i + 1)
    })
}

impl Note {
    /// Aim for up to `limit` bytes from `offset`, ending after a newline when one falls in
    /// the second half of the range. `None` returns the rest of the note.
    /// A shorter limit still returns one complete UTF-8 character when available.
    pub fn page(self, offset: usize, limit: Option<usize>) -> io::Result<NotePage> {
        let body = &self.body;
        let size = body.len();
        if offset > size || !body.is_char_boundary(offset) {
            return Err(io::Error::other(
                "offset must be a character boundary within the note, such as next_offset",
            ));
        }
        let end = match limit {
            Some(0) => return Err(io::Error::other("limit must be at least 1")),
            Some(limit) if offset.saturating_add(limit) < size => {
                let mut end = body.floor_char_boundary(offset + limit);
                if end == offset {
                    // Always make progress, even when the limit is shorter than a character.
                    body.ceil_char_boundary(offset + limit)
                } else {
                    // Leave CRLF together when doing so still returns a nonempty page.
                    if end > offset + 1 && &body.as_bytes()[end - 1..=end] == b"\r\n" {
                        end -= 1;
                    }
                    line_ends(&body[offset..end])
                        .last()
                        .filter(|n| *n > (end - offset) / 2)
                        .map_or(end, |n| offset + n)
                }
            }
            _ => size,
        };
        Ok(NotePage {
            start_line: line_ends(body).take_while(|end| *end <= offset).count() + 1,
            body: body[offset..end].to_owned(),
            next_offset: (end < size).then_some(end),
            path: self.path,
            revision: self.revision,
            offset,
            size,
        })
    }
}

impl Matches {
    /// Keep `limit` paths from `offset` and at most 50 warnings. `None` keeps everything.
    pub fn page(mut self, offset: usize, limit: Option<usize>) -> io::Result<Self> {
        let total = self.paths.len();
        if offset > total {
            return Err(io::Error::other(format!(
                "offset {offset} is past the {total} results"
            )));
        }
        let Some(limit) = limit else {
            self.paths.drain(..offset);
            return Ok(self);
        };
        if limit == 0 {
            return Err(io::Error::other("limit must be at least 1"));
        }
        let end = offset.saturating_add(limit).min(total);
        self.paths.truncate(end);
        self.paths.drain(..offset);
        self.next_offset = (end < total).then_some(end);
        if self.warnings.len() > MAX_WARNINGS {
            let more = self.warnings.len() - MAX_WARNINGS;
            self.warnings.truncate(MAX_WARNINGS);
            let noun = if more == 1 { "warning" } else { "warnings" };
            self.warnings.push(format!("and {more} more {noun}"));
        }
        Ok(self)
    }
}

/// A variation selector, which picks a glyph for the character before it and draws nothing.
fn variation(c: char) -> bool {
    matches!(c, '\u{FE00}'..='\u{FE0F}' | '\u{E0100}'..='\u{E01EF}' | '\u{180B}'..='\u{180D}' | '\u{180F}')
}

/// Characters that change how a name renders without being visible: control characters,
/// format characters (Unicode category Cf, which includes bidi controls and zero-width
/// characters), line and paragraph separators, variation selectors, the combining
/// grapheme joiner and the Hangul fillers.
fn invisible(c: char) -> bool {
    c.is_control()
        || get_general_category(c) == GeneralCategory::Format
        || variation(c)
        || matches!(
            c,
            '\u{2028}'
                | '\u{2029}'
                | '\u{034F}'
                | '\u{115F}'
                | '\u{1160}'
                | '\u{3164}'
                | '\u{FFA0}'
        )
}

/// A visible character that can take part in a joined sequence. Emoji and the scripts
/// that use joiners are all outside ASCII.
fn joinable(c: char) -> bool {
    !c.is_ascii() && !invisible(c) && !c.is_whitespace()
}

/// A path component an agent may name. It must not start or end with whitespace, and may
/// contain no invisible characters, with two exceptions. A variation selector may follow
/// a visible non-ASCII character, as in emoji. A zero-width joiner or non-joiner may sit
/// between two visible non-ASCII characters, as in emoji sequences and Indic or Persian
/// text. Either next to ASCII has no visible effect and only disguises a name.
pub(crate) fn plain(name: &str) -> bool {
    let chars: Vec<char> = name.chars().collect();
    let (Some(first), Some(last)) = (chars.first(), chars.last()) else {
        return false;
    };
    // Whether the character a mark at `i` attaches to, past any variation selectors,
    // is visible and outside ASCII.
    let base = |i: usize| {
        chars[..i]
            .iter()
            .rev()
            .find(|&&c| !variation(c))
            .is_some_and(|&c| joinable(c))
    };
    !first.is_whitespace()
        && !last.is_whitespace()
        && chars.iter().enumerate().all(|(i, &c)| {
            !invisible(c)
                || variation(c) && base(i)
                || matches!(c, '\u{200C}' | '\u{200D}')
                    && base(i)
                    && chars.get(i + 1).is_some_and(|&next| joinable(next))
        })
}

fn visible(name: &str) -> bool {
    !name.starts_with('.') && !name.contains('\\') && plain(name)
}

fn checked(path: &str) -> io::Result<()> {
    if !path.split('/').all(visible) || !markdown(path) {
        return Err(io::Error::other(
            "expected a visible vault-relative .md path without invisible characters \
             or surrounding spaces in any name",
        ));
    }
    Ok(())
}

/// The comparison key of a path's final component.
fn name_key(path: &str) -> String {
    link_key(path.rsplit('/').next().unwrap_or(path))
}

/// Find a directory entry spelled exactly as `part`, or else the one visible entry with
/// the same `link_key`. Case-insensitive volumes open either spelling, so the listing is
/// the only way to learn the stored one.
pub(crate) fn spelling(dir: &File, part: &str) -> io::Result<Option<String>> {
    let key = link_key(part);
    let mut found = None;
    let mut ambiguous = false;
    for entry in Dir::read_from(dir)? {
        let entry = entry?;
        let Ok(name) = entry.file_name().to_str() else {
            continue;
        };
        if name == part {
            return Ok(Some(part.to_owned()));
        }
        if visible(name) && link_key(name) == key {
            ambiguous |= found.is_some();
            found = Some(name.to_owned());
        }
    }
    if ambiguous {
        return Err(io::Error::other(format!(
            "several names match {part} ignoring case; use the exact listed path"
        )));
    }
    Ok(found)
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
        checked(path)?;
        let mut parts = path.split('/');
        let name = parts.next_back().unwrap_or_default();
        let mut parent = self.0.try_clone()?;
        for part in parts {
            parent = directory(&parent, part)?;
        }
        Ok((parent, name))
    }

    /// Open each folder by its stored spelling. Return the folder, its listed prefix and
    /// the requested final name.
    pub(crate) fn locate<'a>(&self, path: &'a str) -> io::Result<(File, String, &'a str)> {
        checked(path)?;
        let mut parts = path.split('/');
        let name = parts.next_back().unwrap_or_default();
        let mut parent = self.0.try_clone()?;
        let mut prefix = String::new();
        for part in parts {
            let part = spelling(&parent, part)?
                .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "no such folder"))?;
            parent = directory(&parent, &part)?;
            prefix = prefix + &part + "/";
        }
        Ok((parent, prefix, name))
    }

    /// The listed spelling of a requested path. Case and Unicode normalisation may differ
    /// from the request, as in note links.
    pub fn canonical(&self, path: &str) -> io::Result<String> {
        let (parent, prefix, name) = self.locate(path)?;
        let name = spelling(&parent, name)?
            .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "no such note"))?;
        Ok(prefix + &name)
    }

    /// Read a requested path. The result carries the listed spelling.
    pub fn read(&self, path: &str) -> io::Result<Note> {
        self.read_listed(&self.canonical(path)?)
    }

    /// Walk each component of an exact listed path relative to an open directory,
    /// including the last one.
    pub(crate) fn read_listed(&self, path: &str) -> io::Result<Note> {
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
        let mut body = Vec::new();
        file.take(MAX_BYTES + 1).read_to_end(&mut body)?;
        if body.len() as u64 > MAX_BYTES {
            return Err(io::Error::other("note exceeds 4 MiB"));
        }
        let body = String::from_utf8(body)
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "note is not valid UTF-8"))?;
        Ok(Note {
            path: path.to_owned(),
            revision: sha256_hex(body.as_bytes()),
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
            match self.read_listed(path) {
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
            .filter_map(|link| resolve(&result.paths, &note.path, &link.target))
            .collect();
        result.paths = targets.into_iter().collect();
        Ok(result)
    }

    pub fn backlinks(&self, path: &str) -> io::Result<Matches> {
        let target = self.read(path)?.path;
        let key = name_key(&target);
        // A link can only resolve to, or tie with, a path whose final component has the
        // link's final key. Resolving among paths sharing the target's key therefore gives
        // the same answer as resolving among all paths, without rehashing the whole vault
        // for every link.
        let mut candidates = None;
        self.filter(|note, paths| {
            let candidates: &Vec<String> = candidates.get_or_insert_with(|| {
                paths
                    .iter()
                    .filter(|path| name_key(path) == key)
                    .cloned()
                    .collect()
            });
            note_links(&note.body).iter().any(|link| {
                resolve(candidates, &note.path, &link.target).as_deref() == Some(target.as_str())
            })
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
        if name.starts_with('.') || name.contains('\\') {
            continue;
        }
        if !visible(name) {
            result.warnings.push(format!(
                "{prefix}{}: skipped name with invisible characters or surrounding spaces",
                name.escape_debug()
            ));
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

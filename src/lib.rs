//! Shared vault, Markdown and sync experiments.
mod links;
mod markdown;
pub use links::{NoteLink, note_links, resolve};
pub use markdown::{MarkdownSpan, MarkdownStyle, markdown_spans, markdown_tables};
use std::path::Path;
use walkdir::WalkDir;
use yrs::{
    Doc, GetString, Map, ReadTxn, StateVector, Text, Transact, Update, updates::decoder::Decode,
};

uniffi::setup_scaffolding!();

/// Errors surfaced to the native shell.
#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum Failure {
    #[error("Cannot enumerate this folder")]
    Inaccessible,
    #[error("Invalid replica")]
    Invalid,
}

/// List visible Markdown files without following symlinks or opening file bodies.
///
/// # Errors
/// Returns an error for inaccessible directories or non-Unicode paths.
#[uniffi::export]
pub fn scan(root: &str) -> Result<Vec<String>, Failure> {
    let base = Path::new(root);
    if !base.is_dir() || base.is_symlink() {
        return Err(Failure::Inaccessible);
    }
    let mut notes = Vec::new();
    for item in WalkDir::new(base)
        .follow_root_links(false)
        .into_iter()
        .filter_entry(|e| e.depth() == 0 || !e.file_name().to_string_lossy().starts_with('.'))
    {
        let entry = item.map_err(|_| Failure::Inaccessible)?;
        if entry.file_type().is_file()
            && entry
                .path()
                .extension()
                .is_some_and(|s| s.eq_ignore_ascii_case("md"))
        {
            let path = entry
                .path()
                .strip_prefix(base)
                .map_err(|_| Failure::Inaccessible)?;
            notes.push(path.to_str().ok_or(Failure::Inaccessible)?.to_owned());
        }
    }
    notes.sort();
    Ok(notes)
}

/// Full state for a single stable fixture document.
#[derive(Debug, Clone, uniffi::Record)]
pub struct Replica {
    pub bytes: Vec<u8>,
    pub body: String,
    pub name: String,
}

fn restore(bytes: &[u8]) -> Result<Doc, Failure> {
    let doc = Doc::new();
    if !bytes.is_empty() {
        apply(&doc, bytes)?
    }
    Ok(doc)
}

fn apply(doc: &Doc, bytes: &[u8]) -> Result<(), Failure> {
    let update = Update::decode_v1(bytes).map_err(|_| Failure::Invalid)?;
    doc.transact_mut()
        .apply_update(update)
        .map_err(|_| Failure::Invalid)
}

fn snapshot(doc: &Doc) -> Replica {
    let text = doc.get_or_insert_text("body");
    let meta = doc.get_or_insert_map("meta");
    let txn = doc.transact();
    Replica {
        bytes: txn.encode_state_as_update_v1(&StateVector::default()),
        body: text.get_string(&txn),
        name: meta
            .get(&txn, "name")
            .map(|v| v.to_string(&txn))
            .unwrap_or_default(),
    }
}

/// Apply local changes against the last materialized version before merging remote edits.
///
/// # Errors
/// Rejects undecodable state.
#[uniffi::export]
pub fn edit(state: &[u8], body: &str, name: &str) -> Result<Replica, Failure> {
    let doc = restore(state)?;
    let previous = snapshot(&doc);
    let text = doc.get_or_insert_text("body");
    let meta = doc.get_or_insert_map("meta");
    {
        let mut txn = doc.transact_mut();
        if previous.name != name {
            meta.insert(&mut txn, "name", name.to_owned());
        }
        let mut offset = 0;
        // Yrs defaults to byte offsets. Diff on characters to avoid splitting UTF-8.
        for change in similar::TextDiff::from_chars(previous.body.as_str(), body).iter_all_changes()
        {
            let value = change.value();
            let len = u32::try_from(value.len()).map_err(|_| Failure::Invalid)?;
            match change.tag() {
                similar::ChangeTag::Delete => text.remove_range(&mut txn, offset, len),
                similar::ChangeTag::Insert => {
                    text.insert(&mut txn, offset, value);
                    offset += len;
                }
                similar::ChangeTag::Equal => offset += len,
            }
        }
    }
    Ok(snapshot(&doc))
}

/// Combine two replicas of the same document.
///
/// # Errors
/// Rejects undecodable updates.
#[uniffi::export]
pub fn merge(state: &[u8], remote: &[u8]) -> Result<Replica, Failure> {
    let doc = restore(state)?;
    apply(&doc, remote)?;
    Ok(snapshot(&doc))
}

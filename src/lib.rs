//! Shared vault, Markdown and sync experiments.
mod bases;
pub use bases::{BaseInput, BaseViewInfo, TableResult, TableRow, base_table, base_views};
mod canvas;
pub use canvas::{CanvasCard, CanvasChange, CanvasScene, CanvasWire, edit_canvas, inspect_canvas};
mod graph;
pub use graph::{GraphEdge, GraphMap, GraphPoint, graph_map};
mod ink;
pub use ink::{inspect_ink, merge_ink, rewrite_ink_labels, write_ink};
mod diff;
mod links;
mod live;
pub use live::{live_anchor, live_delta, live_offset, live_seed};
mod comments;
mod markdown;
mod structure;
pub use structure::{NotePoint, PointKind, note_structure, reading_source};
mod tasks;
mod yaml;
pub use links::{NoteIndex, NoteLink, index_note, link_key, note_links, resolve, resolve_asset};
pub use markdown::{
    MarkdownSpan, MarkdownStyle, MarkdownTables, TableAction, TableCellSource, markdown_spans,
    markdown_table_cell, markdown_table_change, markdown_tables, table_and_html_ranges,
    valid_table_cell,
};
use similar::DiffableStr;
use std::path::Path;
pub use tasks::{NoteTask, TaskEdit, note_tasks, set_task_due};
use walkdir::WalkDir;
use yrs::{
    Doc, GetString, Map, OffsetKind, Options, ReadTxn, StateVector, Text, Transact, Update,
    updates::decoder::Decode,
};

uniffi::setup_scaffolding!();

/// Errors surfaced to the native shell.
#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum Failure {
    #[error("Cannot enumerate {path}: {reason}")]
    Inaccessible { path: String, reason: String },
    #[error("Invalid replica: {reason}")]
    Invalid { reason: String },
}

/// Visible notes and any subtrees the caller must treat as unavailable.
#[derive(Debug, Clone, Default, uniffi::Record)]
pub struct ScanReport {
    pub paths: Vec<String>,
    pub warnings: Vec<String>,
}

/// List visible Markdown files. Use scan_report for partial-scan diagnostics.
///
/// # Errors
/// Fails if the root itself cannot be enumerated.
#[uniffi::export]
pub fn scan(root: &str) -> Result<Vec<String>, Failure> {
    Ok(scan_report(root)?.paths)
}

/// Collect recoverable entry errors without treating unavailable notes as deletions.
///
/// # Errors
/// Returns the path and cause if the selected root is unavailable or unsafe.
#[uniffi::export]
pub fn scan_report(root: &str) -> Result<ScanReport, Failure> {
    scan_documents(root, false)
}

/// List restorable documents under a Cairn Trash directory. The normal
/// Markdown scan stays separate so it never feeds ink JSON to the editor.
///
/// # Errors
/// Fails if the trash directory is unavailable or unsafe.
#[uniffi::export]
pub fn scan_trash(root: &str) -> Result<Vec<String>, Failure> {
    Ok(scan_documents(root, true)?.paths)
}

fn scan_documents(root: &str, include_ink: bool) -> Result<ScanReport, Failure> {
    let base = Path::new(root);
    let inaccessible = |reason: String| Failure::Inaccessible {
        path: root.to_owned(),
        reason,
    };
    let metadata = base
        .symlink_metadata()
        .map_err(|e| inaccessible(e.to_string()))?;
    if !metadata.is_dir() {
        return Err(inaccessible(
            "Expected a directory, not a file or symbolic link".into(),
        ));
    }
    let mut report = ScanReport::default();
    for item in WalkDir::new(base)
        .follow_root_links(false)
        .into_iter()
        .filter_entry(|e| e.depth() == 0 || !e.file_name().to_string_lossy().starts_with('.'))
    {
        let entry = match item {
            Ok(entry) => entry,
            Err(error) if error.depth() == 0 => return Err(inaccessible(error.to_string())),
            Err(error) => {
                report.warnings.push(error.to_string());
                continue;
            }
        };
        if entry.file_type().is_file()
            && entry.path().extension().is_some_and(|s| {
                s.eq_ignore_ascii_case("md") || (include_ink && s.eq_ignore_ascii_case("cairnink"))
            })
        {
            match entry.path().strip_prefix(base).ok().and_then(Path::to_str) {
                Some(path) => report.paths.push(path.to_owned()),
                None => report.warnings.push(format!(
                    "Invalid relative or non-Unicode path: {}",
                    entry.path().display()
                )),
            }
        }
    }
    report.paths.sort();
    Ok(report)
}

/// Full state for a single stable fixture document.
#[derive(Debug, Clone, uniffi::Record)]
pub struct Replica {
    pub bytes: Vec<u8>,
    pub body: String,
    pub name: String,
}

/// A single live editing session owns its Yrs identity. Never persist it or
/// share it between windows: two branches must not allocate the same clock.
#[derive(Default, uniffi::Object)]
pub struct LiveWriter {
    last: std::sync::Mutex<Option<(yrs::block::ClientID, u32)>>,
}

#[uniffi::export]
impl LiveWriter {
    #[uniffi::constructor]
    pub fn new() -> Self {
        Self::default()
    }

    /// Continue this writer only if its previous inserts are still present.
    /// A failed local save, rollback or fork needs a fresh identity.
    ///
    /// # Errors
    /// Rejects invalid Yrs state and unrepresentable edits.
    pub fn write(&self, state: &[u8], body: &str) -> Result<Replica, Failure> {
        let mut last = self
            .last
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        guarded(|| {
            let doc = if let Some((client, clock)) = last.take() {
                let prior = Doc::with_options(Options {
                    offset_kind: OffsetKind::Bytes,
                    ..Options::with_client_id(client)
                });
                if !state.is_empty() {
                    apply(&prior, state)?;
                }
                let current = prior.transact().state_vector().get(&client);
                if current == clock {
                    prior
                } else {
                    restore(state)?
                }
            } else {
                restore(state)?
            };
            let id = doc.client_id();
            apply_edit(&doc, body, "")?;
            let replica = snapshot(&doc);
            *last = Some((id, doc.transact().state_vector().get(&id)));
            Ok(replica)
        })
    }
}

/// Text offsets are UTF-8 byte counts, matching the lengths `edit` computes
/// from Rust strings. Stated explicitly so a change to the yrs default cannot
/// silently corrupt bodies containing multibyte characters.
fn document() -> Doc {
    Doc::with_options(Options {
        offset_kind: OffsetKind::Bytes,
        ..Options::default()
    })
}

fn restore(bytes: &[u8]) -> Result<Doc, Failure> {
    let doc = document();
    if !bytes.is_empty() {
        apply(&doc, bytes)?
    }
    Ok(doc)
}

/// Read the client count that opens a v1 update. yrs reserves a hash map of
/// that size before checking the rest of the input, so a few bytes declaring
/// billions of clients would commit gigabytes. Every client needs at least
/// three bytes (block count, client ID, clock), so a larger count is invalid.
fn plausible(bytes: &[u8]) -> Result<(), Failure> {
    let mut clients: u64 = 0;
    for (i, byte) in bytes.iter().take(5).enumerate() {
        clients |= u64::from(byte & 0x7f) << (7 * i);
        if byte & 0x80 == 0 {
            return if clients.saturating_mul(3) <= bytes.len() as u64 {
                Ok(())
            } else {
                Err(Failure::Invalid {
                    reason: format!(
                        "decoding {} bytes: update declares {clients} clients",
                        bytes.len()
                    ),
                })
            };
        }
    }
    Err(Failure::Invalid {
        reason: format!("decoding {} bytes: malformed client count", bytes.len()),
    })
}

fn apply(doc: &Doc, bytes: &[u8]) -> Result<(), Failure> {
    plausible(bytes)?;
    let update = Update::decode_v1(bytes).map_err(|e| Failure::Invalid {
        reason: format!("decoding {} bytes: {e}", bytes.len()),
    })?;
    doc.transact_mut()
        .apply_update(update)
        .map_err(|e| Failure::Invalid {
            reason: format!("applying update: {e}"),
        })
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
    guarded(|| {
        let doc = restore(state)?;
        apply_edit(&doc, body, name)?;
        Ok(snapshot(&doc))
    })
}

/// Text offsets are `u32` in yrs; a body past 4 GiB cannot be represented.
fn advance(offset: u32, len: u32) -> Result<u32, Failure> {
    offset.checked_add(len).ok_or_else(|| Failure::Invalid {
        reason: "note body exceeds 4 GiB".into(),
    })
}

/// Run a replica operation on bytes that may come from another device.
///
/// yrs asserts on, or overflows while integrating, some malformed updates.
/// Every operation builds a fresh document from bytes and discards it, so a
/// panic leaves no shared state behind and is reported as an invalid replica
/// instead of crashing the app. This only works with unwinding panics: a
/// consumer building with `panic = "abort"` loses the protection.
fn guarded<T>(operation: impl FnOnce() -> Result<T, Failure>) -> Result<T, Failure> {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(operation)).unwrap_or_else(|panic| {
        let cause = panic
            .downcast_ref::<&str>()
            .map(|s| (*s).to_owned())
            .or_else(|| panic.downcast_ref::<String>().cloned())
            .unwrap_or_else(|| "unknown cause".into());
        Err(Failure::Invalid {
            reason: format!("could not process replica (internal error: {cause})"),
        })
    })
}

/// Comparisons a body diff may spend in `edit`. Deterministic, so every device
/// turns the same edit into the same operations. A character diff that does
/// not fit, such as hundreds of scattered changes in a long note, is redone
/// on words, which is far cheaper and still leaves unchanged words where a
/// peer's concurrent edit expects them. If that does not fit either and the
/// word count is unchanged, as after replacing a word throughout, words are
/// paired by position. Only what none of these resolves is applied as one
/// replacement. A complete rewrite of a 500 KB note
/// takes a couple of seconds in a debug build and tens of milliseconds in
/// release.
const EDIT_DIFF_BUDGET: u64 = 5_000_000;

/// Turn the replica's body into `body` with one yrs insert or removal per
/// contiguous changed run.
fn apply_edit(doc: &Doc, body: &str, name: &str) -> Result<(), Failure> {
    let previous = snapshot(doc);
    let text = doc.get_or_insert_text("body");
    let meta = doc.get_or_insert_map("meta");
    let mut txn = doc.transact_mut();
    if previous.name != name {
        meta.insert(&mut txn, "name", name.to_owned());
    }
    // Offsets and lengths are UTF-8 bytes (see `document`). Diff on
    // characters so no change splits a multibyte sequence.
    let mut old = previous.body.tokenize_chars();
    let mut new = body.tokenize_chars();
    let (mut ops, complete) = diff::diff_tokens_within(&old, &new, EDIT_DIFF_BUDGET);
    if !complete {
        old = previous.body.tokenize_words();
        new = body.tokenize_words();
        let complete;
        (ops, complete) = diff::diff_tokens_within(&old, &new, EDIT_DIFF_BUDGET);
        // Replacing a word throughout a note changes too much for that as
        // well, but moves nothing, so pairing words by position keeps the rest.
        if !complete && old.len() == new.len() {
            let paired = diff::diff_in_place(&old, &new);
            if diff::unchanged(&paired) > diff::unchanged(&ops) {
                ops = paired;
            }
        }
    }
    let span = |tokens: &[&str]| -> Result<u32, Failure> {
        let len: usize = tokens.iter().map(|t| t.len()).sum();
        u32::try_from(len).map_err(|e| Failure::Invalid {
            reason: format!("edit length {len}: {e}"),
        })
    };
    let mut offset: u32 = 0;
    for op in ops {
        let removed = span(&old[op.old_range()])?;
        let inserted = &new[op.new_range()];
        match op.tag() {
            similar::DiffTag::Equal => offset = advance(offset, removed)?,
            tag => {
                if tag != similar::DiffTag::Insert {
                    text.remove_range(&mut txn, offset, removed);
                }
                if tag != similar::DiffTag::Delete {
                    text.insert(&mut txn, offset, &inserted.concat());
                    offset = advance(offset, span(inserted)?)?;
                }
            }
        }
    }
    Ok(())
}

/// Combine two replicas of the same document.
///
/// # Errors
/// Rejects undecodable updates.
#[uniffi::export]
pub fn merge(state: &[u8], remote: &[u8]) -> Result<Replica, Failure> {
    guarded(|| {
        let doc = restore(state)?;
        apply(&doc, remote)?;
        Ok(snapshot(&doc))
    })
}

/// Comparisons each side's word diff in `merge_markdown` may spend. Past it
/// the unresolved range becomes one replacement, which usually overlaps the
/// other side's changes and keeps a conflict copy.
const MERGE_DIFF_BUDGET: u64 = 5_000_000;

/// Three-way merge edits against a common Markdown revision. Overlaps require
/// preserving both versions. Keep words intact so edits to different characters
/// of one word cannot silently synthesize a new value.
#[uniffi::export]
pub fn merge_markdown(base: &str, local: &str, remote: &str) -> Option<String> {
    use similar::DiffTag;
    if local == remote || remote == base {
        return Some(local.to_owned());
    }
    if local == base {
        return Some(remote.to_owned());
    }
    // Bound the cost of diffing unrelated documents. Larger conflicts keep a copy.
    if [base, local, remote].iter().any(|s| s.len() > 512 * 1024) {
        return None;
    }
    let original = base.tokenize_words();
    let mut changes = Vec::new();
    for text in [local, remote] {
        let tokens = text.tokenize_words();
        // A work budget, not a deadline: every device must reach the same
        // outcome for the same three versions.
        for op in diff::diff_tokens(&original, &tokens, MERGE_DIFF_BUDGET)
            .iter()
            .filter(|op| op.tag() != DiffTag::Equal)
        {
            let range = op.old_range();
            changes.push((range.start, range.end, tokens[op.new_range()].concat()));
        }
    }
    changes.sort_unstable();
    changes.dedup();
    let mut result = String::new();
    // Each diff preserves whole words, but adjacent edits can remove the
    // separator between them (e.g. delete a newline while appending a line).
    let mut append = |part: &str| {
        if part.starts_with(|c: char| !c.is_whitespace())
            && result.ends_with(|c: char| !c.is_whitespace())
        {
            return None;
        }
        result.push_str(part);
        Some(())
    };
    let mut cursor = 0;
    let mut previous = None;
    for (start, end, replacement) in changes {
        if start < cursor || previous == Some(start) {
            return None;
        }
        for token in &original[cursor..start] {
            append(token)?;
        }
        append(&replacement)?;
        previous = Some(start);
        cursor = end;
    }
    for token in &original[cursor..] {
        append(token)?;
    }
    Some(result)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn live_writer_bounds_clients_and_forks_safely() {
        let writer = LiveWriter::new();
        let seed = live_seed("seed");
        let mut state = seed.clone();
        for _ in 0..500 {
            state = writer.write(&state.bytes, &(state.body + "x")).unwrap();
        }
        assert_eq!(
            restore(&state.bytes)
                .unwrap()
                .transact()
                .state_vector()
                .len(),
            2
        );
        let fork = writer.write(&seed.bytes, "branch seed").unwrap();
        let peer = LiveWriter::new().write(&seed.bytes, "seed!").unwrap();
        let both = merge(&state.bytes, &fork.bytes).unwrap();
        let all = merge(&both.bytes, &peer.bytes).unwrap();
        assert!(all.body.contains("branch seed"));
        assert_eq!(all.body.matches('x').count(), 500);
        assert!(all.body.contains('!'));
    }

    fn fixed(state: &[u8], client: u64) -> Doc {
        let doc = Doc::with_options(Options {
            offset_kind: OffsetKind::Bytes,
            ..Options::with_client_id(yrs::block::ClientID::new(client))
        });
        if !state.is_empty() {
            apply(&doc, state).unwrap();
        }
        doc
    }

    /// The per-character loop `edit` used before grouping runs.
    fn per_character(doc: &Doc, body: &str, name: &str) {
        let previous = snapshot(doc);
        let text = doc.get_or_insert_text("body");
        let meta = doc.get_or_insert_map("meta");
        let mut txn = doc.transact_mut();
        if previous.name != name {
            meta.insert(&mut txn, "name", name.to_owned());
        }
        let mut offset: u32 = 0;
        for change in similar::TextDiff::from_chars(previous.body.as_str(), body).iter_all_changes()
        {
            let len = u32::try_from(change.value().len()).unwrap();
            match change.tag() {
                similar::ChangeTag::Delete => text.remove_range(&mut txn, offset, len),
                similar::ChangeTag::Insert => {
                    text.insert(&mut txn, offset, change.value());
                    offset += len;
                }
                similar::ChangeTag::Equal => offset += len,
            }
        }
    }

    fn sample(seed: u64, len: usize) -> String {
        let mut state = seed;
        (0..len)
            .map(|_| {
                state = state
                    .wrapping_mul(6_364_136_223_846_793_005)
                    .wrapping_add(1_442_695_040_888_963_407);
                ['a', 'b', ' ', '\n', 'é', '山', '🌲'][(state >> 61) as usize % 7]
            })
            .collect()
    }

    /// Grouping runs must not change what peers receive: the encoded update
    /// is byte-for-byte the one the per-character loop produced.
    #[test]
    fn grouped_runs_encode_like_per_character_edits() {
        let mut state = Vec::new();
        for round in 0..200u64 {
            let body = sample(round, [0, 3, 40, 150, 400][round as usize % 5]);
            let (grouped, single) = (fixed(&state, 7 + round), fixed(&state, 7 + round));
            apply_edit(&grouped, &body, "Note.md").unwrap();
            per_character(&single, &body, "Note.md");
            let (grouped, single) = (snapshot(&grouped), snapshot(&single));
            assert_eq!(grouped.body, body);
            assert_eq!(grouped.bytes, single.bytes, "round {round}");
            state = grouped.bytes;
        }
    }
}

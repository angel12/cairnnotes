//! Each room starts with the same installed snapshot. Only the seed uses a
//! fixed actor ID. Every subsequent edit uses an independent Yrs actor.
use super::{Failure, Replica, apply, guarded, restore, snapshot};
use yrs::{
    Assoc, Doc, IndexedSequence, OffsetKind, Options, ReadTxn, StickyIndex, Text, Transact,
    updates::{decoder::Decode, encoder::Encode},
};

/// Build identical item IDs for the same initial Markdown on every device.
#[uniffi::export]
pub fn live_seed(body: &str) -> Replica {
    let doc = Doc::with_client_id(1);
    let text = doc.get_or_insert_text("body");
    if !body.is_empty() {
        text.insert(&mut doc.transact_mut(), 0, body);
    }
    snapshot(&doc)
}

/// Encode changes missing from the acknowledged replica (including deletes).
///
/// # Errors
/// Rejects invalid Yrs state.
#[uniffi::export]
pub fn live_delta(state: &[u8], acknowledged: &[u8]) -> Result<Vec<u8>, Failure> {
    guarded(|| {
        let base = restore(acknowledged)?.transact().state_vector();
        Ok(restore(state)?.transact().encode_state_as_update_v1(&base))
    })
}

/// Whether `offered` already holds every insert and delete in `state`.
/// A room checkpoint replaces the history, so a device checks this before it
/// treats the checkpoint as everything the server has.
///
/// # Errors
/// Rejects invalid Yrs state.
#[uniffi::export]
pub fn live_covers(offered: &[u8], state: &[u8]) -> Result<bool, Failure> {
    let doc = restore(offered)?;
    let before = doc.transact().snapshot();
    if !state.is_empty() {
        apply(&doc, state)?;
    }
    Ok(doc.transact().snapshot() == before)
}

// Native selections and Yrs item clocks count UTF-16 code units.
fn cursor_doc(state: &[u8]) -> Result<Doc, Failure> {
    let doc = Doc::with_options(Options {
        offset_kind: OffsetKind::Utf16,
        ..Options::default()
    });
    doc.get_or_insert_text("body");
    apply(&doc, state)?;
    Ok(doc)
}

/// Anchor a native caret to the preceding item so it follows concurrent edits.
///
/// # Errors
/// Rejects invalid state or offsets outside the text.
#[uniffi::export]
pub fn live_anchor(state: &[u8], offset: u32) -> Result<Vec<u8>, Failure> {
    guarded(|| {
        let doc = cursor_doc(state)?;
        let text = doc.get_or_insert_text("body");
        let txn = doc.transact();
        if offset <= text.len(&txn)
            && let Some(anchor) = text.sticky_index(&txn, offset, Assoc::Before)
        {
            return Ok(anchor.encode_v1());
        }
        Err(Failure::Invalid {
            reason: format!("invalid cursor offset {offset}"),
        })
    })
}

/// Resolve a caret, hiding it until its referenced edit arrives.
///
/// # Errors
/// Rejects invalid state or malformed anchors.
#[uniffi::export]
pub fn live_offset(state: &[u8], anchor: &[u8]) -> Result<Option<u32>, Failure> {
    guarded(|| {
        let doc = cursor_doc(state)?;
        let pos = StickyIndex::decode_v1(anchor).map_err(|e| Failure::Invalid {
            reason: e.to_string(),
        })?;
        Ok(pos.get_offset(&doc.transact()).map(|p| p.index))
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{edit, merge};

    #[test]
    fn concurrent_unicode_edits_and_relative_carets() -> Result<(), Failure> {
        let a = live_seed("a🪨b");
        let b = live_seed("a🪨b");
        assert_eq!(a.bytes, b.bytes);
        let anchor = live_anchor(&a.bytes, 3)?;
        assert_eq!(live_offset(&b.bytes, &anchor)?, Some(3));
        let left = edit(&a.bytes, "漢a🪨b", "")?;
        let right = edit(&b.bytes, "a🪨b!", "")?;
        let delta = live_delta(&left.bytes, &a.bytes)?;
        let combined = merge(&right.bytes, &delta)?;
        assert_eq!(combined.body, "漢a🪨b!");
        assert_eq!(live_offset(&combined.bytes, &anchor)?, Some(4));
        assert_eq!(merge(&combined.bytes, &delta)?.body, combined.body);
        assert_eq!(
            merge(&left.bytes, &live_delta(&right.bytes, &b.bytes)?)?.body,
            combined.body
        );
        let empty = live_seed("");
        assert_eq!(
            live_offset(&empty.bytes, &live_anchor(&empty.bytes, 0)?)?,
            Some(0)
        );
        Ok(())
    }

    #[test]
    fn a_checkpoint_covers_only_what_it_contains() -> Result<(), Failure> {
        let seed = live_seed("one two three");
        let mut left = edit(&seed.bytes, "one 2 three", "")?;
        let right = edit(&seed.bytes, "one two three four", "")?;
        // Many rounds of inserts and deletes from both sides, as a real room
        // accumulates before a checkpoint.
        let mut all = merge(&left.bytes, &right.bytes)?;
        for round in 0..40 {
            let body = if round % 2 == 0 {
                format!("{} +{round}", all.body)
            } else {
                all.body.replacen("one", "", 1) + "one"
            };
            left = edit(&all.bytes, &body, "")?;
            all = merge(&all.bytes, &live_delta(&left.bytes, &all.bytes)?)?;
        }
        let empty = live_seed("");
        let checkpoint = merge(&empty.bytes, &all.bytes)?;
        assert!(live_covers(&checkpoint.bytes, &all.bytes)?);
        assert!(live_covers(&checkpoint.bytes, &seed.bytes)?);
        assert!(live_covers(&checkpoint.bytes, &right.bytes)?);
        assert!(live_covers(&checkpoint.bytes, &[])?);
        // A checkpoint that lacks an insert, or only a delete, does not cover it.
        assert!(!live_covers(&right.bytes, &all.bytes)?);
        let deleted = edit(&all.bytes, &all.body[1..], "")?;
        assert!(!live_covers(&all.bytes, &deleted.bytes)?);
        assert!(live_covers(&deleted.bytes, &all.bytes)?);
        // An update whose dependencies are missing holds nothing usable yet.
        let partial = merge(&empty.bytes, &live_delta(&deleted.bytes, &all.bytes)?)?;
        assert!(!live_covers(&partial.bytes, &seed.bytes)?);
        assert!(live_covers(&empty.bytes, &[]).is_ok());
        Ok(())
    }
}

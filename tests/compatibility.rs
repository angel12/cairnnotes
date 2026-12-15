//! Replicas must survive a round trip through installs still on yrs 0.25.
//! yrs 0.28 defaults to 53-bit client IDs, which 0.25 truncates to 32 bits;
//! without the `small-client` feature an untouched round trip duplicated
//! the document body (found in review of PR #54).
use cairn::{edit, merge};
use yrs_025::{
    Doc, GetString, ReadTxn, StateVector, Text, Transact, Update, updates::decoder::Decode,
};

/// Decode and re-encode with yrs 0.25, as an older app would when syncing.
fn through_old(bytes: &[u8]) -> Vec<u8> {
    let doc = Doc::new();
    doc.transact_mut()
        .apply_update(Update::decode_v1(bytes).unwrap())
        .unwrap();
    let txn = doc.transact();
    txn.encode_state_as_update_v1(&StateVector::default())
}

#[test]
fn new_replicas_round_trip_through_yrs_025() {
    for body in ["abc", "Camp 🌲 by the 山 lake", ""] {
        let replica = edit(&[], body, "Note.md").unwrap();
        let old = through_old(&replica.bytes);
        assert_eq!(merge(&replica.bytes, &old).unwrap().body, body);
        assert_eq!(merge(&old, &replica.bytes).unwrap().body, body);
        assert_eq!(merge(&[], &old).unwrap().body, body);
    }
}

#[test]
fn old_and_new_edits_merge_once() {
    let origin = edit(&[], "camp", "Note.md").unwrap();
    let new = edit(&origin.bytes, "camp 🌲", "Note.md").unwrap();
    // An older install appends its own text to the same origin.
    let doc = Doc::new();
    doc.transact_mut()
        .apply_update(Update::decode_v1(&through_old(&origin.bytes)).unwrap())
        .unwrap();
    let text = doc.get_or_insert_text("body");
    {
        let mut txn = doc.transact_mut();
        text.insert(&mut txn, 0, "lake ");
    }
    let old = doc
        .transact()
        .encode_state_as_update_v1(&StateVector::default());
    assert_eq!(text.get_string(&doc.transact()), "lake camp");
    assert_eq!(merge(&new.bytes, &old).unwrap().body, "lake camp 🌲");
    assert_eq!(merge(&old, &new.bytes).unwrap().body, "lake camp 🌲");
}

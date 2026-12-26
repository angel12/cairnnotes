//! Large edits through the CRDT replica and the three-way Markdown merge:
//! pastes, rewrites and concurrent changes must stay fast, converge, and
//! reach the same outcome on every device.
use cairn::{edit, merge, merge_markdown};
use std::time::{Duration, Instant};

/// Deterministic pseudo-random prose with lines, multibyte characters and
/// repeated words, so diffs have both long matches and scattered changes.
fn prose(seed: u64, bytes: usize) -> String {
    const WORDS: [&str; 12] = [
        "camp", "lake", "trail", "山", "🌲", "sunrise", "pack", "map", "north", "Café", "ridge",
        "\n",
    ];
    let mut state = seed;
    let mut text = String::new();
    while text.len() < bytes {
        state = state
            .wrapping_mul(6_364_136_223_846_793_005)
            .wrapping_add(1_442_695_040_888_963_407);
        text.push_str(WORDS[(state >> 33) as usize % WORDS.len()]);
        text.push(' ');
    }
    text
}

/// Lines in a vocabulary `prose` never uses, so a diff cannot align them.
fn pasted(lines: usize) -> String {
    (0..lines).map(|i| format!("PASTE-{i}\n")).collect()
}

/// Insert a marker after every `every`-th word.
fn sprinkle(text: &str, every: usize, marker: &str) -> String {
    text.split(' ')
        .enumerate()
        .map(|(i, w)| {
            if i % every == 0 {
                format!("{w}{marker}")
            } else {
                w.to_owned()
            }
        })
        .collect::<Vec<_>>()
        .join(" ")
}

/// Before grouping, each character was its own yrs operation and each
/// operation walked the item list: pasting 100 KB took about 108 s and
/// deleting it about 116 s in a debug build.
#[test]
fn large_pastes_and_rewrites_finish_quickly() {
    let note = prose(1, 2_000);
    let base = edit(&[], &note, "Note.md").unwrap();
    let at = note.floor_char_boundary(1_000);
    let with_paste = format!("{}{}{}", &note[..at], prose(2, 400_000), &note[at..]);
    let started = Instant::now();
    let after_paste = edit(&base.bytes, &with_paste, "Note.md").unwrap();
    assert_eq!(after_paste.body, with_paste);
    let rewritten = prose(3, 400_000);
    let after_rewrite = edit(&after_paste.bytes, &rewritten, "Note.md").unwrap();
    assert_eq!(after_rewrite.body, rewritten);
    let cleared = edit(&after_rewrite.bytes, "", "Note.md").unwrap();
    assert_eq!(cleared.body, "");
    assert_eq!(merge(&[], &cleared.bytes).unwrap().body, "");
    assert_eq!(merge(&[], &after_rewrite.bytes).unwrap().body, rewritten);
    let elapsed = started.elapsed();
    assert!(elapsed < Duration::from_secs(15), "took {elapsed:?}");
}

/// Two replicas edit the same large note concurrently, one sprinkling small
/// changes and one pasting and deleting whole blocks; both merge orders reach
/// the same text, and that text keeps every independent change.
#[test]
fn large_concurrent_edits_converge() {
    let note = prose(4, 60_000);
    let origin = edit(&[], &note, "Note.md").unwrap();
    let left_body = sprinkle(&note, 40, "·L");
    let (keep, resume) = (
        note.floor_char_boundary(20_000),
        note.floor_char_boundary(30_000),
    );
    let block = pasted(500);
    let right_body = format!("{block}{}{}", &note[..keep], &note[resume..]);
    let left = edit(&origin.bytes, &left_body, "Note.md").unwrap();
    let right = edit(&origin.bytes, &right_body, "Note.md").unwrap();
    let ab = merge(&left.bytes, &right.bytes).unwrap();
    let ba = merge(&right.bytes, &left.bytes).unwrap();
    assert_eq!(ab.body, ba.body);
    // Left only inserted markers and right never wrote one, so the merge is
    // exactly right's text plus every one of left's markers, including those
    // inside the block right deleted.
    assert_eq!(ab.body.replace("·L", ""), right_body);
    assert_eq!(
        ab.body.matches("·L").count(),
        left_body.matches("·L").count()
    );
    // Merging again is idempotent.
    assert_eq!(merge(&ab.bytes, &left.bytes).unwrap().body, ab.body);
    assert_eq!(merge(&ab.bytes, &right.bytes).unwrap().body, ab.body);
}

/// A rewrite too different to diff within the budget is applied as one
/// replacement of the unresolved range: still exact, still convergent.
#[test]
fn over_budget_rewrites_stay_exact_and_converge() {
    let note = prose(6, 300_000);
    let origin = edit(&[], &note, "Note.md").unwrap();
    let rewritten = prose(7, 300_000);
    let left = edit(&origin.bytes, &rewritten, "Note.md").unwrap();
    assert_eq!(left.body, rewritten);
    let right = edit(&origin.bytes, &format!("{note}appended"), "Note.md").unwrap();
    let ab = merge(&left.bytes, &right.bytes).unwrap();
    let ba = merge(&right.bytes, &left.bytes).unwrap();
    assert_eq!(ab.body, ba.body);
    assert!(ab.body.contains("appended"));
}

/// Hundreds of scattered changes in a long note are too many for the character
/// diff. The word diff that replaces it must still leave unchanged words in
/// place, so a peer's insert beside one of them stays beside it.
#[test]
fn scattered_edits_in_a_long_note_keep_concurrent_inserts_in_place() {
    let words: Vec<String> = (0..20_000).map(|i| format!("w{i:05}")).collect();
    let origin = edit(&[], &words.join(" "), "Note.md").unwrap();
    let peer = edit(
        &origin.bytes,
        &origin.body.replace("w10000", "w10000 QQ"),
        "Note.md",
    )
    .unwrap();
    for (every, word) in [(50, "ZZ"), (40, "ZZZZ"), (20, "Z")] {
        let mut changed = words.clone();
        for i in (1..changed.len()).step_by(every) {
            changed[i] = word.to_owned();
        }
        let body = changed.join(" ");
        let local = edit(&origin.bytes, &body, "Note.md").unwrap();
        assert_eq!(local.body, body);
        let ab = merge(&local.bytes, &peer.bytes).unwrap();
        let ba = merge(&peer.bytes, &local.bytes).unwrap();
        assert_eq!(ab.body, ba.body);
        assert!(ab.body.contains("w10000 QQ "), "every {every}");
        assert_eq!(ab.body.len(), body.len() + 3, "every {every}");
    }
    // Replacing a word throughout changes thousands of words and moves none.
    let lines: Vec<String> = (0..2_000)
        .map(|i| format!("line {i} the lake is calm and the lake is wide {i}"))
        .collect();
    let note = lines.join("\n");
    let origin = edit(&[], &note, "Note.md").unwrap();
    let peer = edit(
        &origin.bytes,
        &note.replace("line 1000 the", "line 1000 QQ the"),
        "Note.md",
    )
    .unwrap();
    let body = note.replace("lake", "LAKE");
    let local = edit(&origin.bytes, &body, "Note.md").unwrap();
    assert_eq!(local.body, body);
    let ab = merge(&local.bytes, &peer.bytes).unwrap();
    assert_eq!(ab.body, merge(&peer.bytes, &local.bytes).unwrap().body);
    assert_eq!(ab.body, body.replace("line 1000 the", "line 1000 QQ the"));
}

/// Issue #81: every `edit` call writes with a fresh yrs client ID, so each
/// call adds a client entry to the replica even when the text barely grows.
/// This pins the measured cost (about 16 bytes per call) so a change in
/// either direction is noticed. Swift compacts replicas well before the
/// 1 MB payload limit.
#[test]
fn replica_growth_per_edit_call_is_bounded() {
    let mut body = String::from("# Note\n");
    let mut state = edit(&[], &body, "Note.md").unwrap().bytes;
    let start = state.len();
    let calls = 1_000;
    for i in 0..calls {
        body.push(char::from(b'a' + (i % 26) as u8));
        state = edit(&state, &body, "Note.md").unwrap().bytes;
    }
    let per_call = (state.len() - start - calls) / calls;
    assert!(
        (8..=24).contains(&per_call),
        "{per_call} bytes of metadata per edit call"
    );
}

#[test]
fn adjacent_markdown_edits_must_preserve_word_boundaries() {
    for (base, left, right, expected) in [
        ("Meet at 3\n", "Meet at 3", "Meet at 3\n0 people\n", None),
        ("山\r\n", "山", "山\r\n道", None),
        (
            "Meet at 3\n",
            "Meet at 3 ",
            "Meet at 3\n0 people\n",
            Some("Meet at 3 0 people\n"),
        ),
        ("one two", "new two", "one\ttwo", Some("new\ttwo")),
    ] {
        for (a, b) in [(left, right), (right, left)] {
            assert_eq!(
                merge_markdown(base, a, b).as_deref(),
                expected,
                "{a:?} + {b:?}"
            );
        }
    }
}

/// Issue #85: the word diffs in `merge_markdown` used a 200 ms deadline, so a
/// large note merged on a fast device and became a conflict copy on a slow
/// one. With a work budget the outcome depends only on the three versions:
/// scattered edits on a large note always merge, and a pair of rewrites
/// always keeps a conflict copy, however long either takes.
#[test]
fn large_markdown_merges_do_not_depend_on_speed() {
    let base = prose(8, 300_000);
    let lines: Vec<&str> = base.split('\n').collect();
    let mark = |every: usize, at: usize, tag: &str| {
        lines
            .iter()
            .enumerate()
            .map(|(i, l)| {
                if i % every == at {
                    format!("{l}{tag}")
                } else {
                    (*l).to_owned()
                }
            })
            .collect::<Vec<_>>()
            .join("\n")
    };
    let local = mark(10, 0, " local");
    let remote = mark(10, 5, " remote");
    let merged = merge_markdown(&base, &local, &remote).expect("scattered edits merge");
    assert_eq!(
        merged.matches(" local").count(),
        local.matches(" local").count()
    );
    assert_eq!(
        merged.matches(" remote").count(),
        remote.matches(" remote").count()
    );
    assert_eq!(merged.replace(" local", "").replace(" remote", ""), base);
    let first = prose(9, 300_000);
    let second = prose(10, 300_000);
    assert_eq!(merge_markdown(&base, &first, &second), None);
}

//! Property tests over everything that reads shared-folder input.
//!
//! Shared folders deliver files and sync updates from other people. None of
//! these entry points may panic, hang or allocate without bound on hostile
//! input. Raise PROPTEST_CASES to search harder (CI uses a larger value).
mod common;

use cairn::{
    BaseInput, CanvasChange, base_table, base_views, edit, edit_canvas, index_note, inspect_canvas,
    live_anchor, live_delta, live_offset, live_seed, markdown_spans, markdown_tables, merge,
    merge_markdown, note_links, resolve, resolve_asset,
};
use common::move_card;
use proptest::prelude::*;

/// Every listed task points at the marker the editor would toggle.
fn assert_tasks_match_spans(source: &str) {
    let tasks: Vec<_> = cairn::note_tasks(source)
        .iter()
        .map(|task| (task.marker, task.checked))
        .collect();
    let spans: Vec<_> = markdown_spans(source)
        .iter()
        .filter_map(|span| match span.style {
            cairn::MarkdownStyle::Task { checked } => Some((span.start, checked)),
            _ => None,
        })
        .collect();
    assert_eq!(tasks, spans);
}

/// Text weighted toward Markdown syntax, link brackets and multibyte characters.
fn markdownish() -> impl Strategy<Value = String> {
    let piece = prop_oneof![
        Just("[[".to_owned()),
        Just("]]".to_owned()),
        Just("![[".to_owned()),
        Just("|".to_owned()),
        Just("#".to_owned()),
        Just("*".to_owned()),
        Just("**".to_owned()),
        Just("`".to_owned()),
        Just("```".to_owned()),
        Just("==".to_owned()),
        Just("%%".to_owned()),
        Just("%%🌲%%".to_owned()),
        Just("<div>".to_owned()),
        Just("~~".to_owned()),
        Just("---\n".to_owned()),
        Just("\n".to_owned()),
        Just("- [ ] ".to_owned()),
        Just("> ".to_owned()),
        Just("\\".to_owned()),
        Just("../".to_owned()),
        Just("🌲".to_owned()),
        Just("👩‍👩‍👧".to_owned()),
        Just("山".to_owned()),
        Just("e\u{301}".to_owned()),
        Just("\u{200f}".to_owned()),
        Just("\u{feff}".to_owned()),
        "[a-z ]{0,6}",
        any::<char>().prop_map(String::from),
    ];
    prop::collection::vec(piece, 0..64).prop_map(|parts| parts.concat())
}

/// Bodies built from a multibyte alphabet, so diffs land next to and between
/// multibyte sequences.
fn unicode_body() -> impl Strategy<Value = String> {
    let alphabet = prop_oneof![
        Just('a'),
        Just(' '),
        Just('\n'),
        Just('é'),
        Just('山'),
        Just('🌲'),
        Just('\u{301}'),
        Just('\u{200d}'),
        Just('👩'),
    ];
    prop::collection::vec(alphabet, 0..48).prop_map(|c| c.into_iter().collect())
}

fn utf16_len(s: &str) -> u64 {
    s.encode_utf16().count() as u64
}

fn position(source: &str) -> (i32, i32) {
    let scene = inspect_canvas(source).unwrap();
    let card = &scene.cards[0];
    (card.x, card.y)
}

proptest! {
    #[test]
    fn edit_rounds_keep_multibyte_bodies_exact(rounds in prop::collection::vec(unicode_body(), 1..8)) {
        let mut state = Vec::new();
        for body in &rounds {
            let replica = edit(&state, body, "Note.md").unwrap();
            prop_assert_eq!(&replica.body, body);
            // The encoded state alone reproduces the body.
            prop_assert_eq!(&merge(&[], &replica.bytes).unwrap().body, body);
            state = replica.bytes;
        }
    }

    #[test]
    fn concurrent_multibyte_edits_converge(
        base in unicode_body(),
        left in unicode_body(),
        right in unicode_body(),
    ) {
        let origin = edit(&[], &base, "Note.md").unwrap();
        let a = edit(&origin.bytes, &left, "Note.md").unwrap();
        let b = edit(&origin.bytes, &right, "Note.md").unwrap();
        let ab = merge(&a.bytes, &b.bytes).unwrap();
        let ba = merge(&b.bytes, &a.bytes).unwrap();
        prop_assert_eq!(&ab.body, &ba.body);
        // Merged text is valid UTF-8 built only from the inputs' characters.
        for c in ab.body.chars() {
            prop_assert!(base.contains(c) || left.contains(c) || right.contains(c));
        }
    }

    #[test]
    fn merge_rejects_or_accepts_arbitrary_bytes(
        bytes in prop::collection::vec(any::<u8>(), 0..512),
    ) {
        let seed = edit(&[], "seed 🌲", "Note.md").unwrap();
        let _ = merge(&seed.bytes, &bytes);
        let _ = merge(&[], &bytes);
        let _ = edit(&bytes, "body", "Note.md");
    }

    #[test]
    fn merge_survives_corrupted_real_updates(
        flips in prop::collection::vec((any::<prop::sample::Index>(), any::<u8>()), 1..6),
    ) {
        let seed = edit(&[], "camp 山 🌲", "Note.md").unwrap();
        let mut bytes = edit(&seed.bytes, "camp at the lake 山 🌲", "Lake.md").unwrap().bytes;
        for (at, value) in flips {
            let i = at.index(bytes.len());
            bytes[i] = value;
        }
        let _ = merge(&seed.bytes, &bytes);
    }

    #[test]
    fn live_cursors_reject_or_accept_arbitrary_bytes(
        state in prop::collection::vec(any::<u8>(), 0..512),
        anchor in prop::collection::vec(any::<u8>(), 0..64),
        offset in any::<u32>(),
    ) {
        let seed = live_seed("seed 🌲 camp");
        let real = live_anchor(&seed.bytes, 3).unwrap();
        let _ = live_delta(&state, &seed.bytes);
        let _ = live_delta(&seed.bytes, &state);
        let _ = live_anchor(&state, offset);
        let _ = live_offset(&state, &real);
        let _ = live_offset(&seed.bytes, &anchor);
        let _ = live_offset(&state, &anchor);
    }

    #[test]
    fn live_cursors_survive_corrupted_real_input(
        flips in prop::collection::vec((any::<prop::sample::Index>(), any::<u8>()), 1..6),
        anchor_flips in prop::collection::vec((any::<prop::sample::Index>(), any::<u8>()), 1..3),
    ) {
        let seed = live_seed("camp 山 🌲");
        let mut bytes = edit(&seed.bytes, "camp at the lake 山 🌲", "Lake.md").unwrap().bytes;
        let mut anchor = live_anchor(&bytes, 7).unwrap();
        for (at, value) in flips {
            let i = at.index(bytes.len());
            bytes[i] = value;
        }
        for (at, value) in anchor_flips {
            let i = at.index(anchor.len());
            anchor[i] = value;
        }
        let _ = live_delta(&bytes, &seed.bytes);
        let _ = live_delta(&seed.bytes, &bytes);
        let _ = live_anchor(&bytes, 7);
        let _ = live_offset(&bytes, &anchor);
        let _ = live_offset(&seed.bytes, &anchor);
    }

    #[test]
    fn canvas_edits_survive_damaged_files(
        flips in prop::collection::vec((any::<prop::sample::Index>(), prop::sample::select(vec![
            "", "{", "}", "[", "]", ",", ":", "\"", "\\", "null", "1.5", "-", "\n\t", "\"id\"", "🌲",
        ])), 0..4),
        x in -20_000_000i32..20_000_000,
    ) {
        let mut source = String::from(concat!(
            "{\n\t\"nodes\":[\n",
            "\t\t{\"id\":\"a\",\"type\":\"text\",\"text\":\"山 🌲\",\"x\":1,\"y\":2,\"width\":50,\"height\":50},\n",
            "\t\t{\"id\":\"b\",\"type\":\"group\",\"label\":\"L\",\"x\":-5,\"y\":0,\"width\":90,\"height\":9.5}\n",
            "\t],\n\t\"edges\":[\n",
            "\t\t{\"id\":\"w\",\"fromNode\":\"a\",\"toNode\":\"b\",\"label\":\"x\"}\n",
            "\t]\n}",
        ));
        for (at, text) in flips {
            let mut i = at.index(source.len() + 1);
            while !source.is_char_boundary(i) {
                i -= 1;
            }
            source.insert_str(i, text);
        }
        let Ok(scene) = inspect_canvas(&source) else {
            return Ok(());
        };
        let mut changes = vec![
            CanvasChange::Remove { id: "w".into() },
            CanvasChange::Remove { id: "a".into() },
            CanvasChange::Insert { id: "n".into(), kind: "text".into(), content: "\"q\"".into(), x, y: 0 },
            CanvasChange::Connect { id: "v".into(), source: "a".into(), target: "b".into(), label: String::new() },
        ];
        for card in &scene.cards {
            changes.push(CanvasChange::Move { id: card.id.clone(), x, y: -x });
            changes.push(CanvasChange::Update { id: card.id.clone(), content: "c".into(), width: 20, height: 30 });
        }
        for change in changes {
            if let Ok(output) = edit_canvas(&source, change) {
                prop_assert!(inspect_canvas(&output).is_ok());
            }
        }
        if let Some(card) = scene.cards.first() {
            let away = move_card(&source, &card.id, 7, 8);
            prop_assert_eq!(position(&away), (7, 8));
            let back = move_card(&away, &card.id, card.x, card.y);
            prop_assert_eq!(position(&back), (card.x, card.y));
        }
    }

    #[test]
    fn canvas_integer_moves_restore_exact_bytes(x in -9_999_999i32..10_000_000, y in -9_999_999i32..10_000_000) {
        let source = format!(r#"{{"nodes":[{{"id":"a", "type":"text","text":"山 🌲","x": {x},"y": {y},"width":50,"height":9.5}}]}}"#);
        let away = move_card(&source, "a", x + 1, y - 1);
        prop_assert_eq!(position(&away), (x + 1, y - 1));
        prop_assert_eq!(move_card(&away, "a", x, y), source);
    }

    #[test]
    fn canvas_fractional_moves_restore_displayed_position(x in 0i32..10_000_000, y in 0i32..10_000_000) {
        let source = format!(r#"{{"nodes":[{{"id":"a","type":"text","text":"山","x":{x}.5,"y":-{y}.5,"width":50,"height":50}}]}}"#);
        let original = (x + 1, -y - 1);
        prop_assert_eq!(position(&source), original);
        let away = move_card(&source, "a", 0, 0);
        prop_assert_eq!(position(&away), (0, 0));
        prop_assert_eq!(position(&move_card(&away, "a", original.0, original.1)), original);
    }

    #[test]
    fn markdown_spans_stay_inside_the_text(source in markdownish()) {
        let total = utf16_len(&source);
        for point in cairn::note_structure(&source) {
            prop_assert!(point.start <= point.body && point.body <= point.end && point.end <= total);
        }
        for span in markdown_spans(&source) {
            prop_assert!(span.start.checked_add(span.length).is_some_and(|end| end <= total));
        }
    }

    #[test]
    fn markdown_cell_fragments_fit_the_byte_limit(source in markdownish(), size in 4080usize..4100) {
        let input = format!("| h |\n|---|\n| {}{source} |\n", "x".repeat(size));
        let result = markdown_tables(&input);
        let cell = &result.tables[0][1][0];
        prop_assert!((size.min(4093)..=4096).contains(&cell.len()));
    }

    #[test]
    fn due_dates_only_add_a_date(source in markdownish(), code in markdownish()) {
        let source = format!("- [ ] {source}\n  {code}\n- [x] `{code}` ☕ {source}");
        let apply = |source: &str, marker, due: Option<&str>| {
            let edit = cairn::set_task_due(source, marker, due.map(Into::into)).ok()?;
            let mut units: Vec<u16> = source.encode_utf16().collect();
            let start = edit.start as usize;
            units.splice(start..start + edit.length as usize, edit.text.encode_utf16());
            Some(String::from_utf16(&units).unwrap())
        };
        for task in cairn::note_tasks(&source).iter().filter(|t| t.due.is_none()) {
            let Some(dated) = apply(&source, task.marker, Some("2027-01-08")) else { continue };
            prop_assert_eq!(dated.replacen(" 📅 2027-01-08", "", 1), source.as_str());
            let removed = apply(&dated, task.marker, None);
            prop_assert_eq!(removed.as_deref(), Some(source.as_str()));
            let targets = |s: &str| {
                let links = note_links(s).into_iter().map(|l| (l.target, l.embed));
                (links.collect::<Vec<_>>(), index_note(s).inline_tags)
            };
            prop_assert_eq!(targets(&dated), targets(&source));
        }
    }

    #[test]
    fn links_and_resolution_never_escape(source in markdownish(), link in markdownish()) {
        let notes = vec!["A.md".to_owned(), "Folder/B.md".to_owned(), "Folder/Deep/C.md".to_owned()];
        let _ = note_links(&source);
        let _ = index_note(&source);
        assert_tasks_match_spans(&source);
        for found in [
            resolve(&notes, "Folder/B.md", &link),
            resolve_asset(&notes, "Folder/B.md", &link),
        ]
        .into_iter()
        .flatten()
        {
            prop_assert!(notes.contains(&found), "resolved outside the vault: {found}");
        }
    }

    #[test]
    fn three_way_merge_is_symmetric_and_preserves_uncontested_edits(base in markdownish(), local in markdownish(), remote in markdownish()) {
        prop_assert_eq!(merge_markdown(&base, &local, &remote), merge_markdown(&base, &remote, &local));
        prop_assert_eq!(merge_markdown(&base, &base, &remote), Some(remote));
        prop_assert_eq!(merge_markdown(&base, &local, &base), Some(local.clone()));
        prop_assert_eq!(merge_markdown(&base, &local, &local), Some(local));
    }

    #[test]
    fn bases_reject_or_render_arbitrary_yaml(source in markdownish(), header in markdownish()) {
        let _ = base_views(&source);
        let inputs = vec![BaseInput { path: "A.md".into(), header, tags: vec![] }];
        let _ = base_table(&source, inputs, 0);
    }
}

#[test]
fn markdown_tables_stop_at_the_limit() {
    for count in [99usize, 100, 101] {
        let source = "| a |\n|---|\n| b |\n\n".repeat(count);
        let result = markdown_tables(&source);
        assert_eq!(result.tables.len(), count.min(100));
        assert_eq!(result.notices.is_empty(), count <= 100);
    }
}

/// Regressions found by the property tests above.
#[test]
fn found_by_fuzzing() {
    // A code span inside a wikilink whose backtick runs differ in length.
    let source = "![[`|```🌲`==]]";
    let total = utf16_len(source);
    assert!(
        markdown_spans(source)
            .iter()
            .all(|s| s.start + s.length <= total)
    );
}

/// One large anchored scalar replayed many times, near each input cap:
/// small input, linear but large expansion.
#[test]
fn linear_alias_floods_are_refused() {
    let flood = |total: usize, scalar: usize| {
        let mut source = format!("a: &s {}\nb: [", "x".repeat(scalar));
        let copies = (total - scalar - 16) / 4;
        source.push_str(&vec!["*s"; copies].join(", "));
        source.push_str("]\n");
        source
    };
    // .base definitions are capped at 256 KiB.
    let definition = flood(250_000, 128 * 1024);
    assert!(base_views(&definition).is_err());
    // Frontmatter headers are capped at 64 KiB; a refused header skips the row.
    let header = flood(60_000, 32 * 1024);
    let inputs = vec![BaseInput {
        path: "A.md".into(),
        header,
        tags: vec![],
    }];
    let result = base_table("views:\n  - type: table\n", inputs, 0).unwrap();
    assert!(result.rows.is_empty());
    assert!(!result.notices.is_empty());
}

/// A few bytes declaring billions of clients made yrs reserve gigabytes.
#[test]
fn huge_declared_client_counts_are_refused_quickly() {
    let started = std::time::Instant::now();
    for count in [0x7fff_ffffu32, 0x00ff_ffff, 1 << 20] {
        let mut bytes = Vec::new();
        let mut n = count;
        loop {
            let byte = (n & 0x7f) as u8;
            n >>= 7;
            bytes.push(if n == 0 { byte } else { byte | 0x80 });
            if n == 0 {
                break;
            }
        }
        bytes.extend_from_slice(&[1, 1, 0, 0]);
        assert!(merge(&[], &bytes).is_err());
    }
    assert!(started.elapsed() < std::time::Duration::from_secs(1));
}

/// Nested and unterminated wikilinks, deep emphasis and bracket floods.
#[test]
fn pathological_markdown_finishes() {
    let cases = [
        "[[".repeat(50_000),
        "[[a|[[b|[[c]]]]]]".repeat(5_000),
        "*".repeat(100_000),
        "**a".repeat(30_000),
        format!("{}{}", "> ".repeat(5_000), "deep"),
        "![[🌲#^".repeat(20_000),
        "|".repeat(100_000),
        format!("---\n{}\n---\n", "k: v\n".repeat(20_000)),
        format!("# {}\n{}", "é".repeat(60_000), "- [ ] a\n".repeat(8_000)),
    ];
    let started = std::time::Instant::now();
    for source in &cases {
        let total = utf16_len(source);
        assert!(
            markdown_spans(source)
                .iter()
                .all(|s| s.start + s.length <= total)
        );
        let _ = markdown_tables(source);
        let _ = note_links(source);
        let _ = index_note(source);
        // A heading is copied into every task below it, so it must stay short.
        assert!(
            cairn::note_tasks(source)
                .iter()
                .all(|t| t.heading.len() <= 400)
        );
    }
    assert!(started.elapsed() < std::time::Duration::from_secs(20));
}

/// A corrupted replica on which yrs overflows while integrating (debug
/// builds, which the apps link). Found by fuzzing; the live cursor functions
/// panicked through UniFFI instead of reporting an invalid replica.
#[test]
fn live_cursors_report_yrs_panics_as_invalid() {
    let corrupted: &[u8] = &[
        2, 2, 241, 213, 220, 209, 12, 0, 168, 210, 174, 183, 155, 1, 0, 1, 119, 7, 76, 97, 107,
        101, 46, 109, 100, 196, 210, 174, 183, 155, 1, 5, 210, 174, 183, 155, 1, 6, 12, 97, 116,
        32, 116, 104, 101, 32, 108, 97, 107, 101, 32, 3, 210, 174, 118, 155, 1, 0, 33, 1, 4, 109,
        101, 116, 97, 4, 110, 97, 109, 101, 1, 4, 1, 4, 98, 111, 100, 121, 5, 99, 97, 109, 112, 32,
        132, 210, 174, 183, 155, 1, 5, 8, 229, 177, 177, 32, 240, 159, 140, 178, 247, 210, 227,
        183, 155, 1, 1, 0, 1,
    ];
    let seed = live_seed("camp");
    let anchor = live_anchor(&seed.bytes, 2).unwrap();
    let results = [
        live_delta(corrupted, &[]).map(drop),
        live_delta(&seed.bytes, corrupted).map(drop),
        live_anchor(corrupted, 1).map(drop),
        live_offset(corrupted, &anchor).map(drop),
    ];
    if cfg!(debug_assertions) {
        assert!(results.iter().all(Result::is_err));
    }
}

/// pulldown-cmark pads every row of a table to its header width before any
/// event reaches the cell limit, including tables inside blockquotes and
/// list items. A 1 MB note of wide quoted tables took seconds and gigabytes.
#[test]
fn nested_table_floods_finish() {
    let containers = [
        ("> ", "> "),
        (">", ">"),
        ("> > ", "> > "),
        ("- ", "  "),
        ("1. ", "   "),
        ("> - ", ">   "),
        ("- > ", "  > "),
    ];
    for (first, rest) in containers {
        let mut source = String::new();
        while source.len() < 1_000_000 {
            source.push_str(&format!("{first}{}|\n", "|h".repeat(500)));
            source.push_str(&format!("{rest}{}|\n", "|-".repeat(500)));
            for _ in 0..520 {
                source.push_str(&format!("{rest}x\n"));
            }
            source.push('\n');
        }
        let started = std::time::Instant::now();
        let result = markdown_tables(&source);
        assert!(result.tables.len() <= 1, "{first:?}");
        assert!(
            result
                .notices
                .iter()
                .any(|n| n.starts_with("Stopped reading")),
            "{first:?}"
        );
        assert!(
            started.elapsed() < std::time::Duration::from_secs(2),
            "{first:?} took {:?}",
            started.elapsed()
        );
    }
}

/// The classic alias bomb, as a base definition and as note frontmatter.
#[test]
fn yaml_alias_bombs_are_refused() {
    let mut bomb = String::from("a0: &a0 [lol, lol, lol, lol, lol, lol, lol, lol, lol]\n");
    for i in 1..12 {
        let refs = vec![format!("*a{}", i - 1); 9].join(", ");
        bomb.push_str(&format!("a{i}: &a{i} [{refs}]\n"));
    }
    let started = std::time::Instant::now();
    assert!(base_views(&bomb).is_err());
    let inputs = vec![BaseInput {
        path: "A.md".into(),
        header: bomb.clone(),
        tags: vec![],
    }];
    let result = base_table("views:\n  - type: table\n", inputs, 0).unwrap();
    assert!(result.rows.is_empty() || !result.notices.is_empty());
    assert!(started.elapsed() < std::time::Duration::from_secs(5));
}

/// Pinning test for issue #43: yrs Text offsets are UTF-8 bytes, matching edit().
#[test]
fn multibyte_edit_rounds_are_exact() {
    let rounds = [
        "Camp by the lake",
        "Camp 🌲 by the lake",
        "Camp 🌲🌲 by the 山 lake",
        "Café 🌲🌲 by the 山 lake",
        "Cafe\u{301} 👩‍👩‍👧 by the 山 lake",
        "\u{200f}שלום Cafe\u{301} 👩‍👩‍👧 山",
        "",
        "🌲",
        "a🌲b山c\u{301}d",
    ];
    let mut state = Vec::new();
    for body in rounds {
        let replica = edit(&state, body, "Camp.md").unwrap();
        assert_eq!(replica.body, body);
        assert_eq!(merge(&[], &replica.bytes).unwrap().body, body);
        state = replica.bytes;
    }
    // Concurrent edits on either side of a multibyte character keep both.
    let origin = edit(&[], "山🌲山", "Camp.md").unwrap();
    let left = edit(&origin.bytes, "x山🌲山", "Camp.md").unwrap();
    let right = edit(&origin.bytes, "山🌲山y", "Camp.md").unwrap();
    assert_eq!(merge(&left.bytes, &right.bytes).unwrap().body, "x山🌲山y");
    let inner = edit(&origin.bytes, "山🌲é山", "Camp.md").unwrap();
    assert_eq!(merge(&left.bytes, &inner.bytes).unwrap().body, "x山🌲é山");
}

/// Text weighted toward inline links, images, escapes and entities nested in
/// each other, for the rename rewriter's destination ranges.
fn linkish() -> impl Strategy<Value = String> {
    let piece = prop_oneof![
        Just("[".to_owned()),
        Just("]".to_owned()),
        Just("![".to_owned()),
        Just("](".to_owned()),
        Just("(".to_owned()),
        Just(")".to_owned()),
        Just("<".to_owned()),
        Just(">".to_owned()),
        Just("[[".to_owned()),
        Just("]]".to_owned()),
        Just("|".to_owned()),
        Just("\\".to_owned()),
        Just("\\|".to_owned()),
        Just("&amp;".to_owned()),
        Just("&#40;".to_owned()),
        Just("\"t\"".to_owned()),
        Just("`".to_owned()),
        Just("> ".to_owned()),
        Just("| ".to_owned()),
        Just(" ".to_owned()),
        Just("\n".to_owned()),
        Just("a.md".to_owned()),
        Just("img.png".to_owned()),
        Just("🌲".to_owned()),
        Just("山".to_owned()),
        Just("e\u{301}".to_owned()),
        "[a-z]{1,4}",
    ];
    prop::collection::vec(piece, 0..48).prop_map(|parts| parts.concat())
}

proptest! {
    /// Issue #72: the rename rewriter replaces destination ranges in reverse
    /// order, so they must be in bounds, on UTF-16 boundaries, inside their
    /// link and pairwise disjoint.
    #[test]
    fn link_destinations_are_disjoint_source_ranges(source in prop_oneof![linkish(), markdownish()]) {
        let utf16: Vec<u16> = source.encode_utf16().collect();
        let boundary = |at: u64| {
            at as usize == utf16.len()
                || (at as usize) < utf16.len() && !(0xDC00..0xE000).contains(&utf16[at as usize])
        };
        let links = note_links(&source);
        prop_assert_eq!(&links, &index_note(&source).links);
        for link in &links {
            let end = link.destination + link.destination_length;
            prop_assert!(end as usize <= utf16.len(), "out of bounds: {:?}", link);
            prop_assert!(boundary(link.destination) && boundary(end), "split pair: {:?}", link);
            prop_assert!(link.destination_length > 0, "empty destination: {:?}", link);
            prop_assert!(
                link.start <= link.destination && end <= link.start + link.length,
                "destination outside its link: {:?}", link
            );
            let text = String::from_utf16(&utf16[link.destination as usize..end as usize]).unwrap();
            if link.wiki || !text.contains(['\\', '&']) {
                prop_assert_eq!(&text, &link.target);
            }
        }
        prop_assert!(links.is_sorted_by_key(|link| link.start), "not in document order: {:?}", links);
        let mut ordered: Vec<_> = links.iter().collect();
        ordered.sort_by_key(|link| link.destination);
        for pair in ordered.windows(2) {
            prop_assert!(
                pair[0].destination + pair[0].destination_length <= pair[1].destination,
                "overlapping destinations: {:?}", links
            );
        }
    }
}

use cairn::{MarkdownStyle, NoteTask, markdown_spans, note_tasks};

fn task(text: &str, checked: bool, marker: u64, depth: u32, heading: &str) -> NoteTask {
    NoteTask {
        text: text.into(),
        checked,
        marker,
        depth,
        heading: heading.into(),
    }
}

#[test]
fn tasks_carry_plain_text_context_and_utf16_markers() {
    let source = "---\ntodo: \"- [ ] yaml\"\n---\n- [ ] ☕🏔 first\n\n# Plan `b`\r\n\r\n1. [x] **Call** [[People/Ana|Ana]] ~~now~~\r\n   next line\r\n   - plain\r\n     - [ ] nested\r\n\r\n> - [X] quoted\n\n```\n- [ ] code\n```\n- [ ]\n";
    let at = |needle: &str| {
        source[..source.find(needle).unwrap()]
            .encode_utf16()
            .count() as u64
    };
    assert_eq!(
        note_tasks(source),
        [
            task("☕🏔 first", false, at("[ ] ☕"), 0, ""),
            task("Call Ana now next line", true, at("[x] **"), 0, "Plan b"),
            task("nested", false, at("[ ] nested"), 2, "Plan b"),
            task("quoted", true, at("[X]"), 0, "Plan b"),
            // An empty checkbox still counts, as it does in the editor.
            task("", false, at("[ ]\n"), 0, "Plan b"),
        ]
    );
}

#[test]
fn loose_items_keep_only_their_first_paragraph() {
    let found = note_tasks("- [ ] One\n\n  More detail\n\n- [x] Two\n\n  > quote\n");
    let texts: Vec<_> = found.iter().map(|t| t.text.as_str()).collect();
    assert_eq!(texts, ["One", "Two"]);
}

/// The parser's own range starts at the extra tabs, not at the bracket.
#[test]
fn tab_indented_markers_point_at_the_bracket() {
    let source = "- \t\t[ ] Pack\n> -\t \t[x] Tent\n";
    let brackets: Vec<_> = source.match_indices('[').map(|(i, _)| i as u64).collect();
    let markers: Vec<_> = note_tasks(source).iter().map(|t| t.marker).collect();
    assert_eq!(markers, brackets);
    let spans: Vec<_> = markdown_spans(source)
        .into_iter()
        .filter(|s| matches!(s.style, MarkdownStyle::Task { .. }))
        .map(|s| (s.start, s.length))
        .collect();
    assert_eq!(spans, [(brackets[0], 3), (brackets[1], 3)]);
}

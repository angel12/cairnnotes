use cairn::{MarkdownStyle, NoteTask, markdown_spans, note_tasks, set_task_due};

fn task(text: &str, checked: bool, marker: u64, depth: u32, heading: &str) -> NoteTask {
    NoteTask {
        text: text.into(),
        checked,
        marker,
        depth,
        heading: heading.into(),
        due: None,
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

fn due(source: &str) -> (String, Option<String>) {
    let task = note_tasks(source).remove(0);
    (task.text, task.due)
}

/// Apply the planned edit to the nth task by UTF-16 offsets, as the apps do.
fn with_due(source: &str, index: usize, date: Option<&str>) -> Result<String, cairn::Failure> {
    let marker = note_tasks(source)[index].marker;
    let edit = set_task_due(source, marker, date.map(Into::into))?;
    let units: Vec<u16> = source.encode_utf16().collect();
    let (start, end) = (edit.start as usize, (edit.start + edit.length) as usize);
    Ok(String::from_utf16(&units[..start]).unwrap()
        + &edit.text
        + &String::from_utf16(&units[end..]).unwrap())
}

#[test]
fn due_dates_follow_the_tasks_plugin_format() {
    let some = |text: &str, date: &str| (text.to_owned(), Some(date.to_owned()));
    for (source, expected) in [
        ("- [ ] Pay 📅 2027-01-08", some("Pay", "2027-01-08")),
        (
            "- [ ] Pay 🗓️2028-02-29 ^bill",
            some("Pay ^bill", "2028-02-29"),
        ),
        (
            "- [x] Pay 🔁 every week 📅 2027-01-08 ⏫ #home/bills ✅ 2027-01-07  \n  later",
            some(
                "Pay 🔁 every week ⏫ #home/bills ✅ 2027-01-07 later",
                "2027-01-08",
            ),
        ),
        ("- [ ] 📅 2027-01-08", some("", "2027-01-08")),
    ] {
        assert_eq!(due(source), expected, "{source}");
    }
    // The plugin trims this invisible character, and stops after 21 tags.
    assert_eq!(
        due("- [ ] Pay 📅 2027-01-08\u{feff}").1.as_deref(),
        Some("2027-01-08")
    );
    for (tags, found) in [(20, true), (21, false)] {
        let source = format!("- [ ] Pay 📅 2027-01-08{}", " #a".repeat(tags));
        assert_eq!(due(&source).1.is_some(), found, "{tags}");
    }
    let long = format!("- [ ] Pay 📅 2027-01-08 #{}", "a".repeat(2000));
    assert_eq!(due(&long).1.as_deref(), Some("2027-01-08"));
    // Words after the date, impossible days, repeats, code and comments are only text.
    for source in [
        "- [ ] Moved from 📅 2027-01-08 to later",
        "- [ ] Pay 📅 2027-02-30",
        "- [ ] Pay 📅 2027-01-08 📅 2027-01-09",
        "- [ ] Pay 📅 2027-01-08 ⛔ blocked by Bob",
        "- [ ] Pay `📅 2027-01-08`",
        "- [ ] Pay\n  📅 2027-01-08",
        "- [ ] Pay `a 📅 2027-01-08\n  b`",
        "- [ ] Pay %% old\n  📅 2027-01-08 %%",
    ] {
        assert_eq!(due(source).1, None, "{source}");
    }
}

#[test]
fn setting_a_due_date_changes_nothing_else() {
    let source = "# ☕\r\n- [ ] One  \r\n  more\r\n- [x] **Two** #tag ^id\r\n  - [ ]\r\n- [ ] End";
    let day = Some("2027-01-08");
    let dated = [
        source.replace("One  ", "One 📅 2027-01-08  "),
        source.replace("#tag ^id", "#tag 📅 2027-01-08 ^id"),
        source.replace("- [ ]\r", "- [ ] 📅 2027-01-08\r"),
        source.to_owned() + " 📅 2027-01-08",
    ];
    for (index, expected) in dated.iter().enumerate() {
        assert_eq!(&with_due(source, index, day).unwrap(), expected);
        // Changing it touches only the digits, and removing it restores the note.
        let moved = with_due(expected, index, Some("2027-12-31")).unwrap();
        assert_eq!(moved, expected.replace("2027-01-08", "2027-12-31"));
        assert_eq!(with_due(&moved, index, None).unwrap(), source);
        assert_eq!(with_due(source, index, None).unwrap(), source);
    }
}

#[test]
fn unsafe_due_date_edits_are_refused() {
    for source in [
        "- [ ] Pay 📅 2027-01-08 📅 2027-01-09",
        "- [ ] Pay 📅 2027-02-30",
        // The end of the line is inside code, a link or a comment, or escapes the break.
        "- [ ] Pay `a\n  b`",
        "- [ ] Pay [the\n  bill](Bill.md)",
        "- [ ] Pay %% note\n  more %%",
        "- [ ] Pay <!-- note\n  more -->",
        "- [ ] Pay\\\n  more",
        // It would join a formula, break a table or turn a rule into a heading.
        "- [ ] $$\n  x^2\n  $$",
        "- [ ] Solve $a\n  = b$",
        "- [ ] A | B |\n  | --- | --- |\n  | x | y |",
        "- [ ] \n  ---\n",
        // The plugin would read the priority as part of the tag.
        "- [ ] Pay #work⏫",
        // The plugin needs an ordinary space before a block ID.
        "- [ ] Visit\u{a0}^trip",
    ] {
        let result = with_due(source, 0, Some("2027-03-01"));
        assert!(result.is_err(), "{source}: {result:?}");
    }
    // Parsing this table would take hundreds of megabytes.
    let wide = format!(
        "- [ ] Pay\n\n|{}\n|{}\n{}",
        "a|".repeat(2000),
        "-|".repeat(2000),
        "|---|\n".repeat(2000)
    );
    for source in [wide.replace('\n', "\r"), wide.replace('\n', "\r\n"), wide] {
        assert!(with_due(&source, 0, Some("2027-03-01")).is_err());
    }
    // A field touching the date stays apart from the word before it.
    for (source, expected) in [
        (
            "- [ ] Buy #work 📅 2027-01-08🆔foo",
            "- [ ] Buy #work 🆔foo",
        ),
        (
            "- [ ] Buy #work📅 2027-01-08⛔foo ^id",
            "- [ ] Buy #work ⛔foo ^id",
        ),
        ("- [ ] 📅 2027-01-08⏫", "- [ ] ⏫"),
        (
            "- [ ] Pay 📅 2027-01-08\u{2028}**📅 2027-01-08**",
            "- [ ] Pay\u{2028}**📅 2027-01-08**",
        ),
    ] {
        assert_eq!(with_due(source, 0, None).unwrap(), expected);
    }
    // The plugin stops reading at this separator.
    assert_eq!(
        with_due("- [ ] Pay\u{2028}later", 0, Some("2027-03-01")).unwrap(),
        "- [ ] Pay 📅 2027-03-01\u{2028}later"
    );
    for source in [
        "- [ ] Pay $5\n  or $6",
        "- [ ] $$x$$\n  more",
        "- [ ] a | b\n  --- | ---",
    ] {
        assert!(with_due(source, 0, Some("2027-03-01")).is_ok(), "{source}");
    }
    assert_eq!(with_due("- [ ] 📅 2027-01-08", 0, None).unwrap(), "- [ ] ");
    // Removing must not reach into a comment either.
    assert!(with_due("- [ ] Pay %% old 📅 2027-01-08\n  note %%", 0, None).is_err());
    let marker = note_tasks("- [ ] Pay")[0].marker;
    for bad in ["2027-02-29", "2027-1-8", "tomorrow", "2027-01-08\n"] {
        assert!(set_task_due("- [ ] Pay", marker, Some(bad.into())).is_err());
    }
    assert!(set_task_due("- [ ] Pay", marker + 1, None).is_err());
}

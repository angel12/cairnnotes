use cairn::{MarkdownStyle as Style, markdown_spans};

fn parts(source: &str, style: Style) -> Vec<String> {
    let utf16: Vec<_> = source.encode_utf16().collect();
    markdown_spans(source)
        .iter()
        .filter(|span| span.style == style)
        .map(|span| {
            String::from_utf16(&utf16[span.start as usize..(span.start + span.length) as usize])
                .unwrap()
        })
        .collect()
}

#[test]
fn native_ranges_preserve_unicode_and_crlf() {
    let note = "# 山🌲\r\n\r\n**café *deep*** with ~~old~~ and `**literal**`";
    assert_eq!(parts(note, Style::Strong), ["**café *deep***"]);
    assert_eq!(parts(note, Style::Emphasis), ["*deep*"]);
    assert_eq!(parts(note, Style::Strike), ["~~old~~"]);
    assert_eq!(parts(note, Style::Code), ["`**literal**`"]);
    assert_eq!(parts(note, Style::Heading { level: 1 }).len(), 1);
}

#[test]
fn wiki_alias_and_url_hide_only_syntax() {
    let note = "[[North/Camp#Map|North camp]] · [[Camp]] · [Pack](Pack%20list.md)";
    assert_eq!(parts(note, Style::Link).len(), 3);
    assert_eq!(
        parts(note, Style::Delimiter),
        [
            "[[North/Camp#Map|",
            "]]",
            "[[",
            "]]",
            "[",
            "](Pack%20list.md)"
        ]
    );
}

#[test]
fn literal_regions_and_tasks() {
    let note = "---\ntitle: **plain**\n---\n\n> Quote\n\n- [x] done\n\n```md\n**literal**\n```\n\n\\*escaped\\* and **unfinished";
    assert!(parts(note, Style::Strong).is_empty());
    assert!(parts(note, Style::Emphasis).is_empty());
    assert_eq!(parts(note, Style::Task { checked: true }), ["[x]"]);
    for style in [
        Style::Metadata,
        Style::Quote,
        Style::Code,
        Style::ListMarker,
    ] {
        assert_eq!(parts(note, style).len(), 1);
    }
}

#[test]
fn table_cells_preserve_escaped_pipes() {
    let source = "| Name | Task |\n|---|---|\n| **Camp** | a\\|b |\n\n```\na | b\n---|---\n```";
    let result = cairn::markdown_tables(source);
    assert!(result.notices.is_empty());
    let tables = result.tables;
    assert_eq!(tables.len(), 1);
    assert_eq!(tables[0][0], ["Name", "Task"]);
    assert_eq!(tables[0][1], ["Camp", "a|b"]);
}

#[test]
fn sparse_offsets_cross_surrogates_and_nested_boundaries() {
    for n in 252..=258 {
        let text = format!("{}🌲 **山 *{}***", "a".repeat(n), "é".repeat(260));
        assert_eq!(
            parts(&text, Style::Emphasis),
            [format!("*{}*", "é".repeat(260))]
        );
        assert_eq!(
            parts(&text, Style::Strong),
            [format!("**山 *{}***", "é".repeat(260))]
        );
    }
    let text = format!("{} **end**", "a".repeat(1_000_000));
    assert_eq!(parts(&text, Style::Strong), ["**end**"]);
}

#[test]
fn highlights_only_in_prose() {
    let note =
        "---\ntitle: ==skip==\n---\n🌲 ==café== and ==二== `==code==`\n\n~~~\n==raw==\n~~~\n";
    assert_eq!(parts(note, Style::Highlight), ["café", "二"]);
    assert!(parts("===ignore=== or ==unfinished", Style::Highlight).is_empty());
}

#[test]
fn table_floods_are_capped_with_notices() {
    // A wide header pads every short row to its width.
    let header = format!("|{}\n|{}\n", "h|".repeat(1_000), "-|".repeat(1_000));
    let flood = format!("{header}{}", "x\n".repeat(5_000));
    let result = cairn::markdown_tables(&flood);
    let cells: usize = result.tables.iter().flatten().map(Vec::len).sum();
    assert!(cells <= 10_000, "{cells} cells");
    assert_eq!(result.tables.len(), 1);
    assert!(result.notices.iter().any(|n| n.contains("cell limit")));
    assert!(result.notices.iter().any(|n| n.contains("Stopped reading")));

    // A table cut only by the global limit does not blame the per-table limit.
    let small = "| a | b |\n|---|---|\n| 1 | 2 |\n\n";
    let result = cairn::markdown_tables(&format!("{small}{flood}"));
    assert_eq!(result.tables[0].len(), 2);
    assert!(!result.notices.iter().any(|n| n.starts_with("Table 1 ")));

    // A header wider than the per-table limit omits the table, never an empty one.
    let wide = format!(
        "|{}\n|{}\n| a |\n",
        "h|".repeat(11_000),
        "-|".repeat(11_000)
    );
    let result = cairn::markdown_tables(&wide);
    assert!(result.tables.iter().all(|t| !t.is_empty()));
    assert!(result.notices.iter().any(|n| n.contains("header cells")));

    // Clipped cells stay within 4 KiB even when built from several fragments.
    let fragments = format!(
        "| h |\n|---|\n| {}`{}` |\n",
        "a".repeat(4_095),
        "b".repeat(10)
    );
    let cell = &cairn::markdown_tables(&fragments).tables[0][1][0];
    assert!(cell.len() <= 4_096 && cell.ends_with('…'), "{}", cell.len());

    let many = "| a |\n|---|\n| b |\n\n".repeat(150);
    let result = cairn::markdown_tables(&many);
    assert_eq!(result.tables.len(), 100);
    assert!(result.notices.iter().any(|n| n.contains("50 more")));

    let long = format!("| h |\n|---|\n| {} |\n", "山".repeat(5_000));
    let result = cairn::markdown_tables(&long);
    let cell = &result.tables[0][1][0];
    assert!(cell.len() <= 4_096 && cell.ends_with('…'));
    assert!(result.notices.iter().any(|n| n.contains("shortened")));

    let endless = "| a | b |\n|---|---|\n".repeat(60_000);
    let result = cairn::markdown_tables(&endless);
    assert!(result.notices.iter().any(|n| n.contains("Stopped reading")));
}

#[test]
fn inline_delimiters_leave_the_entire_label_visible() {
    for label in ["![img](x.png) label", "🌲 ![山](x.png)", r"a\](b) label"] {
        let note = format!("[{label}](y.md \"title ]( here\")");
        assert_eq!(
            parts(&note, Style::Delimiter),
            ["[", "](y.md \"title ]( here\")"],
            "{note}"
        );
    }
    let note = "[a ` ]( ` label](y.md)";
    assert_eq!(parts(note, Style::Delimiter), ["`", "`", "[", "](y.md)"]);
    assert!(parts("[](empty.md)", Style::Delimiter).is_empty());
}

#[test]
fn clipped_cells_ignore_later_fragments_and_reset_at_the_next_cell() {
    let source = format!("| a | b |\n|---|---|\n| {}`x` | …`y` |", "山".repeat(1500));
    let result = cairn::markdown_tables(&source);
    let row = &result.tables[0][1];
    assert_eq!(row[0], format!("{}…", "山".repeat(1364)));
    assert_eq!(row[1], "…y");
    assert_eq!(result.notices.len(), 1);
}

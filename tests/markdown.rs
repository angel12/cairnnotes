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
    let tables = cairn::markdown_tables(source);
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

use cairn::{
    MarkdownStyle, PointKind, index_note, markdown_spans, note_structure, note_tasks,
    reading_source,
};
#[test]
fn offsets_and_nesting() {
    let s = "🌲\r\n===\r\ntext\r\n## Same\r\n- Outer\r\n  - Inner\r\n    - Leaf\r\n# Same\r\nHi[^a] again[^a].\r\n\r\n[^a]: Body\r\n";
    let points = note_structure(s);
    assert_eq!(index_note("%%🌲%% [[Yes]]").links.len(), 1);
    let at = |needle: &str| s[..s.find(needle).unwrap()].encode_utf16().count() as u64;
    assert_eq!(points[0].end, at("# Same\r\nHi"));
    assert_eq!(points[0].body, at("text"));
    assert_eq!(points[1].body, at("- Outer"));
    assert_eq!(points[2].body, at("  - Inner"));
    assert_eq!(points[3].level, 2);
    assert_eq!(
        points
            .iter()
            .filter(|p| p.kind == PointKind::Reference)
            .count(),
        2
    );
    assert_eq!(points.last().unwrap().kind, PointKind::Definition);
}
#[test]
fn comments_skip_code_and_preserve_offsets() {
    let s = "---\nkey: '%%'\n---\n`%%`\n\n%%🌲 [[No]] #skip\n- [x] no\n# Hidden\n%%\n\n# Visible\n- [ ] [[Yes]] #ok\n\n```\n%%\n# code\n```";
    let index = index_note(s);
    assert_eq!(index.links.len(), 1);
    assert_eq!(index.links[0].target, "Yes");
    assert_eq!(index.inline_tags, ["ok"]);
    assert!(!index.has_done_tasks);
    assert_eq!(
        note_tasks(s)[0].marker,
        s[..s.find("[ ]").unwrap()].encode_utf16().count() as u64
    );
    assert_eq!(note_structure(s)[0].label, "Visible");
    assert_eq!(
        markdown_spans(s)
            .iter()
            .filter(|s| s.style == MarkdownStyle::Comment)
            .count(),
        1
    );
    assert_eq!(reading_source("a %%secret%% b"), "a  b");
    for literal in [
        "unpaired %% x",
        r"\%% escaped %%",
        "`%%hi%%`",
        "~~~\n%%hi%%\n~~~",
    ] {
        assert_eq!(reading_source(literal), literal);
    }
}

#[test]
fn visible_links_around_comments() {
    for prefix in ["  ", "- ", "1. ", "> "] {
        let index = index_note(&format!("{prefix}%%note%% [[Yes]] #ok"));
        assert_eq!(index.links[0].target, "Yes");
        assert_eq!(index.inline_tags, ["ok"]);
    }
    let s = "[Read %%🌲%% this](Target.md) [[No%%hidden%%]]";
    let links = index_note(s).links;
    assert_eq!(links.len(), 1);
    assert_eq!(
        links[0].destination,
        s[..s.find("Target").unwrap()].encode_utf16().count() as u64
    );
    let html = "%%\n<div>draft</div>\n%%\n\nVisible [[Link]]\n\n%% later %%";
    assert_eq!(reading_source(html).trim(), "Visible [[Link]]");
    assert_eq!(index_note(html).links[0].target, "Link");
}

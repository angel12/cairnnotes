use cairn::{
    MarkdownStyle, PointKind, index_note, markdown_spans, note_structure, note_tasks,
    reading_source,
};
#[test]
fn offsets_and_nesting() {
    let s = "🌲\r\n===\r\ntext\r\n## Same\r\n- Outer\r\n  - Inner\r\n    - Leaf\r\n# Same\r\nHi[^a] again[^a].\r\n\r\n[^a]: Body\r\n";
    let points = note_structure(s);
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

#[test]
fn comments_do_not_supply_label_text_or_end_in_attributes() {
    let s = "# %%draft%% Title\n- [ ] Buy %%private%% milk\n- %%note%%#ok\n  - child";
    let points = note_structure(s);
    assert_eq!(points[0].label, "Title");
    assert_eq!(points[1].label, "- #ok");
    let tasks = note_tasks(s);
    assert_eq!(tasks[0].text, "Buy milk");
    assert_eq!(tasks[0].heading, "Title");
    assert_eq!(index_note(s).inline_tags, ["ok"]);
    let html = "%%\n<div title=\"%%\">draft</div>\n\n[[Hidden]]\n\n%%\n\n[[Visible]]";
    assert_eq!(reading_source(html).trim(), "[[Visible]]");
    assert_eq!(index_note(html).links.len(), 1);
}

#[test]
fn html_comments_pair_in_prose_only() {
    for source in [
        "%%\n<script>const s = \"%%\";</script>\n[[Hidden]]\n%%\n\n[[Visible]]",
        "%%\n<div title=\"\n%%\n\">draft</div>\n\n[[Hidden]]\n\n%%\n\n[[Visible]]",
        "%%\n<div>draft</div>\n%%\n[[Visible]] %%secret `%%` [[Hidden]]%%",
        "%%\n<div>draft</div>\nold [[Hidden]] #secret %%\n\n[[Visible]]",
        "%%\n<div>draft</div> %%\n\n[[Visible]]\n\n%% later [[Hidden]] %%",
        "%%\n<div>\ndraft\n</div>\n%% [[Visible]]",
    ] {
        assert_eq!(reading_source(source).trim(), "[[Visible]]", "{source}");
        let index = index_note(source);
        assert_eq!(index.links.len(), 1, "{source}");
        assert_eq!(index.links[0].target, "Visible", "{source}");
    }
    let fenced = "%%\n<div>draft</div>\n%%\n~~~\n%%\n~~~\n[[Visible]]\n\n%% secret %%";
    assert_eq!(index_note(fenced).links[0].target, "Visible");
    assert!(reading_source(fenced).contains("~~~\n%%\n~~~\n[[Visible]]"));
    assert!(
        markdown_spans("a*%%note%%b*c")
            .iter()
            .any(|s| s.style == MarkdownStyle::Emphasis)
    );
}

#[test]
fn mixed_literals_keep_only_visible_rename_destinations() {
    for body in [
        "<div>draft</div>\n~~~\n%%\n~~~\n<div>more</div>",
        "<!--\n\n%%\n-->",
        "<div>\n<script>\n\nconst s = \"%%\";\n</script>\n</div>",
        "<div><script>%%</script></div>",
        "<script>a</script><style>%%</style>",
        "<style>a{}</style><script>const s='%%';</script>",
        "<pre>a</pre> <pre>%%</pre>",
        r#"<div data-x="`"><script>%%</script></div>`"#,
        "<![CDATA[\n\n%%\n]]>",
        "<?test\n\n%%\n?>",
    ] {
        let source =
            format!("🌲 %%\n{body}\n[[Hidden]]\n%%\n\n[See %%🔑%% here](Target.md)\n- [ ] Go")
                .replace('\n', "\r\n");
        let visible = reading_source(&source);
        assert!(!visible.contains("Hidden"), "{body}");
        let links = index_note(&source).links;
        assert_eq!(links.len(), 1, "{body}");
        let link = &links[0];
        let mut units: Vec<_> = source.encode_utf16().collect();
        let start = link.destination as usize;
        units.splice(
            start..start + link.destination_length as usize,
            "New.md".encode_utf16(),
        );
        assert_eq!(
            String::from_utf16(&units).unwrap(),
            source.replace("Target.md", "New.md")
        );
        assert_eq!(
            note_tasks(&source)[0].marker,
            source[..source.find("[ ]").unwrap()].encode_utf16().count() as u64
        );
    }
}

#[test]
fn quoted_list_keeps_rename_offsets_across_multiline_comments() {
    for prefix in ["> ", "> > "] {
        let source = format!(
            "{prefix}10. 🌲 %%draft\r\n{prefix}    [[Secret]]\r\n{prefix}    %%\r\n{prefix}\r\n{prefix}    [[Visible]]"
        );
        let links = index_note(&source).links;
        assert_eq!(links.len(), 1, "{source}");
        assert_eq!(links[0].target, "Visible");
        let mut units: Vec<_> = source.encode_utf16().collect();
        let start = links[0].destination as usize;
        units.splice(
            start..start + links[0].destination_length as usize,
            "New".encode_utf16(),
        );
        assert_eq!(
            String::from_utf16(&units).unwrap(),
            source.replace("Visible", "New")
        );
    }
}

#[test]
fn comments_keep_list_continuations() {
    for item in [
        "- %%note%%",
        "> - %%a%% [ ] %%b%%",
        "10. %%a%% %%b%%",
        "10. %%a%% %%b%% Parent",
        "- [ ] %%note%%",
        "- x %%d\n    draft\n    %% tail",
        "> 10. %%draft\n>     [[Secret]]\n>     %%",
    ] {
        let prefix = if item.starts_with('>') { "> " } else { "" };
        let source =
            format!("{item}\n{prefix}\n{prefix}    [[Visible]]\n{prefix}\n{prefix}    - [ ] Go");
        let links = index_note(&source).links;
        assert_eq!(links.len(), 1, "{source}");
        assert_eq!(links[0].target, "Visible");
        assert_eq!(links[0].destination, source.find("Visible").unwrap() as u64);
        let tasks = note_tasks(&source);
        let child = tasks.last().unwrap();
        assert_eq!((child.text.as_str(), child.depth), ("Go", 1));
        assert_eq!(child.marker, source.rfind("[ ]").unwrap() as u64);
        if item.ends_with("Parent") {
            assert_eq!(note_structure(&source)[0].label, "10. Parent");
        }
        assert!(!reading_source(&source).contains('\u{a0}'));
    }
}

#[test]
fn list_comments_preserve_content_columns() {
    for (source, depth) in [
        (
            ">10. x\n>\n>     %%a\n>     %% tail\n>\n>     [[Visible]]\n>\n>     - [ ] Go",
            1,
        ),
        (
            ">    > - x\n>>\n>>   %% [[Hidden]]\n>>       %%    [[Visible]]\n>>\n>>   - [ ] Go",
            1,
        ),
        (
            "> - - %%note%%\n>\n>       [[Visible]]\n>\n>       - [ ] Go",
            2,
        ),
        (
            "> - x\n>\n>   %%a\n>       %%    [[Visible]]\n>\n>   - [ ] Go",
            1,
        ),
        ("- x %%draft\n\n  %%     [[Visible]]\n\n  - [ ] Go", 1),
        ("- x\n\n  %%a%%     [[Visible]]\n\n  - [ ] Go", 1),
    ] {
        let links = index_note(source).links;
        assert_eq!(links.len(), 1, "{source}");
        assert_eq!(links[0].destination, source.find("Visible").unwrap() as u64);
        assert_eq!(note_tasks(source)[0].depth, depth);
    }
}

#[test]
fn comments_preserve_visible_markdown_flanking() {
    for s in [
        "*word %%note%%*",
        "a*%%note%% b*c",
        "%%x%%_word_",
        "**Note:**%%hidden%% text",
    ] {
        let styles = |s: &str| {
            markdown_spans(s)
                .into_iter()
                .map(|span| span.style)
                .filter(|style| *style != MarkdownStyle::Comment)
                .collect::<Vec<_>>()
        };
        let visible = reading_source(s);
        assert!(!visible.contains("%%"));
        assert_eq!(styles(s), styles(&visible), "{s}");
    }
    assert_eq!(
        index_note("*%%note%% [[Visible]]").links[0].target,
        "Visible"
    );
}

#[test]
fn html_lookalikes_cannot_swallow_later_comments() {
    for prefix in [
        "[Guide](<Style guide.md>)",
        "[example](<pre>)",
        "The <script> tag loads code.",
        r"Write \<pre> literally.",
        r"\<!--",
        "Type <!-- to open one.",
        "`<script>`",
    ] {
        let source = format!("{prefix} %%private [[Secret]]%% [[Visible]]");
        assert_eq!(reading_source(&source), format!("{prefix}  [[Visible]]"));
        let index = index_note(&source);
        assert!(
            !index.links.iter().any(|l| l.target == "Secret"),
            "{prefix}"
        );
        assert_eq!(index.links.last().unwrap().target, "Visible");
    }
}

#[test]
fn raw_html_respects_markdown_containers() {
    for source in [
        "- step\n\n     <pre>\n\n\t\t</pre> %%\n  [[Secret]]\n  %%\n\n  [[Visible]]",
        "<pre>\n\n    a\n    </pre> %%\n[[Secret]]\n%%\n\n[[Visible]]",
        "10. Step\n\n    <pre>\n    first\n\n    second\n    </pre>\n\n    %%[[Secret]]%% [[Visible]]",
        "<div>\n<script>\n\nconst tag = \"</script\u{a0}>\";\n\nconst s = \"%%\";\n</script>\n</div>\n\n%%[[Secret]]%% [[Visible]]",
        "<div>\n<script>\n\nif (a\n> b) { const s = \"%%\"; }\n\n    </script>\n</div>\n\n%%[[Secret]]%% [[Visible]]",
        "<div>\n<script>\n\n/**\n * Doc\n */\nconst s = \"%%\";\n</script>\n</div>\n\n%%[[Secret]]%% [[Visible]]",
        "<div>\n<script>\n\nconst marker = \"%%\";\nconst tag = \"<script>\";\n</script>\n</div>\n\n%%[[Secret]]%% [[Visible]]",
        "<div>\n<script>\nconst css = \"<style>\";\n\nconst s = \"%%\";\n</script>\n</div>\n\n%%[[Secret]]%% [[Visible]]",
        "> <div>\n> <script>\n\n%%[[Secret]]%%\n\nClose </script>. [[Visible]]",
        "- <div>\n  <script>\n\n%%[[Secret]]%%\n\nClose </script>. [[Visible]]",
        "The <script> tag. %%[[Secret]]%%\n\nWrite `</script>`. [[Visible]]",
        "The <pre> tag. %%[[Secret]]%%\n\n<pre>real</pre>\n\n[[Visible]]",
        "The <script> tag. %%[[Secret]]%%\n\n~~~html\n<script>x</script>\n~~~\nafter %%[[Secret]]%% [[Visible]]",
        "> <script>\n> const s = \"%%\";\n\n%%[[Secret]]%% [[Visible]]",
        "- <script>\n  const s = \"%%\";\n\n%%[[Secret]]%% [[Visible]]",
    ] {
        assert!(!reading_source(source).contains("Secret"), "{source}");
        let links = index_note(source).links;
        assert_eq!(links.len(), 1, "{source}");
        assert_eq!(links[0].target, "Visible");
    }
}

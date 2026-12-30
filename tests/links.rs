use cairn::{note_links, resolve};
#[test]
fn destinations_are_source_ranges() {
    let text = "---\nx: [[skip]]\n---\n\n🧭 [[A#Map|camp]] [B](../B%20C.md#tag) ![[photo.png]] ![img](folder/a.jpg) `[[skip]]` [web](https://example.org)";
    let links = note_links(text);
    assert_eq!(
        links.iter().map(|l| l.target.as_str()).collect::<Vec<_>>(),
        ["A#Map", "../B%20C.md#tag", "photo.png", "folder/a.jpg"]
    );
    for link in &links {
        assert_eq!(destination_text(text, link), link.target);
    }
    assert!(links[2].embed && links[3].embed);
}
#[test]
fn rooted_relative_and_ambiguous_links() {
    let notes = ["Index.md", "North/Camp.md", "South/Camp.md", "Pack list.md"].map(String::from);
    for (input, want) in [
        ("../Pack%20list.md", Some("Pack list.md")),
        ("/South/Camp", Some("South/Camp.md")),
        ("#Map", Some("North/Camp.md")),
        ("../../Index", None),
    ] {
        assert_eq!(resolve(&notes, "North/Camp.md", input).as_deref(), want);
    }
    assert_eq!(resolve(&notes, "Index.md", "Camp"), None);
}

#[test]
fn folded_links_preserve_spelling_and_reject_ambiguity() {
    let mut notes = vec!["Nord/Crête.MD".to_owned(), "Straße.md".to_owned()];
    assert_eq!(
        resolve(&notes, "Here.md", "CRE\u{302}TE#map").as_deref(),
        Some("Nord/Crête.MD")
    );
    assert_eq!(
        resolve(&notes, "Here.md", "STRASSE").as_deref(),
        Some("Straße.md")
    );
    notes.push("Sud/crête.md".into());
    assert_eq!(resolve(&notes, "Here.md", "Crête"), None);
    assert_eq!(
        resolve(&notes, "Sud/Here.md", "CRÊTE").as_deref(),
        Some("Sud/crête.md")
    );
    assert_eq!(
        resolve(&notes, "Here.md", "nord/crête.md").as_deref(),
        Some("Nord/Crête.MD")
    );
}

#[test]
fn note_index_collects_search_data_in_link_pass() {
    let source = "---\ntitle: #meta\n---\n# Title\n#山/森 #a_b #123 #123a\n- [ ] [[Plan]]\n- [X] Done\n\n` #inline`\n\n~~~\n#literal\n~~~\n";
    let result = cairn::index_note(source);
    assert_eq!(result.links, cairn::note_links(source));
    assert_eq!(result.links[0].target, "Plan");
    assert_eq!(result.inline_tags, ["123a", "a_b", "山/森"]);
    assert!(result.has_open_tasks && result.has_done_tasks);
    let plain = cairn::index_note("# Heading\n\n`- [ ]` and [x] alone");
    assert!(!plain.has_open_tasks && !plain.has_done_tasks);
    assert!(plain.inline_tags.is_empty());
}

/// The source text a link's destination range covers.
fn destination_text(text: &str, link: &cairn::NoteLink) -> String {
    let utf16: Vec<_> = text.encode_utf16().collect();
    String::from_utf16(
        &utf16[link.destination as usize..(link.destination + link.destination_length) as usize],
    )
    .unwrap()
}

/// Destination ranges are what a rename rewrites positionally, so distinct
/// links must never share or overlap one.
fn assert_disjoint(links: &[cairn::NoteLink]) {
    assert!(
        links.is_sorted_by_key(|link| link.start),
        "not in document order: {links:?}"
    );
    let mut ordered: Vec<_> = links.iter().collect();
    ordered.sort_by_key(|link| link.destination);
    for pair in ordered.windows(2) {
        assert!(
            pair[0].destination + pair[0].destination_length <= pair[1].destination,
            "overlapping destinations: {links:?}"
        );
    }
}

#[test]
fn nested_image_destinations_are_distinct() {
    for (text, inner, outer) in [
        ("[![x](img.png)](img.png)\n", "img.png", "img.png"),
        ("[![x](note.md.png)](note.md)\n", "note.md.png", "note.md"),
        ("[![x](a.md)](a)\n", "a.md", "a"),
        (
            "[![x](<b c.png> \"t\")](<b c.png> 'u')\n",
            "b c.png",
            "b c.png",
        ),
        ("[![a](x.png) ](x.png)\n", "x.png", "x.png"),
    ] {
        let links = note_links(text);
        assert_eq!(links.len(), 2, "{text}: {links:?}");
        assert_disjoint(&links);
        // The outer link comes first, so a click on the image follows it.
        assert!(!links[0].embed && links[1].embed);
        assert_eq!(links[0].target, outer);
        assert_eq!(links[1].target, inner);
        assert_eq!(destination_text(text, &links[0]), outer);
        assert_eq!(destination_text(text, &links[1]), inner);
    }
}

#[test]
fn wikilink_shaped_text_does_not_hide_the_destination() {
    for (text, target) in [
        ("[![[image.png]]](note.md)\n", "note.md"),
        ("[![[Note|cap]]](note.md)\n", "note.md"),
        ("[![[folder/Png.png]]](Note.md#H)\n", "Note.md#H"),
    ] {
        let links = note_links(text);
        assert_disjoint(&links);
        let link = links
            .iter()
            .find(|link| link.target == target)
            .unwrap_or_else(|| panic!("{text}: {links:?}"));
        assert_eq!(destination_text(text, link), target);
    }
}

#[test]
fn brackets_and_code_in_link_text_do_not_move_the_destination() {
    for text in [
        "[a](b.md) [c `](b.md` d](b.md)\n",
        "[a\\](b.md)](b.md)\n",
        "[a [b](b.md)](b.md)\n",
        "> [quote\n> ](b.md)\n",
        "[a\\\n](b.md)\n",
    ] {
        let links = note_links(text);
        assert!(!links.is_empty(), "{text}");
        assert_disjoint(&links);
        for link in &links {
            assert_eq!(link.target, "b.md", "{text}");
            assert_eq!(destination_text(text, link), "b.md", "{text}");
            // The outer link ends where its destination closes.
            assert!(link.destination + link.destination_length < link.start + link.length);
        }
    }
}

#[test]
fn escaped_pipe_wikilinks_resolve_in_and_out_of_tables() {
    for text in [
        "[[Note\\|Alias]]\n",
        "| a | b |\n|---|---|\n| [[Note\\|Alias]] | x |\n",
        "| 山 |\n|---|\n| ![[Note\\|300]] |\n",
        "[[Note|Alias]]\n",
    ] {
        let links = note_links(text);
        assert_eq!(links.len(), 1, "{text}");
        assert_eq!(links[0].target, "Note");
        assert_eq!(destination_text(text, &links[0]), "Note");
        assert!(links[0].wiki);
    }
    let notes = ["Note.md".to_owned()];
    let link = &note_links("| [[Note\\|Alias]] |\n")[0];
    assert_eq!(
        resolve(&notes, "Here.md", &link.target).as_deref(),
        Some("Note.md")
    );
}

#[test]
fn escaped_and_entity_destinations_are_indexed() {
    for (text, target, raw) in [
        ("[faq](Q\\&A.md)\n", "Q&A.md", "Q\\&A.md"),
        ("[x](a&amp;b.md)\n", "a&b.md", "a&amp;b.md"),
        ("[x](<a\\>b.md>)\n", "a>b.md", "a\\>b.md"),
        ("[x](a\\(b.md \"t\")\n", "a(b.md", "a\\(b.md"),
        ("[x](a\\)b.md)\n", "a)b.md", "a\\)b.md"),
        ("[x](a(b).md)\n", "a(b).md", "a(b).md"),
        ("![x](caf&eacute;.png)\n", "café.png", "caf&eacute;.png"),
    ] {
        let links = note_links(text);
        assert_eq!(links.len(), 1, "{text}");
        assert_eq!(links[0].target, target);
        assert_eq!(destination_text(text, &links[0]), raw);
    }
    let notes = ["Q&A.md".to_owned()];
    assert_eq!(
        resolve(&notes, "Here.md", &note_links("[faq](Q\\&A.md)")[0].target).as_deref(),
        Some("Q&A.md")
    );
}

#[test]
fn utf16_offsets_follow_multibyte_text() {
    let text = "👩‍👩‍👧 é [![山](🌲.png)](🌲.png) [[Ñote\\|a]] [x](Q\\&山.md)\n";
    let links = note_links(text);
    assert_eq!(
        links.iter().map(|l| l.target.as_str()).collect::<Vec<_>>(),
        ["🌲.png", "🌲.png", "Ñote", "Q&山.md"]
    );
    assert_eq!(
        links
            .iter()
            .map(|l| destination_text(text, l))
            .collect::<Vec<_>>(),
        ["🌲.png", "🌲.png", "Ñote", "Q\\&山.md"]
    );
    assert_disjoint(&links);
}

#[test]
fn aliases_are_top_level_yaml_strings_only() {
    let aliases = |source: &str| cairn::index_note(source).aliases;
    assert_eq!(
        aliases("---\r\naliases: ['Camp, West', 山, 1, null]\r\n---\r\n"),
        ["Camp, West", "山"]
    );
    assert_eq!(
        aliases("---\nAliases:\n  - North # comment\n  - 'Trail'\n  - [nested]\n---\nBody"),
        ["North", "Trail"]
    );
    assert_eq!(aliases("---\nalias: Old name\n---"), ["Old name"]);
    for source in [
        "aliases: body",
        "---\nother:\n  aliases: nope\n---",
        "---\naliases: [oops\n---",
        "~~~\naliases: code\n~~~",
    ] {
        assert!(aliases(source).is_empty());
    }
}

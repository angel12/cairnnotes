use cairn::{note_links, resolve};
#[test]
fn destinations_are_source_ranges() {
    let text = "---\nx: [[skip]]\n---\n\n🧭 [[A#Map|camp]] [B](../B%20C.md#tag) ![[photo.png]] ![img](folder/a.jpg) `[[skip]]` [web](https://example.org)";
    let links = note_links(text);
    assert_eq!(
        links.iter().map(|l| l.target.as_str()).collect::<Vec<_>>(),
        ["A#Map", "../B%20C.md#tag", "photo.png", "folder/a.jpg"]
    );
    let utf16: Vec<_> = text.encode_utf16().collect();
    for link in &links {
        assert_eq!(
            String::from_utf16(
                &utf16[link.destination as usize
                    ..(link.destination + link.destination_length) as usize]
            )
            .unwrap(),
            link.target
        );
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

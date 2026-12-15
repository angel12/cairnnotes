use cairn::{edit, merge, resolve, scan};
const SEED: &[u8] = include_bytes!("fixtures/Welcome.yrs");
const BODY: &str = include_str!("fixtures/Vault/Welcome.md");

#[test]
fn trash_includes_drawings_without_exposing_them_as_markdown() {
    let root = "tests/fixtures/Ink";
    assert_eq!(scan(root).unwrap(), ["Summary.md"]);
    assert_eq!(
        cairn::scan_trash(root).unwrap(),
        ["Example.cairnink", "Summary.md"]
    );
}

#[test]
fn vault_links() {
    let notes = scan("tests/fixtures/Vault").unwrap();
    assert_eq!(notes.len(), 5);
    for (source, link, want) in [
        ("Welcome.md", "Camp", None),
        (
            "Welcome.md",
            "North/Camp#Map|North camp",
            Some("North/Camp.md"),
        ),
        ("North/Camp.md", "Camp", Some("North/Camp.md")),
        ("North/Camp.md", "Welcome", Some("Welcome.md")),
        ("Welcome.md", "Pack%20list.md", Some("Pack list.md")),
    ] {
        assert_eq!(resolve(&notes, source, link).as_deref(), want);
    }
    assert!(scan("tests/fixtures/missing").is_err());
}

#[test]
fn external_edits_and_offline_rename() {
    assert_eq!(merge(&[], SEED).unwrap().body, BODY);
    let left = edit(SEED, &BODY.replace("sunrise", "dawn"), "Dawn.md").unwrap();
    let right = edit(SEED, &BODY.replace("lake", "lake 🌲"), "Welcome.md").unwrap();
    let external = edit(
        &right.bytes,
        &right.body.replace("Meet", "Gather"),
        "Welcome.md",
    )
    .unwrap();
    for (a, b) in [(&left, &external), (&external, &left)] {
        let result = merge(&a.bytes, &b.bytes).unwrap();
        assert_eq!(result.name, "Dawn.md");
        assert_eq!(
            result.body,
            BODY.replace(
                "Meet at sunrise by the lake",
                "Gather at dawn by the lake 🌲"
            )
        );
        assert_eq!(merge(&result.bytes, &a.bytes).unwrap().body, result.body);
    }
}

#[test]
fn preserves_unrelated_bytes() {
    let original = include_str!("fixtures/Vault/North/Camp.md");
    let before = edit(&[], original, "Camp.md").unwrap();
    let after = edit(
        &before.bytes,
        &original.replace("See", "Visit 🧭"),
        "Camp.md",
    )
    .unwrap();
    assert_eq!(
        after.body,
        "# Map\r\n\r\nVisit 🧭 [[Camp]] and [[Welcome]].\r\n"
    );
    assert!(merge(&after.bytes, &[255]).is_err());
}

#[test]
fn diagnostics_include_context_and_cause() {
    let path = "tests/fixtures/no-such-vault";
    let message = scan(path).unwrap_err().to_string();
    assert!(message.contains(path));
    assert!(message.contains(&std::fs::metadata(path).unwrap_err().to_string()));
    let error = merge(SEED, &[255]).unwrap_err().to_string();
    assert!(error.contains("decoding 1 bytes: "));
}

#[test]
fn three_way_preserves_disjoint_edits_and_rejects_overlap() {
    use cairn::merge_markdown;
    let original = "🌲 lake at sunrise\r\n";
    let left = "🌲 lake 🐟 at sunrise\r\n";
    let right = "🌲 lake at dawn\r\n";
    for (a, b) in [(left, right), (right, left)] {
        assert_eq!(
            merge_markdown(original, a, b).as_deref(),
            Some("🌲 lake 🐟 at dawn\r\n")
        );
    }
    assert_eq!(merge_markdown("abc", "axc", "ayc"), None);
    assert_eq!(merge_markdown("abc", "a1bc", "a2bc"), None);
}

#[test]
fn concurrent_edits_must_not_invent_words_or_times() {
    use cairn::merge_markdown;
    for (base, left, right) in [
        ("Meet at 3pm", "Meet at 4pm", "Meet at 3am"),
        ("cat", "cut", "car"),
        ("Saturday", "Satuday", "Saturdays"),
    ] {
        assert_eq!(merge_markdown(base, left, right), None);
        assert_eq!(merge_markdown(base, right, left), None);
    }
}

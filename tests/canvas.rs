//! Canvas edits change only the bytes they must, in the layout Obsidian
//! writes: tab-indented lists with one compact element per line.
mod common;

use cairn::{CanvasChange, edit_canvas, inspect_canvas};
use common::move_card;

const OBSIDIAN: &str = "{\n\t\"nodes\":[\n\t\t{\"id\":\"8132d4d1b5a5f2b4\",\"type\":\"text\",\"text\":\"# Camp\\n\\nMeet at **sunrise** 🌲\",\"x\":-260,\"y\":-140,\"width\":250,\"height\":120,\"color\":\"4\"},\n\t\t{\"id\":\"a0b1c2d3e4f50617\",\"type\":\"file\",\"file\":\"Pack list.md\",\"x\":40,\"y\":-140,\"width\":400,\"height\":400},\n\t\t{\"id\":\"f00d\",\"type\":\"link\",\"url\":\"https://example.com/山\",\"x\":-260,\"y\":40,\"width\":250,\"height\":60.0,\"plugin\":{\"big\":987654321987654321987654321}},\n\t\t{\"id\":\"g1\",\"type\":\"group\",\"label\":\"Trip\",\"x\":-300,\"y\":-200,\"width\":800,\"height\":700,\"background\":\"bg.png\",\"backgroundStyle\":\"cover\"}\n\t],\n\t\"edges\":[\n\t\t{\"id\":\"e1\",\"fromNode\":\"8132d4d1b5a5f2b4\",\"fromSide\":\"right\",\"toNode\":\"a0b1c2d3e4f50617\",\"toSide\":\"left\",\"label\":\"packs\"},\n\t\t{\"id\":\"e2\",\"fromNode\":\"f00d\",\"toNode\":\"8132d4d1b5a5f2b4\",\"toEnd\":\"none\"}\n\t]\n}";

#[test]
fn moving_a_card_rewrites_only_its_coordinates() {
    let changed = move_card(OBSIDIAN, "f00d", -100, 55);
    assert_eq!(
        changed,
        OBSIDIAN.replace("\"x\":-260,\"y\":40,", "\"x\":-100,\"y\":55,")
    );
    // Moving back restores the file byte for byte.
    assert_eq!(move_card(&changed, "f00d", -260, 40), OBSIDIAN);
    // So does the same round trip with a trailing newline.
    let newline = format!("{OBSIDIAN}\n");
    assert_eq!(
        move_card(&move_card(&newline, "g1", 0, 0), "g1", -300, -200),
        newline
    );
}

#[test]
fn updates_touch_only_changed_fields() {
    let changed = edit_canvas(
        OBSIDIAN,
        CanvasChange::Update {
            id: "g1".into(),
            content: "Trip \"north\"".into(),
            width: 800,
            height: 720,
        },
    )
    .unwrap();
    assert_eq!(
        changed,
        OBSIDIAN.replace(
            "\"label\":\"Trip\",\"x\":-300,\"y\":-200,\"width\":800,\"height\":700,",
            "\"label\":\"Trip \\\"north\\\"\",\"x\":-300,\"y\":-200,\"width\":800,\"height\":720,"
        )
    );
}

#[test]
fn inserts_and_connections_follow_the_list_layout() {
    let inserted = edit_canvas(
        OBSIDIAN,
        CanvasChange::Insert {
            id: "new1".into(),
            kind: "text".into(),
            content: "Lake".into(),
            x: 10,
            y: 20,
        },
    )
    .unwrap();
    assert_eq!(
        inserted,
        OBSIDIAN.replace(
            "\"backgroundStyle\":\"cover\"}\n\t],",
            "\"backgroundStyle\":\"cover\"},\n\t\t{\"id\":\"new1\",\"type\":\"text\",\"text\":\"Lake\",\"x\":10,\"y\":20,\"width\":250,\"height\":160}\n\t],"
        )
    );
    let connected = edit_canvas(
        &inserted,
        CanvasChange::Connect {
            id: "e3".into(),
            source: "new1".into(),
            target: "g1".into(),
            label: String::new(),
        },
    )
    .unwrap();
    assert_eq!(
        connected,
        inserted.replace(
            "\"toEnd\":\"none\"}\n\t]",
            "\"toEnd\":\"none\"},\n\t\t{\"id\":\"e3\",\"fromNode\":\"new1\",\"toNode\":\"g1\"}\n\t]"
        )
    );
    // Removing what was added restores the original bytes.
    let removed = edit_canvas(&connected, CanvasChange::Remove { id: "new1".into() }).unwrap();
    assert_eq!(removed, OBSIDIAN);
}

#[test]
fn removing_a_card_removes_its_line_and_its_connections() {
    let removed = edit_canvas(
        OBSIDIAN,
        CanvasChange::Remove {
            id: "8132d4d1b5a5f2b4".into(),
        },
    )
    .unwrap();
    let first_node = OBSIDIAN.find("\t\t{\"id\":\"8132").unwrap();
    let second_node = OBSIDIAN.find("\t\t{\"id\":\"a0b1").unwrap();
    let edges = OBSIDIAN.find("\"edges\":[").unwrap() + "\"edges\":[".len();
    let edges_end = OBSIDIAN.rfind("\n\t]").unwrap();
    // Both edges touched the removed card, so the list is left empty.
    let expected = format!(
        "{}{}{}",
        &OBSIDIAN[..first_node],
        &OBSIDIAN[second_node..edges],
        &OBSIDIAN[edges_end..]
    );
    assert_eq!(removed, expected);
    let scene = inspect_canvas(&removed).unwrap();
    assert_eq!(scene.cards.len(), 3);
    assert!(scene.wires.is_empty());
    // Removing the last item of a list keeps the rest of the line layout.
    let wire = edit_canvas(OBSIDIAN, CanvasChange::Remove { id: "e2".into() }).unwrap();
    assert_eq!(
        wire,
        OBSIDIAN.replace(
            ",\n\t\t{\"id\":\"e2\",\"fromNode\":\"f00d\",\"toNode\":\"8132d4d1b5a5f2b4\",\"toEnd\":\"none\"}",
            ""
        )
    );
}

/// One element Cairn cannot show used to make the whole canvas unreadable
/// and every edit fail. Now it is hidden, carried through untouched, and the
/// rest stays editable.
#[test]
fn unsupported_elements_are_kept_and_skipped() {
    let odd = [
        "{\"id\":\"u1\",\"type\":\"plugin-widget\",\"x\":0,\"y\":0,\"width\":10,\"height\":10}",
        "{\"id\":\"u2\",\"type\":\"text\",\"text\":7,\"x\":0,\"y\":0,\"width\":10,\"height\":10}",
        "{\"id\":\"u3\",\"type\":\"text\",\"x\":0,\"y\":0,\"width\":0,\"height\":10}",
        "{\"id\":\"8132d4d1b5a5f2b4\",\"type\":\"text\",\"x\":5,\"y\":5,\"width\":10,\"height\":10}",
        "\"not an object\"",
        "{\"type\":\"text\",\"x\":0,\"y\":0,\"width\":10,\"height\":10}",
    ];
    let odd_edges = [
        "{\"id\":\"d1\",\"fromNode\":\"8132d4d1b5a5f2b4\",\"toNode\":\"missing\"}",
        "{\"id\":\"d2\",\"fromNode\":\"u1\",\"toNode\":\"f00d\",\"label\":null}",
        "{\"id\":\"e1\",\"fromNode\":\"f00d\",\"toNode\":\"g1\"}",
        "[1,2]",
    ];
    let source = OBSIDIAN
        .replace(
            "\"backgroundStyle\":\"cover\"}\n",
            &format!(
                "\"backgroundStyle\":\"cover\"}},\n\t\t{}\n",
                odd.join(",\n\t\t")
            ),
        )
        .replace(
            "\"toEnd\":\"none\"}\n",
            &format!("\"toEnd\":\"none\"}},\n\t\t{}\n", odd_edges.join(",\n\t\t")),
        );
    let scene = inspect_canvas(&source).unwrap();
    let cards: Vec<_> = scene.cards.iter().map(|c| c.id.as_str()).collect();
    assert_eq!(
        cards,
        ["8132d4d1b5a5f2b4", "a0b1c2d3e4f50617", "f00d", "g1"]
    );
    let wires: Vec<_> = scene.wires.iter().map(|w| w.id.as_str()).collect();
    assert_eq!(wires, ["e1", "e2"]);
    // Every edit still works, and every hidden element survives untouched.
    let changed = move_card(&source, "g1", 1, 2);
    assert_eq!(
        changed,
        source.replace("\"x\":-300,\"y\":-200,", "\"x\":1,\"y\":2,")
    );
    for element in odd.iter().chain(&odd_edges) {
        assert!(changed.contains(element), "{element}");
    }
    // A hidden element's ID is still taken.
    assert!(
        edit_canvas(
            &source,
            CanvasChange::Insert {
                id: "u1".into(),
                kind: "text".into(),
                content: "x".into(),
                x: 0,
                y: 0
            }
        )
        .is_err()
    );
    // Hidden elements cannot be targeted.
    assert!(edit_canvas(&source, CanvasChange::Remove { id: "u2".into() }).is_err());
    // Removing a card also removes hidden connections that name it.
    let removed = edit_canvas(&source, CanvasChange::Remove { id: "f00d".into() }).unwrap();
    assert!(!removed.contains("\"d2\"") && !removed.contains("\"e2\""));
    assert!(removed.contains(odd_edges[0]) && removed.contains(odd_edges[3]));
}

/// Optional fields Obsidian or plugins may leave empty or mistyped no longer
/// hide anything, and fractional coordinates are rounded for display.
#[test]
fn lenient_optional_fields_and_fractional_positions() {
    let source = r#"{"nodes":[{"id":"a","type":"text","text":null,"x":10.6,"y":-3.2,"width":100,"height":50.4,"color":7},{"id":"b","type":"group","x":0,"y":0,"width":10,"height":10}],"edges":[{"id":"w","fromNode":"a","toNode":"b","label":null,"fromSide":3}]}"#;
    let scene = inspect_canvas(source).unwrap();
    let a = &scene.cards[0];
    assert_eq!((a.x, a.y, a.width, a.height), (11, -3, 100, 50));
    assert_eq!((a.caption.as_str(), a.color.as_str()), ("", ""));
    assert_eq!(scene.wires[0].label, "");
    // Moving to the rounded position changes nothing.
    assert_eq!(move_card(source, "a", 11, -3), source);
    // A field the card lacks is appended after its last field.
    let labelled = edit_canvas(
        source,
        CanvasChange::Update {
            id: "b".into(),
            content: "Lake".into(),
            width: 10,
            height: 10,
        },
    )
    .unwrap();
    assert_eq!(
        labelled,
        source.replace("\"height\":10}", "\"height\":10,\"label\":\"Lake\"}")
    );
}

/// The layout `serde_json::to_string_pretty` wrote before this change.
#[test]
fn pretty_printed_canvases_keep_their_layout() {
    let source = "{\n  \"edges\": [],\n  \"nodes\": [\n    {\n      \"height\": 50,\n      \"id\": \"a\",\n      \"text\": \"x\",\n      \"type\": \"text\",\n      \"width\": 50,\n      \"x\": 4,\n      \"y\": 7\n    }\n  ]\n}\n";
    assert_eq!(
        move_card(source, "a", 5, 7),
        source.replace("\"x\": 4", "\"x\": 5")
    );
    let inserted = edit_canvas(
        source,
        CanvasChange::Insert {
            id: "b".into(),
            kind: "group".into(),
            content: "Lake".into(),
            x: 0,
            y: 0,
        },
    )
    .unwrap();
    assert_eq!(inserted.matches("\n    {").count(), 2);
    assert!(inserted.contains("\n    },\n    {\"id\":\"b\""));
    let connected = edit_canvas(
        &inserted,
        CanvasChange::Connect {
            id: "w".into(),
            source: "a".into(),
            target: "b".into(),
            label: "joins".into(),
        },
    )
    .unwrap();
    assert!(connected.contains(
        "\"edges\": [{\"id\":\"w\",\"fromNode\":\"a\",\"toNode\":\"b\",\"label\":\"joins\"}]"
    ));
    assert_eq!(inspect_canvas(&connected).unwrap().wires.len(), 1);
    // A blank or minimal file gains the lists it needs.
    let fresh = edit_canvas(
        "",
        CanvasChange::Insert {
            id: "a".into(),
            kind: "text".into(),
            content: "x".into(),
            x: 0,
            y: 0,
        },
    )
    .unwrap();
    assert_eq!(
        fresh,
        "{\"nodes\":[{\"id\":\"a\",\"type\":\"text\",\"text\":\"x\",\"x\":0,\"y\":0,\"width\":250,\"height\":160}]}"
    );
    assert_eq!(inspect_canvas(&fresh).unwrap().cards.len(), 1);
}

/// An element with a repeated key cannot be read as an object, but a new card
/// must still not take an ID it spells: connections may already name it.
#[test]
fn ids_of_unreadable_elements_stay_reserved() {
    let source = r#"{"nodes":[{"id":"dup","id":"other","type":"text","text":"z","x":0,"y":0,"width":10,"height":10},{"id":"a","type":"text","text":"keep","x":0,"y":0,"width":10,"height":10}],"edges":[{"id":"e","fromNode":"a","toNode":"dup"}]}"#;
    for id in ["dup", "other", "e"] {
        let insert = CanvasChange::Insert {
            id: id.into(),
            kind: "text".into(),
            content: "x".into(),
            x: 0,
            y: 0,
        };
        assert!(edit_canvas(source, insert).is_err(), "{id}");
    }
    let insert = CanvasChange::Insert {
        id: "fresh".into(),
        kind: "text".into(),
        content: "x".into(),
        x: 0,
        y: 0,
    };
    assert!(edit_canvas(source, insert).is_ok());
}

#[test]
fn removal_distinguishes_wire_indices_from_card_endpoints() {
    let hidden = r#"{"id":"e2", "plugin":1.00},{"id":"other","fromNode":"e2","toNode":"g1"},{"id":"g1","plugin":true}"#;
    let visible = r#"{"id":"e2","fromNode":"f00d","toNode":"8132d4d1b5a5f2b4","toEnd":"none"}"#;
    let duplicate = r#"{"id":"e2","fromNode":"f00d","toNode":"g1","extra": 42}"#;
    let source = OBSIDIAN.replace(visible, &format!("{hidden},{visible},{duplicate}"));
    let removed = edit_canvas(&source, CanvasChange::Remove { id: "e2".into() }).unwrap();
    assert_eq!(
        removed,
        OBSIDIAN.replace(visible, &format!("{hidden},{duplicate}"))
    );

    let removed = edit_canvas(&source, CanvasChange::Remove { id: "g1".into() }).unwrap();
    assert!(removed.contains(r#"{"id":"g1","plugin":true}"#));
    assert!(!removed.contains(r#""toNode":"g1""#));
    assert!(removed.contains(visible));
}

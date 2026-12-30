//! JSON Canvas mutations rewrite only the bytes they change. Every other
//! byte of the file, including key order, indentation, number formatting,
//! unknown fields and elements Cairn cannot show, is kept as written, so an
//! edit diffs against what Obsidian wrote as one line rather than the whole
//! file.
use crate::Failure;
use serde::{
    Deserialize, Deserializer,
    de::{Error, MapAccess, Visitor},
};
use serde_json::value::RawValue;
use std::collections::HashSet;
use std::fmt;
use std::ops::Range;

/// The largest canvas read or written.
const MAX_CANVAS_BYTES: usize = 16 * 1024 * 1024;

/// An object's fields in file order, each value still raw text borrowed from
/// the source. Duplicate keys are rejected, as before.
struct Fields<'a>(Vec<(String, &'a RawValue)>);

impl<'de: 'a, 'a> Deserialize<'de> for Fields<'a> {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct Ordered<'a>(std::marker::PhantomData<&'a ()>);
        impl<'de: 'a, 'a> Visitor<'de> for Ordered<'a> {
            type Value = Fields<'a>;
            fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result {
                f.write_str("a JSON object")
            }
            fn visit_map<M: MapAccess<'de>>(self, mut map: M) -> Result<Fields<'a>, M::Error> {
                let mut fields = Vec::new();
                let mut seen = HashSet::new();
                while let Some((k, v)) = map.next_entry::<String, &'de RawValue>()? {
                    if !seen.insert(k.clone()) {
                        return Err(M::Error::custom("duplicate canvas field"));
                    }
                    fields.push((k, v));
                }
                Ok(Fields(fields))
            }
        }
        d.deserialize_map(Ordered(std::marker::PhantomData))
    }
}

fn invalid(message: impl ToString) -> Failure {
    Failure::Invalid {
        reason: message.to_string(),
    }
}

impl<'a> Fields<'a> {
    fn raw(&self, key: &str) -> Option<&'a RawValue> {
        self.0.iter().find(|(k, _)| k == key).map(|(_, v)| *v)
    }
    /// A required field of type `T`, or `None` if missing or mistyped.
    fn get<T: serde::de::DeserializeOwned>(&self, key: &str) -> Option<T> {
        serde_json::from_str(self.raw(key)?.get()).ok()
    }
    /// An optional field: absent or `null` reads as the default.
    fn optional<T: serde::de::DeserializeOwned + Default>(&self, key: &str) -> Option<T> {
        match self.raw(key) {
            None => Some(T::default()),
            Some(raw) if raw.get() == "null" => Some(T::default()),
            Some(raw) => serde_json::from_str(raw.get()).ok(),
        }
    }
    /// A presentational field: anything unreadable reads as the default.
    fn lenient<T: serde::de::DeserializeOwned + Default>(&self, key: &str) -> T {
        self.optional(key).unwrap_or_default()
    }
    /// A coordinate or size: a JSON number, rounded to a whole number.
    fn whole(&self, key: &str) -> Option<i32> {
        let number: f64 = self.get(key)?;
        let rounded = number.round();
        // In range, so the cast is exact.
        (rounded.is_finite() && rounded.abs() <= f64::from(i32::MAX)).then_some(rounded as i32)
    }
}

#[derive(uniffi::Record, Debug)]
pub struct CanvasCard {
    pub id: String,
    pub kind: String,
    pub caption: String,
    pub color: String,
    pub x: i32,
    pub y: i32,
    pub width: i32,
    pub height: i32,
}
#[derive(uniffi::Record, Debug)]
pub struct CanvasWire {
    pub id: String,
    pub source: String,
    pub target: String,
    pub label: String,
    pub start_side: String,
    pub end_side: String,
    pub arrow: bool,
    pub color: String,
}
#[derive(uniffi::Record, Debug)]
pub struct CanvasScene {
    pub cards: Vec<CanvasCard>,
    pub wires: Vec<CanvasWire>,
}

fn caption(kind: &str) -> Option<&'static str> {
    match kind {
        "text" => Some("text"),
        "group" => Some("label"),
        "link" => Some("url"),
        "file" => Some("file"),
        _ => None,
    }
}

/// Byte range of a raw value borrowed from `source`.
fn span(source: &str, raw: &RawValue) -> Range<usize> {
    let start = raw.get().as_ptr() as usize - source.as_ptr() as usize;
    start..start + raw.get().len()
}

/// A JSON object in the source: its byte range and its fields.
struct Object<'a> {
    span: Range<usize>,
    fields: Fields<'a>,
}

/// A JSON array in the source: its byte range and its elements' ranges.
struct List {
    span: Range<usize>,
    items: Vec<Range<usize>>,
}

/// One element of `nodes` or `edges`: its range, and its fields when it is
/// an object at all.
struct Element<'a> {
    span: Range<usize>,
    object: Option<Object<'a>>,
}

struct Document<'a> {
    source: &'a str,
    root: Object<'a>,
    nodes: Option<List>,
    edges: Option<List>,
    node_items: Vec<Element<'a>>,
    edge_items: Vec<Element<'a>>,
}

/// Every string value of an `id` key in one JSON object, repeated keys included.
struct SpelledIds(Vec<String>);

impl<'de> serde::Deserialize<'de> for SpelledIds {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct Visitor;
        impl<'de> serde::de::Visitor<'de> for Visitor {
            type Value = SpelledIds;
            fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
                f.write_str("a JSON object")
            }
            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<Self::Value, A::Error> {
                let mut ids = Vec::new();
                while let Some(key) = map.next_key::<String>()? {
                    if key == "id" {
                        if let serde_json::Value::String(id) = map.next_value()? {
                            ids.push(id);
                        }
                    } else {
                        map.next_value::<serde::de::IgnoredAny>()?;
                    }
                }
                Ok(SpelledIds(ids))
            }
        }
        deserializer.deserialize_map(Visitor)
    }
}

/// What Cairn shows, plus where each shown element lives in the file.
struct Scene {
    cards: Vec<(usize, CanvasCard)>,
    wires: Vec<(usize, CanvasWire)>,
    /// Every string `id` in the file, shown or not, so new elements never
    /// collide with one Cairn cannot display.
    ids: HashSet<String>,
}

impl<'a> Document<'a> {
    fn parse(source: &'a str) -> Result<Self, Failure> {
        if source.len() > MAX_CANVAS_BYTES {
            return Err(invalid("Canvas exceeds 16 MiB"));
        }
        let source = if source.trim().is_empty() {
            "{}"
        } else {
            source
        };
        let raw: &RawValue = serde_json::from_str(source).map_err(invalid)?;
        let fields: Fields = serde_json::from_str(raw.get()).map_err(invalid)?;
        let root = Object {
            span: span(source, raw),
            fields,
        };
        let list = |key: &str| -> Result<Option<(List, Vec<Element<'a>>)>, Failure> {
            let Some(raw) = root.fields.raw(key) else {
                return Ok(None);
            };
            let items: Vec<&RawValue> = serde_json::from_str(raw.get())
                .map_err(|_| invalid(format!("Canvas {key} must be a list")))?;
            let elements = items
                .iter()
                .map(|item| Element {
                    span: span(source, item),
                    object: serde_json::from_str(item.get()).ok().map(|fields| Object {
                        span: span(source, item),
                        fields,
                    }),
                })
                .collect::<Vec<_>>();
            let list = List {
                span: span(source, raw),
                items: elements.iter().map(|e| e.span.clone()).collect(),
            };
            Ok(Some((list, elements)))
        };
        let (nodes, node_items) = list("nodes")?.unzip();
        let (edges, edge_items) = list("edges")?.unzip();
        Ok(Self {
            source,
            root,
            nodes,
            edges,
            node_items: node_items.unwrap_or_default(),
            edge_items: edge_items.unwrap_or_default(),
        })
    }

    /// Cards and wires Cairn can show. An element it cannot (an unknown
    /// type, a missing or mistyped required field, a duplicate ID, a
    /// connection to a card not shown) is skipped here and left in the file
    /// untouched.
    fn scene(&self) -> Result<Scene, Failure> {
        if self.node_items.len() > 2000 || self.edge_items.len() > 5000 {
            return Err(invalid("Canvas exceeds the display limit"));
        }
        let mut ids: HashSet<String> = self
            .node_items
            .iter()
            .chain(&self.edge_items)
            .filter_map(|e| e.object.as_ref()?.fields.get::<String>("id"))
            .collect();
        // An element Cairn cannot read as an object, such as one with a repeated
        // key, still owns every `id` it spells.
        for element in self.node_items.iter().chain(&self.edge_items) {
            if element.object.is_none()
                && let Ok(SpelledIds(found)) =
                    serde_json::from_str(&self.source[element.span.clone()])
            {
                ids.extend(found);
            }
        }
        let mut shown = HashSet::new();
        let mut cards = Vec::new();
        for (i, element) in self.node_items.iter().enumerate() {
            if let Some(card) = element.object.as_ref().and_then(|o| card(&o.fields))
                && shown.insert(card.id.clone())
            {
                cards.push((i, card));
            }
        }
        let mut wires = Vec::new();
        let mut wire_ids = HashSet::new();
        for (i, element) in self.edge_items.iter().enumerate() {
            if let Some(wire) = element.object.as_ref().and_then(|o| wire(&o.fields))
                && !shown.contains(&wire.id)
                && shown.contains(&wire.source)
                && shown.contains(&wire.target)
                && wire_ids.insert(wire.id.clone())
            {
                wires.push((i, wire));
            }
        }
        Ok(Scene { cards, wires, ids })
    }
}

fn card(node: &Fields) -> Option<CanvasCard> {
    let kind: String = node.get("type")?;
    let card = CanvasCard {
        id: node.get("id")?,
        caption: node.optional(caption(&kind)?)?,
        kind,
        color: node.lenient("color"),
        x: node.whole("x")?,
        y: node.whole("y")?,
        width: node.whole("width")?,
        height: node.whole("height")?,
    };
    (!card.id.is_empty()
        && (1..=50000).contains(&card.width)
        && (1..=50000).contains(&card.height)
        && card.x.unsigned_abs() <= 10_000_000
        && card.y.unsigned_abs() <= 10_000_000)
        .then_some(card)
}

fn wire(edge: &Fields) -> Option<CanvasWire> {
    let wire = CanvasWire {
        id: edge.get("id")?,
        source: edge.get("fromNode")?,
        target: edge.get("toNode")?,
        color: edge.lenient("color"),
        label: edge.lenient("label"),
        start_side: edge.lenient("fromSide"),
        end_side: edge.lenient("toSide"),
        arrow: edge.lenient::<String>("toEnd") != "none",
    };
    (!wire.id.is_empty()).then_some(wire)
}

#[derive(uniffi::Enum)]
pub enum CanvasChange {
    Insert {
        id: String,
        kind: String,
        content: String,
        x: i32,
        y: i32,
    },
    Update {
        id: String,
        content: String,
        width: i32,
        height: i32,
    },
    Move {
        id: String,
        x: i32,
        y: i32,
    },
    Connect {
        id: String,
        source: String,
        target: String,
        label: String,
    },
    StyleEdge {
        id: String,
        color: String,
        arrow: bool,
    },
    Remove {
        id: String,
    },
}

#[uniffi::export]
pub fn inspect_canvas(source: &str) -> Result<CanvasScene, Failure> {
    let scene = Document::parse(source)?.scene()?;
    Ok(CanvasScene {
        cards: scene.cards.into_iter().map(|(_, c)| c).collect(),
        wires: scene.wires.into_iter().map(|(_, w)| w).collect(),
    })
}

fn json(value: impl serde::Serialize) -> Result<String, Failure> {
    serde_json::to_string(&value).map_err(invalid)
}

/// Byte-range replacements, applied together.
#[derive(Default)]
struct Splices(Vec<(Range<usize>, String)>);

impl Splices {
    fn replace(&mut self, range: Range<usize>, text: String) {
        self.0.push((range, text));
    }

    /// Set fields of `object`: existing values are replaced in place, and
    /// new ones are appended after its last field in the file's own style.
    fn set(&mut self, source: &str, object: &Object, values: &[(&str, String)]) {
        let mut added = String::new();
        let (separator, colon) = style(source, object);
        let separator = separator.as_str();
        for (key, value) in values {
            if let Some(raw) = object.fields.raw(key) {
                self.replace(span(source, raw), value.clone());
            } else {
                let lead = if object.fields.0.is_empty() && added.is_empty() {
                    separator.trim_start_matches(',')
                } else {
                    separator
                };
                added.push_str(&format!("{lead}\"{key}\"{colon}{value}"));
            }
        }
        if !added.is_empty() {
            let at = object
                .fields
                .0
                .last()
                .map_or(object.span.start + 1, |(_, raw)| span(source, raw).end);
            self.replace(at..at, added);
        }
    }

    /// Append `item` to `list`, separated as its existing items are.
    fn push(&mut self, source: &str, list: &List, item: String) {
        let text = match list.items.as_slice() {
            [] => item,
            [only] => format!(",{}{item}", &source[list.span.start + 1..only.start]),
            [.., before, last] => format!("{}{item}", &source[before.end..last.start]),
        };
        let at = list.items.last().map_or(list.span.start + 1, |l| l.end);
        self.replace(at..at, text);
    }

    /// Remove the items at `doomed` (ascending) from `list` together with
    /// one separator each, leaving the rest of the list as written.
    fn remove(&mut self, list: &List, doomed: &[usize]) {
        let items = &list.items;
        let Some(first_kept) = (0..items.len()).find(|i| !doomed.contains(i)) else {
            if let Some(last) = items.last() {
                self.replace(list.span.start + 1..last.end, String::new());
            }
            return;
        };
        if first_kept > 0 {
            self.replace(items[0].start..items[first_kept].start, String::new());
        }
        for &i in doomed.iter().filter(|&&i| i > first_kept) {
            self.replace(items[i - 1].end..items[i].end, String::new());
        }
    }

    fn apply(mut self, source: &str) -> String {
        self.0.sort_by_key(|(range, _)| (range.start, range.end));
        let mut output = String::with_capacity(source.len());
        let mut cursor = 0;
        for (range, text) in self.0 {
            output.push_str(&source[cursor..range.start]);
            output.push_str(&text);
            cursor = range.end;
        }
        output.push_str(&source[cursor..]);
        output
    }
}

/// How `object` separates its fields: the text before a key (such as `,` or
/// `,\n\t\t`) and between a key and its value (such as `:` or `: `), taken
/// from its last field. Compact JSON for an empty object.
fn style<'s>(source: &'s str, object: &Object) -> (String, &'s str) {
    let values: Vec<_> = object
        .fields
        .0
        .iter()
        .map(|(_, raw)| span(source, raw))
        .collect();
    let Some(last) = values.last() else {
        return (",".into(), ":");
    };
    let before = values
        .len()
        .checked_sub(2)
        .map_or(object.span.start + 1, |i| values[i].end);
    // `between` is `<separator>"<key>"<colon>`; the key may hold escapes.
    // Before a lone field the separator is only indentation.
    let between = &source[before..last.start];
    let open = between.find('"').unwrap_or(0);
    let mut escaped = false;
    let close = between[open + 1..]
        .char_indices()
        .find_map(|(i, c)| {
            let end = !escaped && c == '"';
            escaped = !escaped && c == '\\';
            end.then_some(open + 1 + i)
        })
        .unwrap_or(open);
    let separator = &between[..open];
    let separator = if values.len() > 1 {
        separator.to_owned()
    } else {
        format!(",{separator}")
    };
    (separator, &between[close + 1..])
}

#[uniffi::export]
pub fn edit_canvas(source: &str, change: CanvasChange) -> Result<String, Failure> {
    let doc = Document::parse(source)?;
    let scene = doc.scene()?;
    let card = |id: &str| {
        scene
            .cards
            .iter()
            .find(|(_, card)| card.id == id)
            .ok_or_else(|| invalid("Card unavailable"))
    };
    let node = |i: usize| {
        doc.node_items[i]
            .object
            .as_ref()
            .ok_or_else(|| invalid("Card unavailable"))
    };
    let fresh = |id: &str| {
        if id.is_empty() || scene.ids.contains(id) {
            Err(invalid("Duplicate ID or unsupported card dimensions"))
        } else {
            Ok(())
        }
    };
    let validate_target = |kind: &str, content: &str| {
        if matches!(kind, "file" | "link") && content.trim().is_empty() {
            return Err(invalid("Enter a file path or URL for this card"));
        }
        Ok(())
    };
    let mut splices = Splices::default();
    let target = match change {
        CanvasChange::Insert {
            id,
            kind,
            content,
            x,
            y,
        } => {
            validate_target(&kind, &content)?;
            fresh(&id)?;
            let field = caption(&kind).ok_or_else(|| invalid("Unknown canvas node type"))?;
            let item = format!(
                "{{\"id\":{},\"type\":{},\"{field}\":{},\"x\":{x},\"y\":{y},\"width\":250,\"height\":160}}",
                json(&id)?,
                json(&kind)?,
                json(&content)?,
            );
            append(&mut splices, &doc, "nodes", doc.nodes.as_ref(), item);
            Some(id)
        }
        CanvasChange::Update {
            id,
            content,
            width,
            height,
        } => {
            let (i, card) = card(&id)?;
            validate_target(&card.kind, &content)?;
            if card.caption == content && card.width == width && card.height == height {
                return Ok(source.into());
            }
            let field = caption(&card.kind).ok_or_else(|| invalid("Card unavailable"))?;
            let mut values = Vec::new();
            if card.caption != content {
                values.push((field, json(&content)?));
            }
            if card.width != width {
                values.push(("width", width.to_string()));
            }
            if card.height != height {
                values.push(("height", height.to_string()));
            }
            splices.set(doc.source, node(*i)?, &values);
            Some(id)
        }
        CanvasChange::Move { id, x, y } => {
            let (i, card) = card(&id)?;
            if card.x == x && card.y == y {
                return Ok(source.into());
            }
            let mut values = Vec::new();
            if card.x != x {
                values.push(("x", x.to_string()));
            }
            if card.y != y {
                values.push(("y", y.to_string()));
            }
            splices.set(doc.source, node(*i)?, &values);
            Some(id)
        }
        CanvasChange::Connect {
            id,
            source: from,
            target: to,
            label,
        } => {
            fresh(&id)?;
            card(&from)
                .and(card(&to))
                .map_err(|_| invalid("Duplicate ID or missing connection endpoint"))?;
            let label = if label.is_empty() {
                String::new()
            } else {
                format!(",\"label\":{}", json(&label)?)
            };
            let item = format!(
                "{{\"id\":{},\"fromNode\":{},\"toNode\":{}{label}}}",
                json(&id)?,
                json(&from)?,
                json(&to)?,
            );
            append(&mut splices, &doc, "edges", doc.edges.as_ref(), item);
            Some(id)
        }
        CanvasChange::StyleEdge { id, color, arrow } => {
            if !matches!(color.as_str(), "1" | "2" | "3" | "4" | "5" | "6") {
                return Err(invalid("Choose a Canvas palette color"));
            }
            let (i, _) = scene
                .wires
                .iter()
                .find(|(_, wire)| wire.id == id)
                .ok_or_else(|| invalid("Connection unavailable"))?;
            let edge = doc.edge_items[*i]
                .object
                .as_ref()
                .ok_or_else(|| invalid("Missing edge"))?;
            splices.set(
                doc.source,
                edge,
                &[
                    ("color", json(&color)?),
                    ("fromEnd", json("none")?),
                    ("toEnd", json(if arrow { "arrow" } else { "none" })?),
                ],
            );
            Some(id)
        }
        CanvasChange::Remove { id } => {
            let doomed: Vec<usize> = if let Ok((i, _)) = card(&id) {
                if let Some(nodes) = &doc.nodes {
                    splices.remove(nodes, &[*i]);
                }
                // Include hidden connections, but only when they name this card.
                doc.edge_items
                    .iter()
                    .enumerate()
                    .filter(|(_, e)| {
                        e.object.as_ref().is_some_and(|o| {
                            ["fromNode", "toNode"]
                                .iter()
                                .any(|key| o.fields.get::<String>(key).as_deref() == Some(&id))
                        })
                    })
                    .map(|(i, _)| i)
                    .collect()
            } else {
                // Hidden edges can reuse the visible wire's ID.
                let (index, _) = scene
                    .wires
                    .iter()
                    .find(|(_, w)| w.id == id)
                    .ok_or_else(|| invalid("Connection unavailable"))?;
                vec![*index]
            };
            if let (Some(edges), false) = (&doc.edges, doomed.is_empty()) {
                splices.remove(edges, &doomed);
            }
            None
        }
    };
    let output = splices.apply(doc.source);
    if output.len() > MAX_CANVAS_BYTES {
        return Err(invalid("Canvas exceeds 16 MiB"));
    }
    // The edited element must still be one Cairn can show.
    let after = Document::parse(&output)?.scene()?;
    if let Some(id) = target
        && !after.cards.iter().any(|(_, c)| c.id == id)
        && !after.wires.iter().any(|(_, w)| w.id == id)
    {
        return Err(invalid("Duplicate ID or unsupported card dimensions"));
    }
    Ok(output)
}

/// Append `item` to the root list `key`, adding the list if it is missing.
fn append(splices: &mut Splices, doc: &Document, key: &str, list: Option<&List>, item: String) {
    match list {
        Some(list) => splices.push(doc.source, list, item),
        None => splices.set(doc.source, &doc.root, &[(key, format!("[{item}]"))]),
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn preserves_unknown_and_removes_incident_edges() {
        let original = r#"{"nodes":[{"id":"a","type":"text","text":"x","x":4,"y":7,"width":50,"height":50,"meta":{"key":987654321987654321987654321}}],"custom":[1.0000]}"#;
        assert_eq!(
            edit_canvas(
                original,
                CanvasChange::Move {
                    id: "a".into(),
                    x: 4,
                    y: 7
                }
            )
            .unwrap(),
            original
        );
        assert!(
            edit_canvas(
                original,
                CanvasChange::Remove {
                    id: "unknown".into()
                }
            )
            .is_err()
        );
        for kind in ["file", "link"] {
            assert!(
                edit_canvas(
                    original,
                    CanvasChange::Insert {
                        id: "b".into(),
                        kind: kind.into(),
                        content: "   ".into(),
                        x: 0,
                        y: 0
                    }
                )
                .is_err()
            );
        }
        let changed = edit_canvas(
            original,
            CanvasChange::Move {
                id: "a".into(),
                x: 99,
                y: 12,
            },
        )
        .unwrap();
        assert!(changed.contains("987654321987654321987654321") && changed.contains("1.0000"));
        let next = edit_canvas(
            &changed,
            CanvasChange::Insert {
                id: "b".into(),
                kind: "group".into(),
                content: "Lake".into(),
                x: 0,
                y: 0,
            },
        )
        .unwrap();
        let linked = edit_canvas(
            &next,
            CanvasChange::Connect {
                id: "join".into(),
                source: "a".into(),
                target: "b".into(),
                label: "joins".into(),
            },
        )
        .unwrap();
        let linked = linked.replace(r#""joins""#, r#""joins","fromEnd":"arrow","custom":1.000"#);
        let linked = edit_canvas(
            &linked,
            CanvasChange::StyleEdge {
                id: "join".into(),
                color: "4".into(),
                arrow: false,
            },
        )
        .unwrap();
        let wires = inspect_canvas(&linked).unwrap().wires;
        assert_eq!(wires.len(), 1);
        assert_eq!(wires[0].color, "4");
        assert!(!wires[0].arrow);
        assert!(linked.contains(r#""fromEnd":"none""#));
        assert!(linked.contains(r#""custom":1.000"#));
        let deleted = edit_canvas(&linked, CanvasChange::Remove { id: "a".into() }).unwrap();
        let result = inspect_canvas(&deleted).unwrap();
        assert!(result.wires.is_empty());
        assert_eq!(result.cards.len(), 1);
        assert!(inspect_canvas(r#"{"nodes":[],"nodes":[]}"#).is_err());
    }
}

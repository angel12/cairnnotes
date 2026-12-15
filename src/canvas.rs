//! JSON Canvas mutations replace individual fields only. Unknown values stay
//! raw, including large integers and nested plugin metadata.
use crate::Failure;
use serde::{
    Deserialize, Deserializer,
    de::{Error, MapAccess, Visitor},
};
use serde_json::value::{RawValue, to_raw_value};
use std::collections::{BTreeMap, HashSet};
use std::fmt;

#[derive(Default, serde::Serialize)]
#[serde(transparent)]
struct Fields(BTreeMap<String, Box<RawValue>>);

impl<'de> Deserialize<'de> for Fields {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct Unique;
        impl<'de> Visitor<'de> for Unique {
            type Value = Fields;
            fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result {
                f.write_str("a JSON object")
            }
            fn visit_map<M: MapAccess<'de>>(self, mut map: M) -> Result<Fields, M::Error> {
                let mut fields = Fields::default();
                while let Some((k, v)) = map.next_entry()? {
                    if fields.0.insert(k, v).is_some() {
                        return Err(M::Error::custom("duplicate canvas field"));
                    }
                }
                Ok(fields)
            }
        }
        d.deserialize_map(Unique)
    }
}

fn invalid(message: impl ToString) -> Failure {
    Failure::Invalid {
        reason: message.to_string(),
    }
}
impl Fields {
    fn get<T: serde::de::DeserializeOwned>(&self, key: &str) -> Result<T, Failure> {
        let raw = self
            .0
            .get(key)
            .ok_or_else(|| invalid(format!("Missing {key}")))?;
        serde_json::from_str(raw.get()).map_err(invalid)
    }
    fn optional<T: serde::de::DeserializeOwned + Default>(&self, key: &str) -> Result<T, Failure> {
        if self.0.contains_key(key) {
            self.get(key)
        } else {
            Ok(T::default())
        }
    }
    fn set(&mut self, key: &str, value: impl serde::Serialize) -> Result<(), Failure> {
        self.0
            .insert(key.into(), to_raw_value(&value).map_err(invalid)?);
        Ok(())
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
}
#[derive(uniffi::Record, Debug)]
pub struct CanvasScene {
    pub cards: Vec<CanvasCard>,
    pub wires: Vec<CanvasWire>,
}

fn caption(kind: &str) -> Result<&'static str, Failure> {
    match kind {
        "text" => Ok("text"),
        "group" => Ok("label"),
        "link" => Ok("url"),
        "file" => Ok("file"),
        _ => Err(invalid("Unknown canvas node type")),
    }
}

struct Document {
    root: Fields,
    nodes: Vec<Fields>,
    edges: Vec<Fields>,
}
impl Document {
    fn parse(source: &str) -> Result<Self, Failure> {
        if source.len() > 16 * 1024 * 1024 {
            return Err(invalid("Canvas exceeds 16 MiB"));
        }
        let root: Fields = if source.trim().is_empty() {
            Fields::default()
        } else {
            serde_json::from_str(source).map_err(invalid)?
        };
        Ok(Self {
            nodes: root.optional("nodes")?,
            edges: root.optional("edges")?,
            root,
        })
    }
    fn scene(&self) -> Result<CanvasScene, Failure> {
        if self.nodes.len() > 2000 || self.edges.len() > 5000 {
            return Err(invalid("Canvas exceeds the display limit"));
        }
        let mut ids = HashSet::new();
        let mut cards = Vec::new();
        for node in &self.nodes {
            let kind: String = node.get("type")?;
            let card = CanvasCard {
                id: node.get("id")?,
                caption: node.optional(caption(&kind)?)?,
                kind,
                color: node.optional("color")?,
                x: node
                    .get("x")
                    .map_err(|_| invalid("Canvas x must be a whole number"))?,
                y: node
                    .get("y")
                    .map_err(|_| invalid("Canvas y must be a whole number"))?,
                width: node
                    .get("width")
                    .map_err(|_| invalid("Canvas width must be a whole number"))?,
                height: node
                    .get("height")
                    .map_err(|_| invalid("Canvas height must be a whole number"))?,
            };
            if card.id.is_empty()
                || !ids.insert(card.id.clone())
                || !(1..=50000).contains(&card.width)
                || !(1..=50000).contains(&card.height)
                || card.x.unsigned_abs() > 10_000_000
                || card.y.unsigned_abs() > 10_000_000
            {
                return Err(invalid("Duplicate ID or unsupported card dimensions"));
            }
            cards.push(card);
        }
        let mut wires = Vec::new();
        let mut edge_ids = HashSet::new();
        for edge in &self.edges {
            let wire = CanvasWire {
                id: edge.get("id")?,
                source: edge.get("fromNode")?,
                target: edge.get("toNode")?,
                label: edge.optional("label")?,
                start_side: edge.optional("fromSide")?,
                end_side: edge.optional("toSide")?,
                arrow: edge.optional::<String>("toEnd")? != "none",
            };
            if wire.id.is_empty()
                || ids.contains(&wire.id)
                || !edge_ids.insert(wire.id.clone())
                || !ids.contains(&wire.source)
                || !ids.contains(&wire.target)
            {
                return Err(invalid("Duplicate ID or missing connection endpoint"));
            }
            wires.push(wire);
        }
        Ok(CanvasScene { cards, wires })
    }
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
    Remove {
        id: String,
    },
}

#[uniffi::export]
pub fn inspect_canvas(source: &str) -> Result<CanvasScene, Failure> {
    Document::parse(source)?.scene()
}

#[uniffi::export]
pub fn edit_canvas(source: &str, change: CanvasChange) -> Result<String, Failure> {
    let mut doc = Document::parse(source)?;
    let scene = doc.scene()?;
    let index = |id: &str| {
        scene
            .cards
            .iter()
            .position(|n| n.id == id)
            .ok_or_else(|| invalid("Card unavailable"))
    };
    let validate_target = |kind: &str, content: &str| {
        if matches!(kind, "file" | "link") && content.trim().is_empty() {
            return Err(invalid("Enter a file path or URL for this card"));
        }
        Ok(())
    };
    match change {
        CanvasChange::Insert {
            id,
            kind,
            content,
            x,
            y,
        } => {
            validate_target(&kind, &content)?;
            let mut n = Fields::default();
            n.set("id", id)?;
            n.set("type", &kind)?;
            n.set(caption(&kind)?, content)?;
            n.set("x", x)?;
            n.set("y", y)?;
            n.set("width", 250)?;
            n.set("height", 160)?;
            doc.nodes.push(n);
        }
        CanvasChange::Update {
            id,
            content,
            width,
            height,
        } => {
            let i = index(&id)?;
            let card = &scene.cards[i];
            validate_target(&card.kind, &content)?;
            if card.caption == content && card.width == width && card.height == height {
                return Ok(source.into());
            }
            let n = &mut doc.nodes[i];
            n.set(caption(&scene.cards[i].kind)?, content)?;
            n.set("width", width)?;
            n.set("height", height)?;
        }
        CanvasChange::Move { id, x, y } => {
            let i = index(&id)?;
            if scene.cards[i].x == x && scene.cards[i].y == y {
                return Ok(source.into());
            }
            let n = &mut doc.nodes[i];
            n.set("x", x)?;
            n.set("y", y)?;
        }
        CanvasChange::Connect {
            id,
            source,
            target,
            label,
        } => {
            let mut e = Fields::default();
            e.set("id", id)?;
            e.set("fromNode", source)?;
            e.set("toNode", target)?;
            if !label.is_empty() {
                e.set("label", label)?;
            }
            doc.edges.push(e);
        }
        CanvasChange::Remove { id } => {
            if let Ok(i) = index(&id) {
                doc.nodes.remove(i);
            } else if !scene.wires.iter().any(|w| w.id == id) {
                return Err(invalid("Connection unavailable"));
            }
            let mut wires = scene.wires.iter();
            doc.edges.retain(|_| {
                wires
                    .next()
                    .is_some_and(|w| w.id != id && w.source != id && w.target != id)
            });
        }
    }
    doc.scene()?;
    doc.root.set("nodes", doc.nodes)?;
    doc.root.set("edges", doc.edges)?;
    let output = serde_json::to_string_pretty(&doc.root).map_err(invalid)? + "\n";
    if output.len() > 16 * 1024 * 1024 {
        return Err(invalid("Canvas exceeds 16 MiB"));
    }
    Ok(output)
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
        assert_eq!(inspect_canvas(&linked).unwrap().wires.len(), 1);
        let deleted = edit_canvas(&linked, CanvasChange::Remove { id: "a".into() }).unwrap();
        let result = inspect_canvas(&deleted).unwrap();
        assert!(result.wires.is_empty());
        assert_eq!(result.cards.len(), 1);
        assert!(inspect_canvas(r#"{"nodes":[],"nodes":[]}"#).is_err());
    }
}

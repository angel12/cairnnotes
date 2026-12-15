//! YAML parsing with a bound on total work, for files from shared vaults.
//!
//! YAML aliases replay an anchored node wherever they appear, so a few hundred
//! bytes can expand into billions of nodes ("billion laughs"). serde_yaml_ng
//! bounds nesting depth but not expansion. This parser counts every node the
//! deserializer produces, alias replays included, and stops at a budget
//! proportional to the input before the expansion can exhaust memory or time.
use serde::de::{
    self, DeserializeOwned, DeserializeSeed, EnumAccess, Error as _, MapAccess, SeqAccess,
    VariantAccess, Visitor,
};
use serde_yaml_ng::{Mapping, Value, value::TaggedValue};
use std::cell::Cell;

/// Every node costs one unit and every scalar or tag costs its length, so
/// replaying a long anchored string is charged for the bytes it copies.
/// Without aliases a document costs at most about twice its size; allow
/// generous reuse of anchors on top of that.
fn budget(source: &str) -> usize {
    source.len().saturating_mul(4).saturating_add(256)
}

/// Parse `source` into a `Value`, refusing alias expansion beyond the budget.
pub(crate) fn value(source: &str) -> Result<Value, String> {
    budgeted(source, true)
}

fn budgeted(source: &str, strict: bool) -> Result<Value, String> {
    let remaining = Cell::new(budget(source));
    Node {
        remaining: &remaining,
        strict,
    }
    .deserialize(serde_yaml_ng::Deserializer::from_str(source))
    .map_err(|e| e.to_string())
}

/// Parse `source` into `T` once the budgeted pass has shown its expansion is
/// bounded. The typed parse runs on the source itself so scalars keep
/// serde_yaml_ng's typed semantics (for example `name: 2026` as a string).
pub(crate) fn from_str<T: DeserializeOwned>(source: &str) -> Result<T, String> {
    // Only measure here: duplicate keys and other typing are left to `T`.
    budgeted(source, false)?;
    serde_yaml_ng::from_str(source).map_err(|e| e.to_string())
}

#[derive(Clone, Copy)]
struct Node<'a> {
    remaining: &'a Cell<usize>,
    /// Reject duplicate keys, as `serde_yaml_ng::Value` does.
    strict: bool,
}

impl Node<'_> {
    fn charge<E: de::Error>(self) -> Result<(), E> {
        self.charge_bytes(0)
    }

    /// One unit for the node plus one per byte it copies.
    fn charge_bytes<E: de::Error>(self, bytes: usize) -> Result<(), E> {
        match self.remaining.get().checked_sub(bytes.saturating_add(1)) {
            Some(left) => {
                self.remaining.set(left);
                Ok(())
            }
            None => Err(E::custom(
                "YAML expands too far (aliases or size exceed the parsing budget)",
            )),
        }
    }
}

impl<'de> DeserializeSeed<'de> for Node<'_> {
    type Value = Value;
    fn deserialize<D: de::Deserializer<'de>>(self, deserializer: D) -> Result<Value, D::Error> {
        deserializer.deserialize_any(self)
    }
}

impl<'de> Visitor<'de> for Node<'_> {
    type Value = Value;

    fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
        f.write_str("any YAML value")
    }

    fn visit_bool<E: de::Error>(self, v: bool) -> Result<Value, E> {
        self.charge()?;
        Ok(Value::Bool(v))
    }
    fn visit_i64<E: de::Error>(self, v: i64) -> Result<Value, E> {
        self.charge()?;
        Ok(Value::Number(v.into()))
    }
    fn visit_u64<E: de::Error>(self, v: u64) -> Result<Value, E> {
        self.charge()?;
        Ok(Value::Number(v.into()))
    }
    fn visit_f64<E: de::Error>(self, v: f64) -> Result<Value, E> {
        self.charge()?;
        Ok(Value::Number(v.into()))
    }
    fn visit_str<E: de::Error>(self, v: &str) -> Result<Value, E> {
        self.charge_bytes(v.len())?;
        Ok(Value::String(v.to_owned()))
    }
    fn visit_string<E: de::Error>(self, v: String) -> Result<Value, E> {
        self.charge_bytes(v.len())?;
        Ok(Value::String(v))
    }
    fn visit_unit<E: de::Error>(self) -> Result<Value, E> {
        self.charge()?;
        Ok(Value::Null)
    }
    fn visit_none<E: de::Error>(self) -> Result<Value, E> {
        self.visit_unit()
    }
    fn visit_some<D: de::Deserializer<'de>>(self, deserializer: D) -> Result<Value, D::Error> {
        self.deserialize(deserializer)
    }
    fn visit_newtype_struct<D: de::Deserializer<'de>>(
        self,
        deserializer: D,
    ) -> Result<Value, D::Error> {
        self.deserialize(deserializer)
    }

    fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Value, A::Error> {
        self.charge()?;
        let mut items = Vec::new();
        while let Some(item) = seq.next_element_seed(self)? {
            items.push(item);
        }
        Ok(Value::Sequence(items))
    }

    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Value, A::Error> {
        self.charge()?;
        let mut mapping = Mapping::new();
        while let Some(key) = map.next_key_seed(self)? {
            let value = map.next_value_seed(self)?;
            match mapping.entry(key) {
                serde_yaml_ng::mapping::Entry::Occupied(mut entry) if !self.strict => {
                    entry.insert(value);
                }
                serde_yaml_ng::mapping::Entry::Occupied(entry) => {
                    return Err(A::Error::custom(format!(
                        "duplicate entry with key {:?}",
                        entry.key()
                    )));
                }
                serde_yaml_ng::mapping::Entry::Vacant(entry) => {
                    entry.insert(value);
                }
            }
        }
        Ok(Value::Mapping(mapping))
    }

    fn visit_enum<A: EnumAccess<'de>>(self, data: A) -> Result<Value, A::Error> {
        self.charge()?;
        let (tag, contents): (String, _) = data.variant()?;
        if tag.is_empty() {
            return Err(A::Error::custom("empty YAML tag"));
        }
        self.charge_bytes(tag.len())?;
        let value = contents.newtype_variant_seed(self)?;
        Ok(Value::Tagged(Box::new(TaggedValue {
            tag: serde_yaml_ng::value::Tag::new(tag),
            value,
        })))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn matches_the_plain_parser_on_ordinary_yaml() {
        for source in [
            "",
            "a: 1\nb: [x, 'y', 2.5, true, null]\nc: {d: -3}",
            "tags:\n  - trail\n  - camp\ndate: 2026-12-14\nnested:\n  deep: [[1], [2, [3]]]",
            "base: &base {x: 1}\nother: *base",
            "!custom tagged",
            "big: 18446744073709551615\nneg: -9223372036854775808",
        ] {
            let plain: Value = serde_yaml_ng::from_str(source).unwrap();
            assert_eq!(value(source).unwrap(), plain, "{source:?}");
        }
    }

    #[test]
    fn rejects_duplicate_keys_like_the_plain_parser() {
        assert!(serde_yaml_ng::from_str::<Value>("a: 1\na: 2").is_err());
        assert!(value("a: 1\na: 2").is_err());
    }

    fn laughs(levels: usize) -> String {
        let mut source = String::from("a0: &a0 [lol, lol, lol, lol, lol, lol, lol, lol, lol]\n");
        for i in 1..levels {
            let refs = vec![format!("*a{}", i - 1); 9].join(", ");
            source.push_str(&format!("a{i}: &a{i} [{refs}]\n"));
        }
        source
    }

    #[test]
    fn alias_bombs_stop_quickly() {
        let started = std::time::Instant::now();
        let error = value(&laughs(10)).unwrap_err();
        assert!(error.contains("expands too far"), "{error}");
        assert!(started.elapsed() < std::time::Duration::from_secs(2));
    }

    #[test]
    fn long_scalar_replays_are_charged_by_size() {
        // An 8 KiB anchored string replayed 1,000 times would copy ~8 MiB.
        let long = "x".repeat(8 * 1024);
        let mut source = format!("a: &s {long}\nb: [");
        source.push_str(&vec!["*s"; 1_000].join(", "));
        source.push_str("]\n");
        assert!(value(&source).unwrap_err().contains("expands too far"));
        #[derive(serde::Deserialize)]
        struct Any {}
        assert!(from_str::<Any>(&source).is_err());
    }

    #[test]
    fn typed_parsing_keeps_plain_scalar_strings() {
        #[derive(serde::Deserialize)]
        struct View {
            name: String,
        }
        #[derive(serde::Deserialize)]
        struct Def {
            views: Vec<View>,
        }
        let def: Def = from_str("views: [{name: 2026}, {name: true}, {name: 1.5}]").unwrap();
        let names: Vec<_> = def.views.into_iter().map(|v| v.name).collect();
        assert_eq!(names, ["2026", "true", "1.5"]);
    }

    #[test]
    fn typed_parsing_matches_the_plain_parser() {
        use std::collections::BTreeMap;
        type Map = BTreeMap<String, Value>;
        for source in ["a: 1\na: 2", "~", "1: nope", "x: null", "a: &x 1\nb: *x"] {
            let plain = serde_yaml_ng::from_str::<Map>(source).map_err(|e| e.to_string());
            assert_eq!(from_str::<Map>(source), plain, "{source:?}");
        }
    }

    #[test]
    fn modest_alias_reuse_is_allowed() {
        assert!(value(&laughs(2)).is_ok());
    }
}

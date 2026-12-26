//! Inspection and metadata-preserving edits for the experimental Cairn drawing format.
//! Never serialize these projections back over the original file.
use crate::Failure;
use serde::Deserialize;
use serde_json::value::{RawValue, to_raw_value};
use std::collections::{BTreeMap, HashSet};

const LIMIT: usize = 16 * 1024 * 1024;

#[derive(Deserialize)]
struct Document {
    format: String,
    pages: Vec<Page>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Page {
    id: String,
    width: f64,
    height: f64,
    paper_template: Option<String>,
    infinite_canvas: Option<bool>,
    canvas_left: Option<f64>,
    canvas_top: Option<f64>,
    boxes: Vec<TextBox>,
    pins: Vec<Pin>,
    strokes: Vec<Stroke>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct TextBox {
    id: String,
    x: f64,
    y: f64,
    width: f64,
    height: f64,
    font_size: f64,
    #[serde(rename = "markdown")]
    _markdown: Option<bool>,
    text: String,
}

#[derive(Deserialize)]
struct Pin {
    id: String,
    x: f64,
    y: f64,
}

#[derive(Deserialize)]
struct Stroke {
    id: String,
    tool: String,
    rgba: [f64; 4],
    #[serde(rename = "seed")]
    _seed: u32,
    created: f64,
    transform: [f64; 6],
    mask: Option<Vec<Command>>,
    points: Vec<Sample>,
}

#[derive(Deserialize)]
#[serde(rename_all = "lowercase")]
enum Command {
    Move {
        _0: f64,
        _1: f64,
    },
    Line {
        _0: f64,
        _1: f64,
    },
    Quad {
        _0: f64,
        _1: f64,
        _2: f64,
        _3: f64,
    },
    Cubic {
        _0: f64,
        _1: f64,
        _2: f64,
        _3: f64,
        _4: f64,
        _5: f64,
    },
    Close {},
}

fn valid_mask(commands: &[Command]) -> bool {
    if commands.len() > 65536 {
        return false;
    }
    let mut started = false;
    let within = |n: f64| n.abs() <= 65536.;
    for cmd in commands {
        use Command::*;
        let valid = match *cmd {
            Move { _0: x, _1: y } => {
                started = true;
                within(x) && within(y)
            }
            _ if !started => false,
            Line { _0: x, _1: y } => within(x) && within(y),
            Quad {
                _0: a,
                _1: b,
                _2: c,
                _3: d,
            } => [a, b, c, d].into_iter().all(within),
            Cubic {
                _0: a,
                _1: b,
                _2: c,
                _3: d,
                _4: e,
                _5: f,
            } => [a, b, c, d, e, f].into_iter().all(within),
            Close {} => {
                started = false;
                true
            }
        };
        if !valid {
            return false;
        }
    }
    true
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Sample {
    x: f64,
    y: f64,
    width: f64,
    height: f64,
    time: f64,
    opacity: f64,
    force: f64,
    secondary_scale: f64,
    azimuth: f64,
    altitude: f64,
}

impl Stroke {
    fn valid(&self) -> bool {
        let [a, b, c, d, x, y] = self.transform;
        matches!(self.tool.as_str(), "pen" | "marker")
            && self.rgba.iter().all(|v| (0.0..=1.0).contains(v))
            && self.created.abs() <= 1e11
            && [a, b, c, d].iter().all(|v| v.abs() <= 64.)
            && (a * d - b * c).abs() >= 1e-8
            && x.abs() <= 65536.
            && y.abs() <= 65536.
            && self.mask.as_deref().is_none_or(valid_mask)
            && (1..=65536).contains(&self.points.len())
            && self.points.windows(2).all(|w| w[0].time <= w[1].time)
            && self.points.iter().all(|p| {
                p.x.abs() <= 65536.
                    && p.y.abs() <= 65536.
                    && (0.0..=1024.).contains(&p.width)
                    && (0.0..=1024.).contains(&p.height)
                    && (0.0..=86400.).contains(&p.time)
                    // PKStrokePoint opacity can reach 2 for markers. RGBA stays in 0..=1.
                    && (0.0..=2.).contains(&p.opacity)
                    && (0.0..=64.).contains(&p.force)
                    && (0.0..=64.).contains(&p.secondary_scale)
                    && p.azimuth.abs() <= 16.
                    && p.altitude.abs() <= 16.
            })
    }
}

fn invalid(reason: &str) -> Failure {
    Failure::Invalid {
        reason: reason.into(),
    }
}

/// Return searchable plain text after checking the drawing before native rendering.
///
/// # Errors
/// Reject malformed, unsupported or oversized drawings.
#[uniffi::export]
pub fn inspect_ink(data: Vec<u8>) -> Result<String, Failure> {
    inspect(&data)
}

fn inspect(data: &[u8]) -> Result<String, Failure> {
    if data.len() > LIMIT {
        return Err(invalid("Drawing exceeds 16 MiB"));
    }
    let document: Document =
        serde_json::from_slice(data).map_err(|_| invalid("Malformed drawing"))?;
    if document.format != "cairn-ink-experiment-1" {
        return Err(invalid("Unsupported drawing version"));
    }
    if !(1..=256).contains(&document.pages.len()) {
        return Err(invalid("Invalid page count"));
    }
    let mut ids = HashSet::new();
    let mut register = |id: String| {
        if !(1..=128).contains(&id.len())
            || !id
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || b"-_".contains(&c))
            || !ids.insert(id)
        {
            return Err(invalid("Invalid or duplicate drawing ID"));
        }
        Ok(())
    };
    let mut text = Vec::new();
    for page in document.pages {
        register(page.id)?;
        if !matches!(
            page.paper_template.as_deref(),
            None | Some(
                "blank"
                    | "narrowRuled"
                    | "ruled"
                    | "wideRuled"
                    | "smallGraph"
                    | "graph"
                    | "largeGraph"
            )
        ) {
            return Err(invalid("Unsupported paper template"));
        }
        let left = page.canvas_left.unwrap_or_default();
        let top = page.canvas_top.unwrap_or_default();
        let right = left + page.width;
        let bottom = top + page.height;
        let minimum = if page.infinite_canvas == Some(true) {
            -16384.
        } else {
            0.
        };
        if !(minimum..=0.).contains(&left)
            || !(minimum..=0.).contains(&top)
            || !(1.0..=16384.).contains(&right)
            || !(1.0..=16384.).contains(&bottom)
            || page.strokes.len() > 10000
            || page.boxes.len() > 1024
            || page.pins.len() > 4096
        {
            return Err(invalid("Invalid page size or element count"));
        }
        for pin in page.pins {
            register(pin.id)?;
            if !(left..=right).contains(&pin.x) || !(top..=bottom).contains(&pin.y) {
                return Err(invalid("Pin outside page"));
            }
        }
        for item in page.boxes {
            register(item.id)?;
            if item.x < left
                || item.y < top
                || item.width <= 0.
                || item.height <= 0.
                || item.x + item.width > right
                || item.y + item.height > bottom
                || !(1.0..=512.).contains(&item.font_size)
                || item.text.len() > 65536
            {
                return Err(invalid("Invalid text box"));
            }
            text.push(item.text);
        }
        for stroke in page.strokes {
            if !stroke.valid() {
                return Err(invalid("Invalid or unsupported stroke"));
            }
            register(stroke.id)?;
        }
    }
    Ok(text.join("\n"))
}

// Only the owning elements have stable IDs. Keep opaque fields as raw JSON,
// including arbitrary-precision numbers. Never match elements by array position.
// JSON keys can require unescaping, so only the raw values may borrow the input.
type Object<'a> = BTreeMap<String, &'a RawValue>;

fn parse<'a, T: Deserialize<'a>>(input: &'a RawValue) -> Result<T, Failure> {
    serde_json::from_str(input.get()).map_err(|_| invalid("Malformed drawing element"))
}

fn raw<T: serde::Serialize>(value: T) -> Result<Box<RawValue>, Failure> {
    to_raw_value(&value).map_err(|_| invalid("Cannot encode drawing"))
}

fn merge_elements(old: &RawValue, new: &RawValue, kind: &str) -> Result<Box<RawValue>, Failure> {
    let mut prior = BTreeMap::new();
    for item in parse::<Vec<Object>>(old)? {
        prior.insert(parse::<String>(item["id"])?, item);
    }
    let mut result = Vec::new();
    for item in parse::<Vec<Object>>(new)? {
        let id = parse::<String>(item["id"])?;
        let Some(mut original) = prior.remove(&id) else {
            result.push(raw(item)?);
            continue;
        };
        let mut replacements = BTreeMap::new();
        if kind == "pages" {
            for field in ["strokes", "boxes", "pins"] {
                replacements.insert(field, merge_elements(original[field], item[field], field)?);
            }
        } else if kind == "strokes" {
            // A missing mask is an explicit unerase. Preserve extension data on
            // surviving samples when the path has not been split or resampled.
            original.remove("mask");
            let before = original["points"];
            let after = item["points"];
            if before.get() != after.get() {
                let a = parse::<Vec<Object>>(before)?;
                let b = parse::<Vec<Object>>(after)?;
                if a.len() == b.len() {
                    let samples: Vec<_> = a
                        .into_iter()
                        .zip(b)
                        .map(|(mut old, new)| {
                            old.extend(new);
                            old
                        })
                        .collect();
                    replacements.insert("points", raw(samples)?);
                }
            }
        }
        original.extend(item);
        for (field, value) in &replacements {
            original.insert((*field).into(), value);
        }
        result.push(raw(original)?);
    }
    raw(result)
}

/// Rewrite Markdown labels by stable ID without decoding and re-encoding
/// every stroke. The caller has already matched the indexed file digest.
///
/// # Errors
/// Reject invalid input, unknown or plain-text targets and invalid output.
#[uniffi::export]
pub fn rewrite_ink_labels(
    data: Vec<u8>,
    mut replacements: std::collections::HashMap<String, String>,
) -> Result<Vec<u8>, Failure> {
    if data.len() > LIMIT {
        return Err(invalid("Drawing exceeds 16 MiB"));
    }
    let malformed = || invalid("Malformed drawing");
    let mut root: Object = serde_json::from_slice(&data).map_err(|_| malformed())?;
    let mut pages = Vec::new();
    for mut page in parse::<Vec<Object>>(root.get("pages").ok_or_else(malformed)?)? {
        let mut boxes = Vec::new();
        for mut item in parse::<Vec<Object>>(page.get("boxes").ok_or_else(malformed)?)? {
            let id = parse::<String>(item.get("id").ok_or_else(malformed)?)?;
            if let Some(text) = replacements.remove(&id) {
                if item.get("markdown").map(|v| v.get()) != Some("true")
                    || !item.contains_key("text")
                {
                    return Err(invalid("Expected Markdown label"));
                }
                let value = raw(text)?;
                item.insert("text".into(), &value);
                boxes.push(raw(item)?);
            } else {
                boxes.push(raw(item)?);
            }
        }
        let labels = raw(boxes)?;
        page.insert("boxes".into(), &labels);
        pages.push(raw(page)?);
    }
    if !replacements.is_empty() {
        return Err(invalid("Missing Markdown label"));
    }
    let updated = raw(pages)?;
    root.insert("pages".into(), &updated);
    let bytes = serde_json::to_vec(&root).map_err(|_| malformed())?;
    inspect(&bytes)?;
    Ok(bytes)
}

/// Reapply an editor projection over the original document and verify the result.
///
/// # Errors
/// Reject incompatible, malformed or oversized inputs and outputs.
#[uniffi::export]
pub fn write_ink(original: Vec<u8>, edited: Vec<u8>) -> Result<Vec<u8>, Failure> {
    inspect(&original)?;
    inspect(&edited)?;
    let decode = |data: &[u8]| {
        serde_json::from_slice::<Box<RawValue>>(data).map_err(|_| invalid("Malformed drawing"))
    };
    let base = decode(&original)?;
    let changes = decode(&edited)?;
    let mut fields: Object = parse(&base)?;
    let next: Object = parse(&changes)?;
    let pages = merge_elements(fields["pages"], next["pages"], "pages")?;
    fields.extend(next);
    fields.insert("pages".into(), &pages);
    let bytes = serde_json::to_vec(&fields).map_err(|_| invalid("Cannot encode drawing"))?;
    inspect(&bytes)?;
    Ok(bytes)
}

/// Merge independent drawing edits. Ambiguous ordering, conflicting element
/// changes and unsupported formats all fall back to sync's recovery copies.
#[uniffi::export]
pub fn merge_ink(base: Vec<u8>, local: Vec<u8>, remote: Vec<u8>) -> Option<Vec<u8>> {
    let mut roots = Vec::new();
    for bytes in [&base, &local, &remote] {
        inspect(bytes).ok()?;
        roots.push(serde_json::from_slice::<Object>(bytes).ok()?);
    }
    let pages = merge_list(
        [roots[0]["pages"], roots[1]["pages"], roots[2]["pages"]],
        "pages",
    )?;
    for root in &mut roots {
        root.remove("pages");
    }
    // Never discard changes to unknown document metadata.
    let mut result = merge_fields(&roots)?;
    result.insert("pages".into(), &pages);
    let bytes = serde_json::to_vec(&result).ok()?;
    inspect(&bytes).ok()?;
    Some(bytes)
}

// Compare equivalent decimal spellings without rounding extension metadata to f64.
fn decimal(text: &str) -> Option<(bool, String, i64)> {
    let (mantissa, exponent) = match text.split_once(['E', 'e']) {
        Some((m, e)) => (m, e.parse::<i64>().ok()?),
        None => (text, 0),
    };
    let negative = mantissa.starts_with('-');
    let (whole, fraction) = mantissa
        .trim_start_matches('-')
        .split_once('.')
        .unwrap_or((mantissa.trim_start_matches('-'), ""));
    let digits = format!("{whole}{fraction}");
    if !digits.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let trimmed = digits.trim_end_matches('0');
    if trimmed.is_empty() {
        return Some((false, String::new(), 0));
    }
    let power = exponent
        .checked_sub(i64::try_from(fraction.len()).ok()?)?
        .checked_add(i64::try_from(digits.len() - trimmed.len()).ok()?)?;
    Some((negative, trimmed.trim_start_matches('0').to_owned(), power))
}

fn equivalent(a: &RawValue, b: &RawValue, depth: usize) -> bool {
    if a.get() == b.get() {
        return true;
    }
    // Deep extension data is opaque. Avoid recursively comparing unbounded input.
    if depth >= 32 {
        return false;
    }
    match a.get().as_bytes()[0] {
        b'{' => {
            matches!((parse::<Object>(a), parse::<Object>(b)), (Ok(x), Ok(y)) if same_fields(&x, &y, depth + 1))
        }
        b'[' => matches!((parse::<Vec<&RawValue>>(a), parse::<Vec<&RawValue>>(b)),
            (Ok(x), Ok(y)) if x.len() == y.len() && x.iter().zip(&y).all(|(l,r)| equivalent(l,r,depth + 1))),
        b'-' | b'0'..=b'9' => {
            matches!((decimal(a.get()), decimal(b.get())), (Some(x),Some(y)) if x == y)
        }
        _ => false,
    }
}

fn same_fields(a: &Object, b: &Object, depth: usize) -> bool {
    a.len() == b.len()
        && a.iter()
            .all(|(k, v)| b.get(k).is_some_and(|other| equivalent(v, other, depth)))
}

fn merge_fields<'a>(items: &[Object<'a>]) -> Option<Object<'a>> {
    let [base, local, remote] = items else {
        return None;
    };
    let mut merged = Object::new();
    let keys: std::collections::BTreeSet<_> = items.iter().flat_map(|m| m.keys()).collect();
    for key in keys {
        let [a, b, c] = [base, local, remote].map(|m| m.get(key).copied());
        let same = |x: Option<&RawValue>, y: Option<&RawValue>| match (x, y) {
            (Some(x), Some(y)) => equivalent(x, y, 0),
            (None, None) => true,
            _ => false,
        };
        let value = if same(b, c) {
            b.into_iter().chain(c).min_by_key(|v| v.get())
        } else if same(a, b) {
            c
        } else if same(a, c) {
            b
        } else {
            return None;
        };
        if let Some(v) = value {
            merged.insert(key.clone(), v);
        }
    }
    Some(merged)
}

fn merge_page(mut fields: [Object; 3]) -> Option<Box<RawValue>> {
    let mut replacements = BTreeMap::new();
    // Origin and size are a single interval. Equal widths can represent
    // opposite expansions, in which case taking just one clips the other.
    for (origin, size) in [("canvasLeft", "width"), ("canvasTop", "height")] {
        let interval = |page: &Object| {
            let start = match page.get(origin) {
                Some(value) => parse::<Option<f64>>(value).ok()?.unwrap_or_default(),
                None => 0.,
            };
            Some((start, start + parse::<f64>(page[size]).ok()?))
        };
        let [base, left, right] = fields.each_ref().map(interval);
        let (base, left, right) = (base?, left?, right?);
        if left == base || right == base || left == right {
            // Missing, null and explicit zero denote the same origin.
            for (page, interval) in fields.iter_mut().zip([base, left, right]) {
                if interval.0 == 0. {
                    page.remove(origin);
                }
            }
            continue;
        }
        // Only growing canvases can be safely combined. A resize that
        // excludes part of the old page still needs a recovery copy.
        if fields[1..]
            .iter()
            .any(|p| p.get("infiniteCanvas").map(|v| v.get()) != Some("true"))
            || left.0.max(right.0) > base.0
            || left.1.min(right.1) < base.1
        {
            return None;
        }
        let start = left.0.min(right.0);
        replacements.insert(origin, raw(start).ok()?);
        replacements.insert(size, raw(left.1.max(right.1) - start).ok()?);
    }
    for key in ["strokes", "boxes", "pins"] {
        replacements.insert(key, merge_list(fields.each_ref().map(|f| f[key]), key)?);
    }
    for key in replacements.keys() {
        for field in &mut fields {
            field.remove(*key);
        }
    }
    let mut page = merge_fields(&fields)?;
    for (key, value) in &replacements {
        page.insert((*key).into(), value);
    }
    raw(page).ok()
}

fn merge_list(inputs: [&RawValue; 3], kind: &str) -> Option<Box<RawValue>> {
    let mut versions = Vec::new();
    let mut order = Vec::new();
    for input in inputs {
        let mut elements = BTreeMap::new();
        let mut ids = Vec::new();
        for item in parse::<Vec<Object>>(input).ok()? {
            let id = parse::<String>(item["id"]).ok()?;
            ids.push(id.clone());
            elements.insert(id, item);
        }
        versions.push(elements);
        order.push(ids);
    }
    let [base, local, remote] = versions.as_slice() else {
        return None;
    };
    // When both writers delete the same stroke and either adds new strokes,
    // the new IDs could represent two different partial erasures of that
    // stroke. Combining those fragments could bring erased ink back.
    if kind == "strokes"
        && base
            .keys()
            .any(|id| !local.contains_key(id) && !remote.contains_key(id))
        && [local, remote]
            .iter()
            .any(|items| items.keys().any(|id| !base.contains_key(id)))
    {
        return None;
    }
    let mut result = Vec::new();
    for id in &order[0] {
        let original = &base[id];
        let left = local.get(id);
        let right = remote.get(id);
        let chosen = if let (Some(l), Some(r)) = (left, right)
            && same_fields(l, r, 0)
        {
            // Choose the same spelling regardless of which client syncs first.
            if serde_json::to_vec(l).ok()? <= serde_json::to_vec(r).ok()? {
                left
            } else {
                right
            }
        } else if left.is_none() && right.is_none()
            || right.is_some_and(|r| same_fields(original, r, 0))
        {
            left
        } else if left.is_some_and(|l| same_fields(original, l, 0)) {
            right
        } else if kind == "pages" {
            result.push(merge_page([
                original.clone(),
                left?.clone(),
                right?.clone(),
            ])?);
            continue;
        } else {
            return None;
        };
        if let Some(element) = chosen {
            result.push(raw(element).ok()?);
        }
    }
    // Preserve existing layer order and append each writer's additions as a
    // group. Pick a deterministic order independent of which device syncs.
    let mut tails = Vec::new();
    for index in 1..=2 {
        let items = &versions[index];
        let mut ids = order[index].iter();
        for id in order[0].iter().filter(|id| items.contains_key(*id)) {
            if ids.next()? != id {
                return None;
            }
        }
        let mut tail = Vec::new();
        for id in ids {
            if base.contains_key(id) || versions[3 - index].contains_key(id) {
                return None;
            }
            tail.push(raw(&items[id]).ok()?);
        }
        tails.push(tail);
    }
    tails.sort_by(|a, b| a.first().map(|v| v.get()).cmp(&b.first().map(|v| v.get())));
    result.extend(tails.into_iter().flatten());
    raw(result).ok()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{Value, json};

    const SAMPLE: &[u8] = include_bytes!("../tests/fixtures/Ink/Example.cairnink");

    #[test]
    fn label_rewrite_only_changes_markdown_and_preserves_raw_strokes() {
        let update = |id: &str| {
            std::collections::HashMap::from([(id.to_owned(), "[map](New.md)".to_owned())])
        };
        assert!(rewrite_ink_labels(SAMPLE.to_vec(), update("label")).is_err());
        let marked = std::str::from_utf8(SAMPLE).unwrap().replace(
            r#""id":"label""#,
            r#""id":"label","markdown":true,"precision":1234567890123456789012"#,
        );
        assert!(rewrite_ink_labels(marked.as_bytes().to_vec(), update("unknown")).is_err());
        let out = rewrite_ink_labels(marked.as_bytes().to_vec(), update("label")).unwrap();
        assert_eq!(inspect(&out).unwrap(), "[map](New.md)");
        assert!(
            std::str::from_utf8(&out)
                .unwrap()
                .contains("1234567890123456789012")
        );
        let strokes = |bytes: &[u8]| {
            let root: Object = serde_json::from_slice(bytes).unwrap();
            parse::<Vec<Object>>(root["pages"]).unwrap()[0]["strokes"]
                .get()
                .to_owned()
        };
        assert_eq!(strokes(marked.as_bytes()), strokes(&out));
    }

    fn page_edit(edit: impl FnOnce(&mut Value)) -> Vec<u8> {
        let mut doc: Value = serde_json::from_slice(SAMPLE).unwrap();
        edit(&mut doc["pages"][0]);
        serde_json::to_vec(&doc).unwrap()
    }

    #[test]
    fn deleting_edited_page_or_reordering_during_append_needs_review() {
        let blank =
            |id| json!({"id":id,"width":300,"height":300,"boxes":[],"strokes":[],"pins":[]});
        let mut base: Value = serde_json::from_slice(SAMPLE).unwrap();
        base["pages"].as_array_mut().unwrap().push(blank("p2"));
        let mut deleted = base.clone();
        deleted["pages"].as_array_mut().unwrap().remove(0);
        let mut edited = base.clone();
        edited["pages"][0]["pins"][0]["x"] = json!(50);
        let mut reversed = base.clone();
        reversed["pages"].as_array_mut().unwrap().reverse();
        let mut appended = base.clone();
        appended["pages"].as_array_mut().unwrap().push(blank("p3"));
        for (a, b) in [(deleted, edited), (reversed, appended)] {
            let bytes = |v: &Value| serde_json::to_vec(v).unwrap();
            assert!(merge_ink(bytes(&base), bytes(&a), bytes(&b)).is_none());
            assert!(merge_ink(bytes(&base), bytes(&b), bytes(&a)).is_none());
        }
    }

    #[test]
    fn combined_additions_must_stay_within_page_limits() {
        let add = |prefix: &str| {
            page_edit(|p| {
                for i in 0..2048 {
                    p["pins"]
                        .as_array_mut()
                        .unwrap()
                        .push(json!({"id":format!("{prefix}{i}"),"x":0,"y":0}));
                }
            })
        };
        let (a, b) = (add("left"), add("right"));
        assert!(inspect(&a).is_ok() && inspect(&b).is_ok());
        assert!(merge_ink(SAMPLE.to_vec(), a, b).is_none());
    }

    #[test]
    fn equivalent_spelling_does_not_hide_independent_edits() {
        let a = page_edit(|p| p["pins"][0]["x"] = json!(42));
        let b = page_edit(|p| p["boxes"][0]["text"] = json!("Updated"));
        let b = String::from_utf8(b)
            .unwrap()
            .replace(r#""x":100,"#, r#""x":1e2,"#)
            .into_bytes();
        let bytes = merge_ink(SAMPLE.to_vec(), a, b).unwrap();
        let merged: Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(merged["pages"][0]["pins"][0]["x"], 42);
        assert_eq!(inspect(&bytes).unwrap(), "Updated");
    }

    #[test]
    fn delete_against_split_and_colliding_ids_require_recovery() {
        let erased = page_edit(|p| {
            p["strokes"].as_array_mut().unwrap().remove(0);
        });
        let split = page_edit(|p| {
            let strokes = p["strokes"].as_array_mut().unwrap();
            let mut item = strokes.remove(0);
            for id in ["part1", "part2"] {
                item["id"] = json!(id);
                strokes.push(item.clone());
            }
        });
        for (a, b) in [(&erased, &split), (&split, &erased)] {
            assert!(merge_ink(SAMPLE.to_vec(), a.clone(), b.clone()).is_none());
        }
        let add = |x| {
            page_edit(|p| {
                p["pins"]
                    .as_array_mut()
                    .unwrap()
                    .push(json!({"id":"new","x":x,"y":1}))
            })
        };
        assert!(merge_ink(SAMPLE.to_vec(), add(1), add(2)).is_none());
    }

    #[test]
    fn opposite_expansions_keep_both_strokes_on_the_page() {
        let expand = |start: i32, extent: i32, id: &str, position: i32| {
            page_edit(|p| {
                p["infiniteCanvas"] = json!(true);
                p["canvasLeft"] = json!(start);
                p["canvasTop"] = json!(start);
                p["width"] = json!(extent);
                p["height"] = json!(extent);
                let mut stroke = p["strokes"][0].clone();
                stroke["id"] = json!(id);
                for point in stroke["points"].as_array_mut().unwrap() {
                    point["x"] = json!(position);
                    point["y"] = json!(position);
                }
                p["strokes"].as_array_mut().unwrap().push(stroke);
            })
        };
        let base = page_edit(|p| {
            p["infiniteCanvas"] = json!(true);
            p["width"] = json!(500);
            p["height"] = json!(500);
        });
        let a = expand(-100, 600, "northwest", -50);
        let local = expand(0, 500, "interior", 100);
        let joined = merge_ink(base.clone(), local.clone(), a.clone()).unwrap();
        assert_eq!(merge_ink(base.clone(), a.clone(), local).unwrap(), joined);
        let doc: Document = serde_json::from_slice(&joined).unwrap();
        assert_eq!(doc.pages[0].canvas_left, Some(-100.));
        assert_eq!(doc.pages[0].strokes.len(), 5);
        let b = expand(0, 600, "southeast", 550);
        let merged = merge_ink(base.clone(), a.clone(), b.clone()).unwrap();
        assert_eq!(merge_ink(base.clone(), b.clone(), a).unwrap(), merged);
        let doc: Document = serde_json::from_slice(&merged).unwrap();
        let page = &doc.pages[0];
        assert_eq!(
            (page.canvas_left, page.canvas_top),
            (Some(-100.), Some(-100.))
        );
        assert_eq!((page.width, page.height), (700., 700.));
        assert_eq!(page.strokes.len(), 5);
        for id in ["northwest", "southeast"] {
            assert!(page.strokes.iter().any(|s| s.id == id));
        }
        assert!(merge_ink(base, expand(-100, 550, "shrink", -50), b).is_none());
    }

    #[test]
    fn escaped_extension_keys_survive_edits_and_merges() {
        let original = std::str::from_utf8(SAMPLE)
            .unwrap()
            .replace(
                r#""format":"#,
                r#""na\u00efve":123456789012345678901234,"format":"#,
            )
            .replace(r#""id":"s0""#, r#""id":"s0","a\"b":true"#)
            .into_bytes();
        let edit = page_edit(|p| p["boxes"][0]["text"] = json!("Updated"));
        let written = write_ink(original.clone(), edit).unwrap();
        let other = write_ink(
            original.clone(),
            page_edit(|p| p["pins"][0]["x"] = json!(42)),
        )
        .unwrap();
        let merged = merge_ink(original, written.clone(), other).unwrap();
        for (bytes, pin_x) in [(written, 100), (merged, 42)] {
            let doc: Object = serde_json::from_slice(&bytes).unwrap();
            assert_eq!(doc["naïve"].get(), "123456789012345678901234");
            let page: Value = serde_json::from_str(doc["pages"].get()).unwrap();
            assert_eq!(page[0]["strokes"][0]["a\"b"], true);
            assert_eq!(page[0]["pins"][0]["x"], pin_x);
            assert_eq!(inspect(&bytes).unwrap(), "Updated");
        }
    }

    #[test]
    fn independent_page_fields_merge_without_rounding_metadata() {
        let extend = |n| page_edit(|p| p["height"] = json!(n));
        let pin = page_edit(|p| p["pins"][0]["x"] = json!(77));
        let a = merge_ink(SAMPLE.to_vec(), extend(1224), pin.clone()).unwrap();
        assert_eq!(merge_ink(SAMPLE.to_vec(), pin, extend(1224)).unwrap(), a);
        let doc: Value = serde_json::from_slice(&a).unwrap();
        assert_eq!(doc["pages"][0]["height"], 1224);
        assert_eq!(doc["pages"][0]["pins"][0]["x"], 77);
        assert!(merge_ink(SAMPLE.to_vec(), extend(1224), extend(2248)).is_none());
        assert_eq!(decimal("1.0"), decimal("10e-1"));
        assert_ne!(
            decimal("123456789012345678901"),
            decimal("123456789012345678902")
        );
        let bad = page_edit(|p| p["boxes"][0]["markdown"] = json!(42));
        assert!(inspect(&bad).is_err());
    }

    #[test]
    fn simultaneous_replacements_and_reordering_need_review() {
        let edit = |name: &str| {
            let mut doc: Value = serde_json::from_slice(SAMPLE).unwrap();
            let strokes = doc["pages"][0]["strokes"].as_array_mut().unwrap();
            let mut fragment = strokes.remove(0);
            fragment["id"] = json!(name);
            strokes.push(fragment);
            serde_json::to_vec(&doc).unwrap()
        };
        assert!(merge_ink(SAMPLE.to_vec(), edit("one"), edit("two")).is_none());
        let mut doc: Value = serde_json::from_slice(SAMPLE).unwrap();
        doc["pages"][0]["strokes"].as_array_mut().unwrap().reverse();
        let reversed = serde_json::to_vec(&doc).unwrap();
        assert!(merge_ink(SAMPLE.to_vec(), reversed, edit("one")).is_none());
        assert!(merge_ink(Vec::new(), edit("one"), edit("two")).is_none());
    }

    #[test]
    fn merge_preserves_opaque_fields_and_independent_deletions() {
        let original = std::str::from_utf8(SAMPLE).unwrap().replace(
            r#""format":"#,
            r#""precision":123456789012345678901234567890,"format":"#,
        );
        let update = |remove_pin: bool| {
            let mut doc: Value = serde_json::from_slice(SAMPLE).unwrap();
            if remove_pin {
                doc["pages"][0]["pins"] = json!([]);
            } else {
                doc["pages"][0]["boxes"][0]["text"] = json!("Updated");
            }
            write_ink(
                original.as_bytes().to_vec(),
                serde_json::to_vec(&doc).unwrap(),
            )
            .unwrap()
        };
        let merged = merge_ink(original.as_bytes().to_vec(), update(true), update(false)).unwrap();
        assert_eq!(inspect(&merged).unwrap(), "Updated");
        let result = String::from_utf8(merged).unwrap();
        assert!(result.contains("123456789012345678901234567890"));
        assert!(result.contains(r#""pins":[]"#));
    }

    #[test]
    fn indexes_only_text_and_accepts_extensions() {
        let mut doc: Value = serde_json::from_slice(SAMPLE).unwrap();
        doc["metadata"] = json!({"extra":"ignored"});
        assert_eq!(
            inspect_ink(serde_json::to_vec(&doc).unwrap()).unwrap(),
            "Slope Δy / Δx"
        );
        assert!(inspect_ink(SAMPLE.to_vec()).is_ok());
    }

    #[test]
    fn retains_opaque_fields_by_id() {
        let old = std::str::from_utf8(SAMPLE)
            .unwrap()
            .replace(r#""format":"#, r#""extra":123456789012345678901,"format":"#)
            .replace(r#""id":"s0""#, r#""id":"s0","owner":"custom""#)
            .replacen(r#""force":"#, r#""sensor":true,"force":"#, 1);
        let mut edit: Value = serde_json::from_slice(SAMPLE).unwrap();
        edit["pages"][0]["strokes"]
            .as_array_mut()
            .unwrap()
            .reverse();
        edit["pages"][0]["boxes"][0]["text"] = json!("edited");
        let output = write_ink(old.into_bytes(), serde_json::to_vec(&edit).unwrap()).unwrap();
        assert!(
            std::str::from_utf8(&output)
                .unwrap()
                .contains("123456789012345678901")
        );
        let saved: Value = serde_json::from_slice(&output).unwrap();
        let stroke = &saved["pages"][0]["strokes"][2];
        assert_eq!(stroke["owner"], "custom");
        assert_eq!(stroke["points"][0]["sensor"], true);
        assert_eq!(inspect_ink(output).unwrap(), "edited");
    }

    #[test]
    fn marker_opacity_survives_edits() {
        let mut doc: Value = serde_json::from_slice(SAMPLE).unwrap();
        for opacity in [1.4999923704890517, 2.0, 2.01, -0.01] {
            doc["pages"][0]["strokes"][1]["points"][0]["opacity"] = json!(opacity);
            let edited = serde_json::to_vec(&doc).unwrap();
            let output = write_ink(SAMPLE.to_vec(), edited);
            if (0.0..=2.0).contains(&opacity) {
                let saved: Value = serde_json::from_slice(&output.unwrap()).unwrap();
                assert_eq!(saved, doc);
            } else {
                assert!(output.is_err());
            }
        }
    }

    #[test]
    fn signed_coordinates_require_an_expanded_canvas() {
        let mut doc: Value = serde_json::from_slice(SAMPLE).unwrap();
        let page = &mut doc["pages"][0];
        page["canvasLeft"] = json!(-256);
        page["canvasTop"] = json!(-256);
        page["width"] = json!(576);
        page["height"] = json!(456);
        page["pins"][0]["x"] = json!(-256);
        page["boxes"][0]["y"] = json!(-80);
        assert!(inspect(&serde_json::to_vec(&doc).unwrap()).is_err());
        doc["pages"][0]["infiniteCanvas"] = json!(true);
        assert!(inspect(&serde_json::to_vec(&doc).unwrap()).is_ok());
        doc["pages"][0]["pins"][0]["x"] = json!(-257);
        assert!(inspect(&serde_json::to_vec(&doc).unwrap()).is_err());
    }

    #[test]
    fn rejects_unknown_paper_templates() {
        let mut doc: Value = serde_json::from_slice(SAMPLE).unwrap();
        doc["pages"][0]["paperTemplate"] = json!("unknown");
        assert!(inspect(&serde_json::to_vec(&doc).unwrap()).is_err());
    }

    #[test]
    fn rejects_invalid_geometry_and_identity() {
        for (pointer, bad) in [
            ("/format", json!("future")),
            ("/pages/0/width", json!(0)),
            ("/pages/0/pins/0/id", json!("s0")),
            ("/pages/0/pins/0/x", json!(321)),
            ("/pages/0/strokes/0/points/0/force", json!(1e100)),
            ("/pages/0/strokes/1/mask/0/move/_0", json!(1e100)),
            ("/pages/0/strokes/0/transform", json!([0, 0, 0, 0, 0, 0])),
            ("/pages/0/strokes/0/points", json!([])),
        ] {
            let mut doc: Value = serde_json::from_slice(SAMPLE).unwrap();
            *doc.pointer_mut(pointer).unwrap() = bad;
            assert!(
                inspect_ink(serde_json::to_vec(&doc).unwrap()).is_err(),
                "{pointer}"
            );
        }
        assert!(inspect_ink(vec![0; LIMIT + 1]).is_err());
    }
}

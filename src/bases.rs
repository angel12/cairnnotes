//! A read-only Bases table query. Only explicitly supported expressions run.
//! Limits bound work even for recursive formulas or repeated string expansion.
use crate::Failure;
use serde::Deserialize;
use serde_yaml_ng::Value;
use std::collections::BTreeMap;

#[derive(uniffi::Record, Debug)]
pub struct BaseInput {
    pub path: String,
    pub header: String,
    pub tags: Vec<String>,
}
#[derive(uniffi::Record, Debug)]
pub struct TableRow {
    pub path: String,
    pub cells: Vec<String>,
}
#[derive(uniffi::Record, Debug)]
pub struct TableResult {
    pub titles: Vec<String>,
    pub columns: Vec<String>,
    pub rows: Vec<TableRow>,
    pub notices: Vec<String>,
}

#[derive(Deserialize, Default)]
#[serde(default, rename_all = "camelCase")]
struct Definition {
    filters: Value,
    formulas: BTreeMap<String, Value>,
    views: Vec<View>,
    #[serde(flatten)]
    extra: BTreeMap<String, Value>,
}
#[derive(Deserialize, Default)]
#[serde(default, rename_all = "camelCase")]
struct View {
    name: String,
    #[serde(rename = "type")]
    kind: String,
    order: Vec<String>,
    filters: Value,
    sort: Vec<Sort>,
    limit: Option<usize>,
    #[serde(flatten)]
    extra: BTreeMap<String, Value>,
}
#[derive(Deserialize)]
struct Sort {
    property: String,
    direction: String,
}
type Query<T> = Result<T, String>;

fn display(v: &Value) -> String {
    match v {
        Value::String(s) => s.clone(),
        Value::Number(n) => n.to_string(),
        Value::Bool(b) => b.to_string(),
        Value::Sequence(s) => s.iter().map(display).collect::<Vec<_>>().join(", "),
        Value::Null => String::new(),
        _ => "[structured value]".into(),
    }
}
fn cmp(a: &Value, b: &Value) -> std::cmp::Ordering {
    match (a.as_f64(), b.as_f64()) {
        (Some(x), Some(y)) => x.total_cmp(&y),
        (Some(_), _) => std::cmp::Ordering::Less,
        (_, Some(_)) => std::cmp::Ordering::Greater,
        _ => display(a).to_lowercase().cmp(&display(b).to_lowercase()),
    }
}
fn boolean(v: &Value) -> Query<bool> {
    v.as_bool()
        .ok_or_else(|| "Expected a boolean filter".into())
}

// Split at the last top-level operator, ignoring quotes and function arguments.
fn split<'a>(s: &'a str, ops: &[&'static str]) -> Query<Option<(&'a str, &'static str, &'a str)>> {
    let mut quote = None;
    let mut escaped = false;
    let mut depth = 0;
    let mut found = None;
    for (i, c) in s.char_indices() {
        if escaped {
            escaped = false;
            continue;
        }
        if let Some(q) = quote {
            if c == '\\' {
                escaped = true;
            } else if c == q {
                quote = None;
            }
            continue;
        }
        match c {
            '"' | '\'' => quote = Some(c),
            '(' => depth += 1,
            ')' => {
                depth -= 1;
                if depth < 0 {
                    return Err("Unbalanced parentheses".into());
                }
            }
            _ if depth == 0 => {
                if let Some(&op) = ops.iter().find(|&&op| s[i..].starts_with(op)) {
                    if op == "-" && (i == 0 || s[..i].trim_end().ends_with(['+', '-', '*', '/'])) {
                        continue;
                    }
                    found = Some((&s[..i], op, &s[i + op.len()..]));
                }
            }
            _ => {}
        }
    }
    if depth != 0 || quote.is_some() {
        return Err("Unclosed quote or parenthesis".into());
    }
    Ok(found)
}

struct Row<'a> {
    input: &'a BaseInput,
    props: Value,
    defs: &'a Definition,
    steps: usize,
}
impl Row<'_> {
    fn property(&mut self, key: &str, depth: usize) -> Query<Value> {
        if let Some(name) = key.strip_prefix("formula.") {
            let body = self
                .defs
                .formulas
                .get(name)
                .ok_or_else(|| format!("Unknown formula {name}"))?;
            return self.value(body, depth + 1);
        }
        let path = std::path::Path::new(&self.input.path);
        let value = match key {
            "file.name" => path
                .file_stem()
                .and_then(|x| x.to_str())
                .unwrap_or_default()
                .into(),
            "file.path" | "file" => self.input.path.clone().into(),
            "file.folder" => path
                .parent()
                .and_then(|x| x.to_str())
                .unwrap_or_default()
                .into(),
            "file.ext" => path
                .extension()
                .and_then(|x| x.to_str())
                .unwrap_or_default()
                .into(),
            "file.tags" => {
                Value::Sequence(self.input.tags.iter().cloned().map(Value::from).collect())
            }
            k if k.starts_with("file.") => return Err(format!("Unsupported field {k}")),
            _ => self
                .props
                .get(key.strip_prefix("note.").unwrap_or(key))
                .cloned()
                .unwrap_or(Value::Null),
        };
        Ok(value)
    }
    fn value(&mut self, v: &Value, depth: usize) -> Query<Value> {
        if depth > 24 {
            return Err("Filter nesting limit".into());
        }
        match v {
            Value::String(s) => self.expr(s, depth + 1),
            Value::Bool(_) | Value::Number(_) => Ok(v.clone()),
            Value::Mapping(m) if m.len() == 1 => {
                let (k, items) = m.iter().next().ok_or("Empty filter")?;
                let mut values = vec![];
                for item in items.as_sequence().ok_or("Expected a list of filters")? {
                    values.push(boolean(&self.value(item, depth + 1)?)?);
                }
                Ok(match k.as_str() {
                    Some("and") => values.iter().all(|x| *x),
                    Some("or") => values.iter().any(|x| *x),
                    Some("not") => !values.iter().any(|x| *x),
                    _ => return Err("Unsupported filter group".into()),
                }
                .into())
            }
            _ => Err("Unsupported filter or formula".into()),
        }
    }
    fn expr(&mut self, source: &str, depth: usize) -> Query<Value> {
        self.steps += 1;
        let s = source.trim();
        if depth > 24 || self.steps > 1024 || s.len() > 4096 {
            return Err("Formula cycle or complexity limit".into());
        }
        for ops in [
            &["||"][..],
            &["&&"],
            &["==", "!=", ">=", "<=", ">", "<"],
            &["+", "-"],
            &["*", "/"],
        ] {
            if let Some((a, op, b)) = split(s, ops)? {
                let a = self.expr(a, depth + 1)?;
                let b = self.expr(b, depth + 1)?;
                return Ok(match op {
                    "||" => (boolean(&a)? || boolean(&b)?).into(),
                    "&&" => (boolean(&a)? && boolean(&b)?).into(),
                    "==" => (a == b).into(),
                    "!=" => (a != b).into(),
                    ">" => cmp(&a, &b).is_gt().into(),
                    "<" => cmp(&a, &b).is_lt().into(),
                    ">=" => cmp(&a, &b).is_ge().into(),
                    "<=" => cmp(&a, &b).is_le().into(),
                    "+" if a.is_string() || b.is_string() => {
                        let text = display(&a) + &display(&b);
                        if text.len() > 16384 {
                            return Err("Formula result too long".into());
                        }
                        text.into()
                    }
                    _ => {
                        let (Some(x), Some(y)) = (a.as_f64(), b.as_f64()) else {
                            return Ok(Value::Null);
                        };
                        let n = match op {
                            "+" => x + y,
                            "-" => x - y,
                            "*" => x * y,
                            _ => x / y,
                        };
                        if n.is_finite() { n.into() } else { Value::Null }
                    }
                });
            }
        }
        if let Some(rest) = s.strip_prefix('!') {
            return Ok((!boolean(&self.expr(rest, depth + 1)?)?).into());
        }
        if s.starts_with(['"', '\'']) {
            return serde_yaml_ng::from_str::<String>(s)
                .map(Value::String)
                .map_err(|_| "Invalid quoted string".into());
        }
        if let Some((function, tail)) = s.strip_suffix(')').and_then(|v| v.split_once('(')) {
            if function.is_empty() {
                return self.expr(tail, depth + 1);
            }
            let mut args = Vec::new();
            let mut rest = tail;
            while let Some((a, _, b)) = split(rest, &[","])? {
                args.push(self.expr(b, depth + 1)?);
                rest = a;
            }
            if !rest.trim().is_empty() {
                args.push(self.expr(rest, depth + 1)?);
            }
            args.reverse();
            return Ok(match (function, args.as_slice()) {
                ("if", [c, a, b]) => {
                    if boolean(c)? {
                        a.clone()
                    } else {
                        b.clone()
                    }
                }
                ("file.inFolder", [Value::String(folder)]) => self
                    .input
                    .path
                    .starts_with(&format!("{}/", folder.trim_end_matches('/')))
                    .into(),
                ("file.hasTag", [Value::String(tag)]) => self
                    .input
                    .tags
                    .iter()
                    .any(|t| t == tag.trim_start_matches('#'))
                    .into(),
                (f, [v]) if f.ends_with(".contains") => {
                    let left = self.expr(&f[..f.len() - 9], depth + 1)?;
                    match left {
                        Value::Sequence(items) => items.contains(v),
                        _ => display(&left).contains(&display(v)),
                    }
                    .into()
                }
                (f, []) if f.ends_with(".lower") || f.ends_with(".upper") => {
                    let text = display(&self.expr(&f[..f.len() - 6], depth + 1)?);
                    if f.ends_with(".lower") {
                        text.to_lowercase()
                    } else {
                        text.to_uppercase()
                    }
                    .into()
                }
                _ => return Err(format!("Unsupported function {function}")),
            });
        }
        match s {
            "true" => Ok(true.into()),
            "false" => Ok(false.into()),
            "null" => Ok(Value::Null),
            _ if s.parse::<f64>().is_ok() => {
                serde_yaml_ng::from_str(s).map_err(|_| "Invalid number".into())
            }
            _ if !s.is_empty() && s.chars().all(|c| c.is_alphanumeric() || "._".contains(c)) => {
                self.property(s, depth)
            }
            _ => Err(format!("Unsupported expression {s}")),
        }
    }
}

fn query(source: &str, inputs: Vec<BaseInput>, selected: u32) -> Query<TableResult> {
    if source.len() > 262144 {
        return Err("Base exceeds 256 KiB".into());
    }
    let mut def: Definition = serde_yaml_ng::from_str(source).map_err(|e| e.to_string())?;
    if def.views.is_empty() {
        def.views.push(View::default());
    }
    let titles = def
        .views
        .iter()
        .enumerate()
        .map(|(i, v)| {
            if v.name.is_empty() {
                format!("View {}", i + 1)
            } else {
                v.name.clone()
            }
        })
        .collect();
    let view = def.views.get(selected as usize).ok_or("View unavailable")?;
    let mut notices: Vec<_> = def
        .extra
        .keys()
        .chain(view.extra.keys())
        .map(|k| format!("Ignored setting · {k}"))
        .collect();
    if !view.kind.is_empty() && view.kind != "table" {
        notices.push(format!("Unsupported view · {}", view.kind));
        return Ok(TableResult {
            titles,
            columns: vec![],
            rows: vec![],
            notices,
        });
    }
    let columns = if view.order.is_empty() {
        vec!["file.name".into(), "file.folder".into()]
    } else {
        view.order.clone()
    };
    if columns.len() > 64
        || view.sort.len() > 10
        || view
            .sort
            .iter()
            .any(|s| !matches!(s.direction.as_str(), "ASC" | "DESC"))
    {
        return Err("Unsupported column count or sorting".into());
    }
    let mut data = Vec::new();
    let mut bytes = 0;
    let mut skipped = 0;
    for input in inputs {
        let props = if input.header.is_empty() {
            Value::Null
        } else {
            if input.header.len() > 65536 {
                skipped += 1;
                continue;
            }
            match serde_yaml_ng::from_str::<Value>(&input.header) {
                Ok(v) if v.is_mapping() || v.is_null() => v,
                _ => {
                    skipped += 1;
                    continue;
                }
            }
        };
        let mut row = Row {
            input: &input,
            props,
            defs: &def,
            steps: 0,
        };
        let mut keep = true;
        for filter in [&def.filters, &view.filters] {
            if !filter.is_null() {
                keep &= boolean(&row.value(filter, 0)?)?;
            }
        }
        if !keep {
            continue;
        }
        let keys = view
            .sort
            .iter()
            .map(|s| row.property(&s.property, 0))
            .collect::<Query<Vec<_>>>()?;
        let cells = columns
            .iter()
            .map(|k| row.property(k, 0).map(|v| display(&v)))
            .collect::<Query<Vec<_>>>()?;
        bytes += cells.iter().map(String::len).sum::<usize>()
            + keys.iter().map(|k| display(k).len()).sum::<usize>();
        if bytes > 16 * 1024 * 1024 || data.len() >= 20000 {
            return Err("Table too large. Narrow the filter.".into());
        }
        data.push((
            keys,
            TableRow {
                path: input.path,
                cells,
            },
        ));
    }
    if skipped > 0 {
        notices.push(format!(
            "Skipped {skipped} invalid or oversized property blocks"
        ));
    }
    data.sort_by(|(a, _), (b, _)| {
        for ((x, y), sort) in a.iter().zip(b).zip(&view.sort) {
            let order = cmp(x, y);
            if !order.is_eq() {
                return if sort.direction == "DESC" {
                    order.reverse()
                } else {
                    order
                };
            }
        }
        std::cmp::Ordering::Equal
    });
    let rows = data
        .into_iter()
        .take(view.limit.unwrap_or(usize::MAX))
        .map(|(_, r)| r)
        .collect();
    Ok(TableResult {
        titles,
        columns,
        rows,
        notices,
    })
}

#[uniffi::export]
pub fn base_table(
    source: &str,
    inputs: Vec<BaseInput>,
    selected: u32,
) -> Result<TableResult, Failure> {
    query(source, inputs, selected).map_err(|reason| Failure::Invalid { reason })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn notes() -> Vec<BaseInput> {
        [("Plans/A.md", 2), ("Plans/B.md", 10), ("C.md", 0)]
            .into_iter()
            .map(|(path, x)| BaseInput {
                path: path.into(),
                header: format!("count: {x}\nprice: 3\nstatus: Ready"),
                tags: vec!["trail".into()],
            })
            .collect()
    }

    #[test]
    fn table_filter_formula_and_numeric_sort() {
        let def = r##"
filters:
  and:
    - file.inFolder("Plans")
    - file.hasTag("#trail")
formulas:
  total: count * price
  display: 'if(formula.total >= 20, "bulk", status.lower())'
views:
  - type: table
    name: Orders
    order: [file.name, formula.total, formula.display]
    sort:
      - property: count
        direction: DESC
  - type: cards
    name: Cards
"##;
        let table = query(def, notes(), 0).unwrap();
        assert_eq!(table.rows.len(), 2);
        assert_eq!(table.rows[0].cells, ["B", "30.0", "bulk"]);
        assert_eq!(table.rows[1].cells, ["A", "6.0", "ready"]);
        assert!(!query(def, notes(), 1).unwrap().notices.is_empty());
    }

    #[test]
    fn reject_unknown_filters_and_cycles() {
        for def in [
            "filters: unsafe()",
            "filters: [bad]",
            "formulas: {loop: formula.loop}\nviews: [{order: [formula.loop]}]",
            "views: [{limit: -2}]",
        ] {
            assert!(query(def, notes(), 0).is_err(), "{def}");
        }
        let def =
            "views: [{filters: 'file.name.contains(\"A\") || count == 10', order: [file.name]}]";
        assert_eq!(query(def, notes(), 0).unwrap().rows.len(), 2);
    }
}

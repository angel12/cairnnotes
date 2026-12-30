//! A read-only Bases table query. Only explicitly supported expressions run.
//! Limits bound work even for recursive formulas or repeated string expansion.
use crate::Failure;
use serde::Deserialize;
use serde_yaml_ng::Value;
use std::cmp::Ordering;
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
    #[serde(default)]
    direction: String,
}
type Query<T> = Result<T, String>;

fn display(v: &Value) -> String {
    match v {
        Value::String(s) => s.clone(),
        Value::Number(n) if n.is_f64() => n.as_f64().unwrap_or_default().to_string(),
        Value::Number(n) => n.to_string(),
        Value::Bool(b) => b.to_string(),
        Value::Sequence(s) => s.iter().map(display).collect::<Vec<_>>().join(", "),
        Value::Null => String::new(),
        _ => "[structured value]".into(),
    }
}
// Keep integer comparisons lossless, including integers beyond 2^53.
// Arithmetic produces floats, so compare mixed whole values in integer space.
fn whole(v: &Value) -> Option<i128> {
    if let Some(i) = v.as_i64() {
        return Some(i.into());
    }
    if let Some(i) = v.as_u64() {
        return Some(i.into());
    }
    let n = v.as_f64()?;
    (n.fract() == 0.0 && n.abs() <= u64::MAX as f64).then_some(n as i128)
}

fn equal(a: &Value, b: &Value) -> bool {
    a == b || matches!((whole(a),whole(b)),(Some(x),Some(y)) if x==y)
}

fn cmp(a: &Value, b: &Value) -> Ordering {
    match (a.as_f64(), b.as_f64()) {
        (Some(x), Some(y)) => match (whole(a), whole(b)) {
            (Some(i), Some(j)) => i.cmp(&j),
            _ => x.total_cmp(&y),
        },
        (Some(_), _) => Ordering::Less,
        (_, Some(_)) => Ordering::Greater,
        _ => display(a).to_lowercase().cmp(&display(b).to_lowercase()),
    }
}
// The sort order places nonnumbers after numbers. That placement must
// never make a missing or malformed property satisfy a numeric predicate.
fn filter_cmp(a: &Value, b: &Value) -> Option<Ordering> {
    match (a.as_f64(), b.as_f64()) {
        (Some(x), Some(y)) if x.is_finite() && y.is_finite() => Some(cmp(a, b)),
        (None, None) if !a.is_null() && !b.is_null() => Some(cmp(a, b)),
        _ => None,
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
                    if op == "-"
                        && (i == 0
                            || s[..i]
                                .trim_end()
                                .ends_with(['+', '-', '*', '/', '<', '>', '=', '!']))
                    {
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

// Compile once per distinct expression per query. Parsing depth and argument
// count bound the number of passes over any single byte, even on invalid input.
enum Expr {
    Literal(Value),
    Property(String),
    Unary(char, Box<Self>),
    Binary(&'static str, Box<Self>, Box<Self>),
    Call(String, Vec<Self>),
}
impl Expr {
    fn parse(source: &str, depth: usize) -> Query<Self> {
        let s = source.trim();
        if s.is_empty() || depth > 24 || s.len() > 4096 {
            return Err("Invalid or overly complex expression".into());
        }
        let child = |part: &str| Self::parse(part, depth + 1).map(Box::new);
        for ops in [
            &["||"][..],
            &["&&"],
            &["==", "!=", ">=", "<=", ">", "<"],
            &["+", "-"],
            &["*", "/"],
        ] {
            if let Some((a, op, b)) = split(s, ops)? {
                return Ok(Self::Binary(op, child(a)?, child(b)?));
            }
        }
        if let Some(op @ ('!' | '-')) = s.chars().next() {
            return Ok(Self::Unary(op, child(&s[1..])?));
        }
        if s.starts_with(['"', '\'']) {
            return serde_yaml_ng::from_str::<String>(s)
                .map(|v| Self::Literal(v.into()))
                .map_err(|_| "Invalid quoted string".into());
        }
        if let Some((name, tail)) = s.strip_suffix(')').and_then(|v| v.split_once('(')) {
            if name.is_empty() {
                return Self::parse(tail, depth + 1);
            }
            let mut rest = tail;
            let mut args = Vec::new();
            while let Some((a, _, b)) = split(rest, &[","])? {
                if args.len() >= 2 {
                    return Err("Too many arguments".into());
                }
                args.push(Self::parse(b, depth + 1)?);
                rest = a;
            }
            if !rest.trim().is_empty() {
                args.push(Self::parse(rest, depth + 1)?);
            }
            if let Some((base, method)) = name.rsplit_once('.')
                && matches!(method, "lower" | "upper" | "contains")
            {
                args.push(Self::parse(base, depth + 1)?);
                args.reverse();
                return Ok(Self::Call(method.into(), args));
            }
            args.reverse();
            return Ok(Self::Call(name.into(), args));
        }
        match s {
            "true" | "false" | "null" => serde_yaml_ng::from_str(s)
                .map(Self::Literal)
                .map_err(|_| "Invalid literal".into()),
            _ if s.parse::<f64>().is_ok() => serde_yaml_ng::from_str(s)
                .map(Self::Literal)
                .map_err(|_| "Invalid number".into()),
            _ if s.chars().all(|c| c.is_alphanumeric() || "._".contains(c)) => {
                Ok(Self::Property(s.into()))
            }
            _ => Err(format!("Unsupported expression {s}")),
        }
    }
}

#[derive(Default)]
struct Work {
    parsed: BTreeMap<String, std::rc::Rc<Expr>>,
    nodes: usize,
    bytes: usize,
}
impl Work {
    fn charge(&mut self, bytes: usize) -> Query<()> {
        self.nodes += 1;
        self.bytes += bytes;
        if self.nodes > 2_000_000 || self.bytes > 128 * 1024 * 1024 {
            return Err("Table work limit exceeded. Narrow the query.".into());
        }
        Ok(())
    }
}

struct Row<'a> {
    input: &'a BaseInput,
    props: Value,
    defs: &'a Definition,
    steps: usize,
    work: &'a mut Work,
}
// Bare file is the built-in path, while note.file is a YAML property.
const FILE_ALIAS: &str = "file";

impl Row<'_> {
    fn property(&mut self, key: &str, depth: usize) -> Query<Value> {
        self.work.charge(key.len())?;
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
            "file.path" | FILE_ALIAS => self.input.path.clone().into(),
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
            "file.tags" => Value::Sequence(
                self.input
                    .tags
                    .iter()
                    .map(|t| Value::from(format!("#{t}")))
                    .collect(),
            ),
            k if k.starts_with("file.") => return Err(format!("Unsupported field {k}")),
            _ => self
                .props
                .get(key.strip_prefix("note.").unwrap_or(key))
                .cloned()
                .unwrap_or(Value::Null),
        };
        self.work.charge(display(&value).len())?;
        Ok(value)
    }
    fn value(&mut self, v: &Value, depth: usize) -> Query<Value> {
        self.work.charge(0)?;
        if depth > 24 {
            return Err("Filter nesting limit".into());
        }
        match v {
            Value::String(s) => {
                let expr = if let Some(parsed) = self.work.parsed.get(s) {
                    parsed.clone()
                } else {
                    let parsed = std::rc::Rc::new(Expr::parse(s, 0)?);
                    self.work.parsed.insert(s.clone(), parsed.clone());
                    parsed
                };
                self.expr(&expr, depth + 1)
            }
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
    fn expr(&mut self, expr: &Expr, depth: usize) -> Query<Value> {
        self.steps += 1;
        self.work.charge(0)?;
        if self.steps > 1024 {
            return Err("Expression work limit exceeded for this filter or column".into());
        }
        if depth > 32 {
            return Err("Formula cycle or complexity limit".into());
        }
        let result = match expr {
            Expr::Literal(v) => v.clone(),
            Expr::Property(name) => return self.property(name, depth),
            Expr::Unary(op, x) => {
                let value = self.expr(x, depth + 1)?;
                if *op == '!' {
                    (!boolean(&value)?).into()
                } else if let Some(n) = value
                    .as_u64()
                    .and_then(|n| i64::try_from(-i128::from(n)).ok())
                {
                    Value::from(n)
                } else if let Some(n) = value.as_i64() {
                    Value::from(n.unsigned_abs())
                } else {
                    value.as_f64().map(|v| Value::from(-v)).unwrap_or_default()
                }
            }
            Expr::Binary(op, a, b) => {
                let op = *op;
                let a = self.expr(a, depth + 1)?;
                let b = self.expr(b, depth + 1)?;
                match op {
                    "||" => (boolean(&a)? || boolean(&b)?).into(),
                    "&&" => (boolean(&a)? && boolean(&b)?).into(),
                    "==" => equal(&a, &b).into(),
                    "!=" => (!equal(&a, &b)).into(),
                    ">" => filter_cmp(&a, &b).is_some_and(Ordering::is_gt).into(),
                    "<" => filter_cmp(&a, &b).is_some_and(Ordering::is_lt).into(),
                    ">=" => filter_cmp(&a, &b).is_some_and(Ordering::is_ge).into(),
                    "<=" => filter_cmp(&a, &b).is_some_and(Ordering::is_le).into(),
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
                }
            }
            Expr::Call(function, params) if function == "if" && params.len() == 3 => {
                let condition = boolean(&self.expr(&params[0], depth + 1)?)?;
                return self.expr(&params[if condition { 1 } else { 2 }], depth + 1);
            }
            Expr::Call(function, params) => {
                let args = params
                    .iter()
                    .map(|p| self.expr(p, depth + 1))
                    .collect::<Query<Vec<_>>>()?;
                match (function.as_str(), args.as_slice()) {
                    ("file.inFolder", [Value::String(folder)]) => {
                        let folder = crate::link_key(folder.trim_matches('/'));
                        (folder.is_empty()
                            || crate::link_key(&self.input.path).starts_with(&format!("{folder}/")))
                        .into()
                    }
                    ("file.hasTag", [Value::String(tag)]) => {
                        let tag = crate::link_key(tag.trim_start_matches('#'));
                        let prefix = format!("{tag}/");
                        self.input
                            .tags
                            .iter()
                            .any(|t| {
                                let key = crate::link_key(t);
                                key == tag || key.starts_with(&prefix)
                            })
                            .into()
                    }
                    ("contains", [left, v]) => match left {
                        Value::Sequence(items) => items.contains(v),
                        _ => display(left).contains(&display(v)),
                    }
                    .into(),
                    ("upper", [v]) => display(v).to_uppercase().into(),
                    ("lower", [v]) => display(v).to_lowercase().into(),
                    _ => return Err(format!("Unsupported function {function}")),
                }
            }
        };
        self.work.charge(display(&result).len())?;
        Ok(result)
    }
}

#[derive(uniffi::Record, Debug)]
pub struct BaseViewInfo {
    pub title: String,
    pub supported: bool,
}
impl Definition {
    fn parse(source: &str) -> Query<Self> {
        if source.len() > 262144 {
            return Err("Base exceeds 256 KiB".into());
        }
        // Shared vaults can carry hostile files: bound alias expansion.
        let mut def: Definition = crate::yaml::from_str(source)?;
        if def.views.is_empty() {
            def.views.push(View::default());
        }
        Ok(def)
    }
    fn choices(&self) -> Vec<BaseViewInfo> {
        self.views
            .iter()
            .enumerate()
            .map(|(i, v)| BaseViewInfo {
                title: if v.name.is_empty() {
                    format!("View {}", i + 1)
                } else {
                    v.name.clone()
                },
                supported: v.kind.is_empty() || v.kind == "table",
            })
            .collect()
    }
}
#[uniffi::export]
pub fn base_views(source: &str) -> Result<Vec<BaseViewInfo>, Failure> {
    Definition::parse(source)
        .map(|d| d.choices())
        .map_err(|reason| Failure::Invalid { reason })
}

fn query(source: &str, inputs: Vec<BaseInput>, selected: u32) -> Query<TableResult> {
    let mut def = Definition::parse(source)?;
    for view in &mut def.views {
        for sort in &mut view.sort {
            sort.direction.make_ascii_uppercase();
            if sort.direction.is_empty() {
                sort.direction = "ASC".into();
            }
        }
    }
    let titles = def.choices().into_iter().map(|v| v.title).collect();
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
    let mut work = Work::default();
    for input in inputs {
        work.charge(input.path.len() + input.header.len())?;
        let props = if input.header.is_empty() {
            Value::Null
        } else {
            if input.header.len() > 65536 {
                skipped += 1;
                continue;
            }
            match crate::yaml::value(&input.header) {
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
            work: &mut work,
        };
        let mut keep = true;
        for filter in [&def.filters, &view.filters] {
            if !filter.is_null() {
                row.steps = 0;
                keep &= boolean(&row.value(filter, 0)?)?;
            }
        }
        if !keep {
            continue;
        }
        if data.len() >= 20000 || (data.len() + 1) * columns.len() > 500_000 {
            return Err("Table too large. Narrow the filter.".into());
        }
        let keys = view
            .sort
            .iter()
            .map(|s| {
                row.steps = 0;
                row.property(&s.property, 0)
            })
            .collect::<Query<Vec<_>>>()?;
        let cells = columns
            .iter()
            .map(|k| {
                row.steps = 0;
                row.property(k, 0).map(|v| display(&v))
            })
            .collect::<Query<Vec<_>>>()?;
        bytes += input.path.len()
            + columns.len() * 4
            + cells.iter().map(String::len).sum::<usize>()
            + keys.iter().map(|k| display(k).len()).sum::<usize>();
        if bytes > 16 * 1024 * 1024 {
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
        Ordering::Equal
    });
    let rows = data
        .into_iter()
        .take(view.limit.filter(|n| *n > 0).unwrap_or(usize::MAX))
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
        assert_eq!(table.rows[0].cells, ["B", "30", "bulk"]);
        assert_eq!(table.rows[1].cells, ["A", "6", "ready"]);
        assert!(!query(def, notes(), 1).unwrap().notices.is_empty());
    }

    fn prices(filter: &str, values: &[&str]) -> Vec<String> {
        let inputs = values
            .iter()
            .enumerate()
            .map(|(i, value)| BaseInput {
                path: format!("{i}.md"),
                header: if value.is_empty() {
                    String::new()
                } else {
                    format!("price: {value}")
                },
                tags: vec![],
            })
            .collect();
        let def = format!(
            "filters: '{filter}'\nviews: [{{order: [price], sort: [{{property: price}}]}}]"
        );
        query(&def, inputs, 0)
            .unwrap()
            .rows
            .into_iter()
            .map(|row| row.cells[0].clone())
            .collect()
    }

    #[test]
    fn numeric_predicates_require_numbers_on_both_sides() {
        let values = ["", "null", "unknown", "false", "11", "5", "10"];
        for filter in ["price > 10", "10 < price"] {
            assert_eq!(prices(filter, &values), ["11"]);
        }
        for filter in ["price <= 10", "10 >= price"] {
            assert_eq!(prices(filter, &values), ["5", "10"]);
        }
        assert_eq!(prices("price >= 10", &values), ["10", "11"]);
        assert_eq!(prices("price < 10", &values), ["5"]);
    }

    #[test]
    fn large_integer_filters_and_sort_preserve_adjacent_values() {
        let values = [
            "9007199254740993",
            "9007199254740992",
            "-9007199254740992",
            "-9007199254740993",
        ];
        assert_eq!(prices("price > 9007199254740992", &values), [values[0]]);
        assert_eq!(prices("price > 9007199254740992.0", &values), [values[0]]);
        assert!(prices("price < -9007199254740993", &values).is_empty());
        assert_eq!(
            prices("price >= -9007199254740993", &values),
            [values[3], values[2], values[1], values[0]]
        );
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

    #[test]
    fn mixed_views_nested_tags_and_unary_subtraction() {
        let def = r##"
filters:
  and:
    - file.inFolder("")
    - file.inFolder("plans/")
    - file.hasTag("#Trail")
formulas:
  delta: count - -price
  negative: (-count)
views:
  - type: cards
  - type: table
    order: [file.name, formula.delta, formula.negative, file.tags]
    limit: 0
    sort: [{property: count, direction: desc}, {property: file.name}]
"##;
        let views = base_views(def).unwrap();
        assert_eq!(views.iter().position(|v| v.supported), Some(1));
        let mut inputs = notes();
        inputs[1].tags = vec!["trail/day".into()];
        let table = query(def, inputs, 1).unwrap();
        assert_eq!(table.rows.len(), 2);
        assert_eq!(table.rows[0].cells, ["B", "13", "-10", "#trail/day"]);
    }
    #[test]
    fn rejects_excessive_work() {
        let long = format!("filters: '{}1'", "1+".repeat(2047));
        assert!(query(&long, notes(), 0).is_err());
        let mut work = Work {
            nodes: 2_000_000,
            ..Work::default()
        };
        assert!(work.charge(1).is_err());
        let mut work = Work::default();
        assert!(work.charge(129 * 1024 * 1024).is_err());
    }

    #[test]
    fn arithmetic_filters_and_lazy_conditionals() {
        let def = r#"
filters: formula.total == 30 && count + 0 == 10 && count != 11.0
formulas:
  total: count * price
  choice: if(count == 10.0, "Yes", formula.choice)
views:
  - order: [formula.choice]
"#;
        let result = query(def, notes(), 0).unwrap();
        assert_eq!(result.rows.len(), 1);
        assert_eq!(result.rows[0].cells, ["Yes"]);
        assert!(!equal(
            &Value::from(9007199254740993_u64),
            &Value::from(9007199254740992.0)
        ));
    }
}

/// Only allow editing direct checkbox columns in a single simple table.
/// The reader deliberately tolerates additional settings that a writer must reject.
#[uniffi::export]
pub fn editable_base_columns(source: &str) -> Vec<String> {
    #[derive(Deserialize)]
    #[serde(deny_unknown_fields)]
    struct Simple {
        filters: Option<String>,
        views: Vec<Table>,
    }
    #[derive(Deserialize)]
    #[serde(deny_unknown_fields)]
    struct Table {
        #[serde(rename = "type")]
        kind: String,
        name: String,
        order: Vec<String>,
        #[serde(default)]
        sort: Vec<Sorting>,
    }
    #[derive(Deserialize)]
    #[serde(deny_unknown_fields)]
    struct Sorting {
        property: String,
        direction: String,
    }
    if source.len() > 262144 {
        return vec![];
    }
    let Ok(simple) = crate::yaml::from_str::<Simple>(source) else {
        return vec![];
    };
    let [table] = simple.views.as_slice() else {
        return vec![];
    };
    if table.kind != "table"
        || table.name.trim().is_empty()
        || simple
            .filters
            .is_some_and(|filter| filter != r#"file.ext == "md""#)
        || table.order.len() > 64
        || table.sort.len() > 10
        || table.sort.iter().any(|s| {
            !table.order.contains(&s.property)
                || !matches!(s.direction.to_ascii_uppercase().as_str(), "ASC" | "DESC")
        })
    {
        return vec![];
    }
    let mut result = Vec::new();
    for column in &table.order {
        if matches!(
            column.as_str(),
            FILE_ALIAS | "file.name" | "file.path" | "file.folder" | "file.ext"
        ) {
            continue;
        }
        let key = column.strip_prefix("note.").unwrap_or(column);
        if key.is_empty()
            || !key
                .chars()
                .all(|c| c.is_alphanumeric() || c == '_' || c == '-')
        {
            return vec![];
        }
        result.push(key.to_owned());
    }
    result
}

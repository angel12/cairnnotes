//! Source layout shared by the editor and vault parsers.
use pulldown_cmark::{Event, Options, Parser, Tag, TagEnd};
use std::{borrow::Cow, ops::Range};

fn options() -> Options {
    Options::ENABLE_YAML_STYLE_METADATA_BLOCKS
        | Options::ENABLE_WIKILINKS
        | Options::ENABLE_TASKLISTS
}

/// Only pair unescaped markers in ordinary text. Never consume the remainder
/// of a document on an unmatched opening marker.
pub(crate) fn comments(source: &str) -> Vec<Range<usize>> {
    let mut out = Vec::new();
    if !source.contains("%%") {
        return out;
    }
    let mut opening = None;
    let mut literal_end = 0;
    let mut scan = |range: Range<usize>, opening: &mut Option<usize>| {
        for (i, _) in source[range.clone()].match_indices("%%") {
            let at = range.start + i;
            if source.as_bytes()[..at]
                .iter()
                .rev()
                .take_while(|&&b| b == b'\\')
                .count()
                % 2
                == 1
            {
                continue;
            }
            if let Some(start) = opening.take() {
                out.push(start..at + 2);
            } else {
                *opening = Some(at);
            }
        }
    };
    for (event, range) in Parser::new_ext(source, options()).into_offset_iter() {
        match event {
            Event::Start(Tag::MetadataBlock(_) | Tag::CodeBlock(_)) => literal_end = range.end,
            Event::Text(_) if range.start >= literal_end => scan(range, &mut opening),
            Event::Start(Tag::HtmlBlock)
                if opening.is_some() && source[range.clone()].contains("%%") =>
            {
                let raw = &source[range.clone()];
                // Raw HTML bodies are literal. For ordinary block tags only,
                // start inline and retain line breaks so fences still parse.
                let is_raw = |line: &str| {
                    let name = line
                        .trim_start()
                        .trim_start_matches('<')
                        .split([' ', '\t', '\r', '\n', '>'])
                        .next()
                        .unwrap_or_default();
                    ["script", "pre", "style", "textarea"]
                        .iter()
                        .any(|tag| name.eq_ignore_ascii_case(tag))
                };
                if is_raw(raw) {
                    continue;
                }
                let mut paragraph = String::from("x ");
                // Keep subsequent tags in the paragraph as well. Joining only
                // tag lines preserves fence boundaries and source offsets.
                for line in raw.split_inclusive('\n') {
                    if line.trim_start().starts_with('<') && !is_raw(line) {
                        let end = paragraph.len();
                        let start = paragraph.trim_end_matches(['\r', '\n']).len();
                        paragraph.replace_range(start.., &" ".repeat(end - start));
                    }
                    paragraph.push_str(line);
                }
                let prefix = 2;
                for (part, bytes) in Parser::new(&paragraph).into_offset_iter() {
                    if let Event::Start(Tag::CodeBlock(_)) = part {
                        literal_end = range.start + bytes.end - prefix;
                    }
                    if matches!(part, Event::Text(_))
                        && bytes.end > prefix
                        && range.start + bytes.start.saturating_sub(prefix) >= literal_end
                    {
                        scan(
                            range.start + bytes.start.saturating_sub(prefix)
                                ..range.start + (bytes.end - prefix),
                            &mut opening,
                        );
                    }
                }
            }
            _ => {}
        }
    }
    out
}

// Preserve parser byte positions, including across non-ASCII comments. Convert
// offsets to UTF-16 against the original source only.
pub(crate) fn mask<'a>(source: &'a str, ranges: &[Range<usize>]) -> Cow<'a, str> {
    if ranges.is_empty() {
        return Cow::Borrowed(source);
    }
    let mut bytes = source.as_bytes().to_vec();
    for r in ranges {
        for b in &mut bytes[r.clone()] {
            if !matches!(*b, b'\r' | b'\n') {
                *b = b' ';
            }
        }
        // An inline comment after a list or quote prefix must not turn the rest of its
        // line into an indented code block. Keep a literal sentinel there.
        if !source[r.end..]
            .trim_start_matches([' ', '\t'])
            .starts_with(['\n', '\r'])
            && r.end < source.len()
        {
            let line = source[r.clone()]
                .rfind('\n')
                .map_or(r.start, |i| r.start + i + 1);
            // Delimiter flanking depends on the visible neighbour.
            let before = source[..line].chars().next_back();
            let after = source[r.end..].chars().next();
            bytes[line] = match after {
                Some(c) if c.is_alphanumeric() => b'x',
                Some(c) if c.is_whitespace() && matches!(before, Some('*' | '_')) => b' ',
                _ => b'%',
            };
            bytes[r.end - 1] = if before.is_some_and(char::is_alphanumeric) {
                b'x'
            } else {
                b'%'
            };
        }
    }
    Cow::Owned(String::from_utf8(bytes).expect("only complete characters replaced"))
}

// Masking preserves offsets for the parser. Remove its padding from labels
// by source position, keeping literal percent signs and decoded entities.
pub(crate) fn visible<'a>(text: &'a str, start: usize, ranges: &[Range<usize>]) -> Cow<'a, str> {
    let end = start + text.len();
    let first = ranges.partition_point(|r| r.end <= start);
    if ranges.get(first).is_none_or(|r| r.start >= end) {
        return Cow::Borrowed(text);
    }
    let mut result = String::new();
    let mut cursor = 0;
    for r in ranges[first..].iter().take_while(|r| r.start < end) {
        result.push_str(&text[cursor..r.start.saturating_sub(start)]);
        cursor = r.end.min(end) - start;
        if result.ends_with(' ') && text[cursor..].starts_with(' ') {
            cursor += 1;
        }
    }
    result.push_str(&text[cursor..]);
    Cow::Owned(result)
}

#[uniffi::export]
pub fn reading_source(source: &str) -> String {
    let mut result = String::new();
    let mut start = 0;
    for range in comments(source) {
        result.push_str(&source[start..range.start]);
        result.extend(
            source[range.clone()]
                .chars()
                .filter(|c| matches!(c, '\n' | '\r')),
        );
        start = range.end;
    }
    result.push_str(&source[start..]);
    result
}

#[derive(uniffi::Enum, Debug, PartialEq, Eq)]
pub enum PointKind {
    Heading,
    Item,
    Definition,
    Reference,
}

/// All offsets are UTF-16. A fold hides only complete lines after its label.
#[derive(uniffi::Record, Debug)]
pub struct NotePoint {
    pub kind: PointKind,
    pub label: String,
    pub level: u32,
    pub start: u64,
    pub body: u64,
    pub end: u64,
}

#[uniffi::export]
pub fn note_structure(source: &str) -> Vec<NotePoint> {
    let ranges = comments(source);
    let masked = mask(source, &ranges);
    let mut points: Vec<NotePoint> = Vec::new();
    let mut headings: Vec<usize> = Vec::new();
    let mut depth = 0;
    let mut nested = 0;
    for (event, range) in
        Parser::new_ext(&masked, options() | Options::ENABLE_FOOTNOTES).into_offset_iter()
    {
        let start = range.start;
        let raw = &masked[range.clone()];
        let (kind, label, level, body, end) = match event {
            Event::Start(Tag::BlockQuote(_)) => {
                nested += 1;
                continue;
            }
            Event::End(TagEnd::BlockQuote(_) | TagEnd::FootnoteDefinition) => {
                nested -= 1;
                continue;
            }
            Event::Start(Tag::Heading { level, .. }) if depth == 0 && nested == 0 => {
                let level = level as u32;
                while let Some(&i) = headings.last() {
                    if points[i].level < level {
                        break;
                    }
                    points[i].end = start as u64;
                    headings.pop();
                }
                headings.push(points.len());
                let line = visible(raw.lines().next().unwrap_or(""), start, &ranges);
                let label = line.trim_start_matches('#').trim();
                (
                    PointKind::Heading,
                    label.to_owned(),
                    level,
                    range.end,
                    source.len(),
                )
            }
            Event::Start(Tag::Item) => {
                depth += 1;
                let Some(i) = raw.find('\n') else { continue };
                let body = start + i + 1;
                if body >= range.end {
                    continue;
                }
                (
                    PointKind::Item,
                    visible(&raw[..i], start, &ranges)
                        .trim()
                        .chars()
                        .take(160)
                        .collect(),
                    depth,
                    body,
                    range.end,
                )
            }
            Event::End(TagEnd::Item) => {
                depth -= 1;
                continue;
            }
            Event::Start(Tag::FootnoteDefinition(name)) => {
                nested += 1;
                (
                    PointKind::Definition,
                    name.into_string(),
                    0,
                    range.end,
                    range.end,
                )
            }
            Event::FootnoteReference(name) => (
                PointKind::Reference,
                name.into_string(),
                0,
                range.end,
                range.end,
            ),
            _ => continue,
        };
        points.push(NotePoint {
            kind,
            label,
            level,
            start: start as u64,
            body: body as u64,
            end: end as u64,
        });
    }
    let mut offsets: Vec<_> = points
        .iter_mut()
        .flat_map(|p| [&mut p.start, &mut p.body, &mut p.end])
        .collect();
    offsets.sort_unstable_by_key(|o| **o);
    let (mut cursor, mut units) = (0, 0);
    for offset in offsets {
        let byte = source.floor_char_boundary(*offset as usize);
        units += source[cursor..byte].encode_utf16().count() as u64;
        *offset = units;
        cursor = byte;
    }
    points
}

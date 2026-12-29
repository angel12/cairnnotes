//! Source layout shared by the editor and vault parsers.
use crate::comments::Markdown;
use pulldown_cmark::{Event, Options, Parser, Tag, TagEnd};

pub(crate) fn options() -> Options {
    Options::ENABLE_YAML_STYLE_METADATA_BLOCKS
        | Options::ENABLE_WIKILINKS
        | Options::ENABLE_TASKLISTS
}

#[uniffi::export]
pub fn reading_source(source: &str) -> String {
    Markdown::new(source).text.into_owned()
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
    let doc = Markdown::new(source);
    let visible = doc.text.as_ref();
    let mut points: Vec<NotePoint> = Vec::new();
    let mut headings: Vec<usize> = Vec::new();
    let mut depth = 0;
    let mut nested = 0;
    for (event, range) in
        Parser::new_ext(visible, options() | Options::ENABLE_FOOTNOTES).into_offset_iter()
    {
        let start = range.start;
        let raw = &visible[range.clone()];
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
                    points[i].end = doc.offset(start, false) as u64;
                    headings.pop();
                }
                headings.push(points.len());
                let line = doc.label(start..start + raw.lines().next().unwrap_or("").len());
                let label = line.trim_start_matches('#').trim();
                (
                    PointKind::Heading,
                    label.to_owned(),
                    level,
                    range.end,
                    visible.len(),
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
                    doc.label(start..start + i)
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
        // A final section owns trailing comments, even if its entire body
        // disappeared from Reading. Never fold part of the heading line.
        let section = kind == PointKind::Heading;
        let body = if section && !raw.ends_with(['\r', '\n']) {
            doc.offset(body, true)
        } else {
            doc.offset(body, false)
        };
        let end = if section {
            source.len()
        } else {
            doc.offset(end, false)
        };
        points.push(NotePoint {
            kind,
            label,
            level,
            start: doc.offset(start, true) as u64,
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

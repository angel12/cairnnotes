//! Markdown styling with original source offsets for native text systems.
use pulldown_cmark::{Event, LinkType, Options, Parser, Tag};
use std::ops::Range;

/// Overlapping styles are applied from outermost to innermost.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum MarkdownStyle {
    Heading {
        level: u8,
    },
    Strong,
    Emphasis,
    Strike,
    Highlight,
    Code,
    Metadata,
    Quote,
    Link,
    ListMarker,
    Task {
        checked: bool,
    },
    /// Syntax that can be visually collapsed outside the edited line.
    Delimiter,
}

/// A UTF-16 range into the unmodified Markdown.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct MarkdownSpan {
    pub start: u64,
    pub length: u64,
    pub style: MarkdownStyle,
}

/// Recognize Markdown and wikilinks without rendering or rewriting the document.
#[uniffi::export]
pub fn markdown_spans(source: &str) -> Vec<MarkdownSpan> {
    use MarkdownStyle as Style;
    let options = Options::ENABLE_STRIKETHROUGH
        | Options::ENABLE_TASKLISTS
        | Options::ENABLE_YAML_STYLE_METADATA_BLOCKS
        | Options::ENABLE_WIKILINKS;
    // Nested spans can end out of order. Keep one UTF-16 prefix per 256
    // bytes, then decode only the short tail at each boundary.
    const STEP: usize = 256;
    let mut prefixes = Vec::new();
    if !source.is_ascii() {
        let mut previous = 0;
        let mut offset = 0;
        for byte in (0..=source.len()).step_by(STEP) {
            let end = source.floor_char_boundary(byte);
            offset += source[previous..end].encode_utf16().count() as u64;
            prefixes.push(offset);
            previous = end;
        }
    }
    let position = |byte: usize| {
        if prefixes.is_empty() {
            return byte as u64;
        }
        let block = byte / STEP;
        let start = source.floor_char_boundary(block * STEP);
        prefixes[block] + source[start..byte].encode_utf16().count() as u64
    };
    let mut spans = Vec::new();
    let mut emit = |range: Range<usize>, style| {
        if !range.is_empty() {
            let start = position(range.start);
            spans.push(MarkdownSpan {
                start,
                length: position(range.end) - start,
                style,
            });
        }
    };
    let mut literal_end = 0;
    for (event, range) in Parser::new_ext(source, options).into_offset_iter() {
        let raw = &source[range.clone()];
        let (start, end) = (range.start, range.end);
        let (style, edge) = match event {
            Event::Start(Tag::Heading { level, .. }) => {
                emit(range, Style::Heading { level: level as u8 });
                let prefix = raw.len() - raw.trim_start_matches('#').len();
                if prefix > 0
                    && raw
                        .as_bytes()
                        .get(prefix)
                        .is_some_and(u8::is_ascii_whitespace)
                {
                    emit(
                        start..start + prefix + usize::from(raw.as_bytes()[prefix] == b' '),
                        Style::Delimiter,
                    );
                }
                continue;
            }
            Event::Start(Tag::Strong) => (Style::Strong, 2),
            Event::Start(Tag::Emphasis) => (Style::Emphasis, 1),
            Event::Start(Tag::Strikethrough) => {
                (Style::Strike, if raw.starts_with("~~") { 2 } else { 1 })
            }
            Event::Code(_) => (Style::Code, raw.len() - raw.trim_start_matches('`').len()),
            Event::Start(Tag::CodeBlock(_)) => {
                literal_end = end;
                (Style::Code, 0)
            }
            Event::Start(Tag::MetadataBlock(_)) => {
                literal_end = end;
                (Style::Metadata, 0)
            }
            Event::Text(_) if start >= literal_end && raw.contains("==") => {
                // Pair standalone markers only inside one ordinary text run.
                let mut opening = None;
                for (i, _) in raw.match_indices("==") {
                    if raw[..i].ends_with('=') || raw[i + 2..].starts_with('=') {
                        continue;
                    }
                    if let Some(left) = opening.take() {
                        let inner = &raw[left + 2..i];
                        if !inner.trim().is_empty() && !inner.contains(['\n', '\r']) {
                            emit(start + left + 2..start + i, Style::Highlight);
                            emit(start + left..start + left + 2, Style::Delimiter);
                            emit(start + i..start + i + 2, Style::Delimiter);
                        }
                    } else {
                        opening = Some(i);
                    }
                }
                continue;
            }
            Event::Start(Tag::BlockQuote(_)) => (Style::Quote, 0),
            Event::Start(Tag::Item) => {
                if let Some(i) = raw.find(char::is_whitespace) {
                    emit(start..start + i, Style::ListMarker);
                }
                continue;
            }
            Event::TaskListMarker(checked) => (Style::Task { checked }, 0),
            Event::Start(Tag::Link { link_type, .. }) => {
                emit(range, Style::Link);
                let label = match link_type {
                    LinkType::WikiLink { has_pothole } => {
                        let first = if has_pothole {
                            raw.find('|').map_or(2, |i| i + 1)
                        } else {
                            2
                        };
                        Some(first..raw.len() - 2)
                    }
                    LinkType::Inline => raw.find("](").map(|i| 1..i),
                    LinkType::Autolink | LinkType::Email => Some(1..raw.len() - 1),
                    _ => None,
                };
                if let Some(label) = label.filter(|r| !r.is_empty()) {
                    emit(start..start + label.start, Style::Delimiter);
                    emit(start + label.end..end, Style::Delimiter);
                }
                continue;
            }
            _ => continue,
        };
        emit(range, style);
        if edge > 0 && raw.len() > 2 * edge {
            emit(start..start + edge, Style::Delimiter);
            emit(end - edge..end, Style::Delimiter);
        }
    }
    spans
}

/// Extract text cells for the read-only table viewer, ignoring fenced examples.
#[uniffi::export]
pub fn markdown_tables(source: &str) -> Vec<Vec<Vec<String>>> {
    use pulldown_cmark::TagEnd;
    let options = Options::ENABLE_TABLES | Options::ENABLE_YAML_STYLE_METADATA_BLOCKS;
    let mut tables = Vec::new();
    let mut rows = Vec::new();
    let mut row = Vec::new();
    let mut cell = None;
    for event in Parser::new_ext(source, options) {
        match event {
            Event::Start(Tag::TableCell) => cell = Some(String::new()),
            Event::Text(text) | Event::Code(text) => {
                if let Some(value) = cell.as_mut() {
                    value.push_str(&text)
                }
            }
            Event::End(TagEnd::TableCell) => row.push(cell.take().unwrap_or_default()),
            Event::End(TagEnd::TableHead | TagEnd::TableRow) => rows.push(std::mem::take(&mut row)),
            Event::End(TagEnd::Table) => tables.push(std::mem::take(&mut rows)),
            _ => {}
        }
    }
    tables
}

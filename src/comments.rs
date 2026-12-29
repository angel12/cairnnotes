//! Comment discovery and reversible byte offsets for the visible Markdown.
use pulldown_cmark::{Event, Parser, Tag};
use regex::Regex;
use std::{borrow::Cow, ops::Range, sync::LazyLock};

// Treat HTML syntax and raw bodies as literals during marker discovery only.
// Unlike Markdown HTML blocks, these lexemes end at the closing delimiter,
// even across blank lines. The original newlines still delimit Markdown fences.
fn prose(source: &str) -> Cow<'_, str> {
    if !source.contains('<') {
        return Cow::Borrowed(source);
    }
    static HTML: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(concat!(
            r#"(?is)<!--.*?(?:-->|\z)|<!\[CDATA\[.*?(?:\]\]>|\z)|<\?.*?(?:\?>|\z)"#,
            r#"|</?([a-z][a-z0-9:-]*)(?:\s+(?:[^"'<>]|"[^"]*"|'[^']*')*)?/?>"#
        ))
        .unwrap()
    });
    // Only Markdown-recognized HTML can start a literal. In particular,
    // angle-bracket destinations, escapes, and code examples are not tags.
    let mut html = Parser::new_ext(source, super::structure::options())
        .into_offset_iter()
        .filter_map(|(event, range)| {
            matches!(event, Event::InlineHtml(_) | Event::Html(_)).then_some(range)
        })
        .peekable();
    let mut bytes = source.as_bytes().to_vec();
    // Once a search for a raw end tag fails, no later opener of the
    // same kind can find one. Avoid rescanning the entire suffix.
    let mut exhausted = [false; 4];
    let mut cursor = 0;
    while let Some(hit) = HTML.captures_at(source, cursor) {
        let tag = hit.get(0).unwrap();
        while html.peek().is_some_and(|r| r.end <= tag.start()) {
            html.next();
        }
        let Some(context) = html.peek() else { break };
        if tag.start() < context.start {
            // A regex match outside HTML can span a later, genuine tag.
            cursor = context.start;
            continue;
        }
        cursor = tag.end();
        if let Some(name) = hit.get(1).map(|m| m.as_str())
            && !tag.as_str().starts_with("</")
            && let Some(kind) = ["script", "style", "pre", "textarea"]
                .iter()
                .position(|s| name.eq_ignore_ascii_case(s))
        {
            let tail = &source[cursor..];
            let close = if exhausted[kind] {
                None
            } else {
                tail.match_indices("</").find_map(|(i, _)| {
                    let rest = tail[i + 2..].get(name.len()..)?;
                    (tail[i + 2..i + 2 + name.len()].eq_ignore_ascii_case(name)
                        && rest.trim_start().starts_with('>'))
                    .then(|| cursor + i + 2 + name.len() + rest.find('>').unwrap() + 1)
                })
            };
            if let Some(end) = close {
                cursor = end;
            } else {
                exhausted[kind] = true;
                // A block opener runs to EOF. An inline mention such as
                // “the <script> tag” should leave later prose alone.
                let before = source[..tag.start()].trim_end_matches([' ', '\t']);
                if context.start == tag.start()
                    && (before.is_empty() || before.ends_with(['\r', '\n']))
                {
                    cursor = source.len();
                }
            }
        }
        for byte in &mut bytes[tag.start()..cursor] {
            if !matches!(*byte, b'\r' | b'\n') {
                *byte = b'x';
            }
        }
    }
    Cow::Owned(String::from_utf8(bytes).expect("HTML ranges cover complete characters"))
}

fn comments(source: &str) -> Vec<Range<usize>> {
    let mut out = Vec::new();
    if !source.contains("%%") {
        return out;
    }
    let input = prose(source);
    let mut opening = None;
    let mut literal_end = 0;
    for (event, range) in Parser::new_ext(&input, super::structure::options()).into_offset_iter() {
        match event {
            Event::Start(Tag::MetadataBlock(_) | Tag::CodeBlock(_)) => literal_end = range.end,
            Event::Text(_) if range.start >= literal_end => {
                for (i, _) in input[range.clone()].match_indices("%%") {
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
                        opening = Some(at);
                    }
                }
            }
            _ => {}
        }
    }
    out
}

pub(crate) struct Markdown<'a> {
    pub text: Cow<'a, str>,
    pub comments: Vec<Range<usize>>,
    // Visible byte boundary and cumulative bytes removed there.
    gaps: Vec<(usize, usize)>,
}

impl<'a> Markdown<'a> {
    pub fn new(source: &'a str) -> Self {
        let comments = comments(source);
        let mut gaps = Vec::new();
        let text = if comments.is_empty() {
            Cow::Borrowed(source)
        } else {
            let mut out = String::with_capacity(source.len());
            let mut cursor = 0;
            for range in &comments {
                out.push_str(&source[cursor..range.start]);
                cursor = range.start;
                for (i, _) in source[range.clone()].match_indices(['\r', '\n']) {
                    let at = range.start + i;
                    if at > cursor {
                        gaps.push((out.len(), at - out.len()));
                    }
                    out.push(source.as_bytes()[at] as char);
                    cursor = at + 1;
                }
                gaps.push((out.len(), range.end - out.len()));
                cursor = range.end;
            }
            out.push_str(&source[cursor..]);
            Cow::Owned(out)
        };
        Self {
            text,
            comments,
            gaps,
        }
    }
    // At a gap a visible token starts after the comment and ends before it.
    pub fn offset(&self, at: usize, start: bool) -> usize {
        let i = self
            .gaps
            .partition_point(|&(pos, _)| pos < at || (start && pos == at));
        at + if i == 0 { 0 } else { self.gaps[i - 1].1 }
    }
    pub fn original(&self, r: Range<usize>) -> Range<usize> {
        self.offset(r.start, true)..self.offset(r.end, false)
    }
    // Coalesce only spaces brought together by removing a comment.
    pub fn label(&self, range: Range<usize>) -> Cow<'_, str> {
        let mut cursor = range.start;
        let mut out = String::new();
        let i = self.gaps.partition_point(|&(at, _)| at <= range.start);
        for &(at, _) in self.gaps[i..].iter().take_while(|&&(at, _)| at < range.end) {
            if at >= cursor && self.text.as_bytes()[at - 1..=at] == *b"  " {
                out.push_str(&self.text[cursor..at]);
                cursor = at + 1;
            }
        }
        if cursor == range.start {
            return Cow::Borrowed(&self.text[range]);
        }
        out.push_str(&self.text[cursor..range.end]);
        Cow::Owned(out)
    }
    pub fn touches_gap(&self, r: &Range<usize>) -> bool {
        let i = self.gaps.partition_point(|&(at, _)| at < r.start);
        self.gaps.get(i).is_some_and(|&(at, _)| at <= r.end)
    }
}

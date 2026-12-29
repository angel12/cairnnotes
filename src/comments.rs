//! Comment discovery and reversible byte offsets for the visible Markdown.
use pulldown_cmark::{Event, Parser, Tag, TagEnd};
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
    // Only inspect HTML events. A Markdown code example, escaped tag or
    // angle-bracket link destination must never supply either half of a pair.
    let mut bytes = source.as_bytes().to_vec();
    let mut hide = |range: Range<usize>| {
        for byte in &mut bytes[range] {
            if !matches!(*byte, b'\r' | b'\n') {
                *byte = b'x';
            }
        }
    };
    const RAW: [&str; 4] = ["script", "style", "pre", "textarea"];
    // Raw text has only one meaningful token: its own end tag. In
    // particular, a string containing "<style>" is still script text.
    static CLOSE: LazyLock<[Regex; 4]> =
        LazyLock::new(|| RAW.map(|name| Regex::new(&format!(r"(?i)</{name}\s*>")).unwrap()));
    let mut inline: Option<(usize, usize)> = None;
    let mut nested: Option<(usize, usize)> = None;
    for (event, range) in Parser::new_ext(source, super::structure::options()).into_offset_iter() {
        let block = match event {
            Event::InlineHtml(_) => false,
            Event::Start(Tag::HtmlBlock) => {
                inline = None;
                true
            }
            Event::End(TagEnd::BlockQuote(_) | TagEnd::Item) => {
                inline = None;
                // Only the container surrounding the opener bounds it.
                // Raw text can itself look like a Markdown list or quote.
                if nested.is_some_and(|(_, from)| range.contains(&from)) {
                    nested = None;
                }
                continue;
            }
            Event::Start(Tag::Emphasis | Tag::Strong | Tag::Link { .. } | Tag::Image { .. }) => {
                continue;
            }
            Event::Start(_) => {
                inline = None;
                continue;
            }
            _ => continue,
        };
        let raw = &source[range.clone()];
        let mut cursor = 0;
        while let Some(hit) = HTML.captures_at(raw, cursor) {
            let tag = hit.get(0).unwrap();
            let start = range.start + tag.start();
            cursor = tag.end();
            hide(start..range.start + cursor);
            let Some(name) = hit.get(1).map(|m| m.as_str()) else {
                continue;
            };
            let Some(kind) = RAW.iter().position(|s| name.eq_ignore_ascii_case(s)) else {
                continue;
            };
            // Match a pending opener only against an actual closing tag,
            // never a snippet of text in an attribute or a code example.
            if tag.as_str().starts_with("</") {
                if let Some((open, from)) = nested.or(inline)
                    && open == kind
                {
                    hide(from..range.start + cursor);
                    nested = None;
                    inline = None;
                }
                continue;
            }
            if nested.is_some() || inline.is_some() {
                continue;
            }
            if !block {
                inline = Some((kind, start));
            } else if let Some(close) = CLOSE[kind].find_at(raw, cursor) {
                hide(range.start + cursor..range.start + close.end());
                cursor = close.end();
            } else {
                // An unclosed block ends where CommonMark ends it. Only a
                // nested element needs to look for a later HTML event.
                hide(range.start + cursor..range.end);
                if !raw[..tag.start()].trim().is_empty() {
                    nested = Some((kind, start));
                }
                break;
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

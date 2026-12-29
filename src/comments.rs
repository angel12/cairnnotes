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
    let mut inline = None;
    let mut nested = None;
    for (event, range) in Parser::new_ext(source, super::structure::options()).into_offset_iter() {
        let block = match event {
            Event::InlineHtml(_) => false,
            Event::Start(Tag::HtmlBlock) => {
                inline = None;
                true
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
        for hit in HTML.captures_iter(raw) {
            let tag = hit.get(0).unwrap();
            let start = range.start + tag.start();
            let end = range.start + tag.end();
            hide(start..end);
            let Some(name) = hit.get(1).map(|m| m.as_str()) else {
                continue;
            };
            let Some(kind) = ["script", "style", "pre", "textarea"]
                .iter()
                .position(|s| name.eq_ignore_ascii_case(s))
            else {
                continue;
            };
            let closing = tag.as_str().starts_with("</");
            // A raw body nested in a div can straddle a blank line, where
            // Markdown ends the div block. Require a real HTML closer.
            if let Some((open, from)) = nested
                && closing
                && open == kind
            {
                hide(from..end);
                nested = None;
                continue;
            }
            if !closing {
                // A later element owns its own closer.
                nested = None;
            }
            if block && !closing {
                if raw[..tag.start()].trim().is_empty() {
                    // CommonMark owns the block extent, including container
                    // boundaries for unclosed tags in quotes and lists.
                    let tail = &source[end..range.end];
                    let stop = tail
                        .match_indices("</")
                        .find_map(|(i, _)| {
                            let rest = tail[i + 2..].get(name.len()..)?;
                            (tail[i + 2..i + 2 + name.len()].eq_ignore_ascii_case(name)
                                && rest.trim_start().starts_with('>'))
                            .then(|| end + i + 2 + name.len() + rest.find('>').unwrap() + 1)
                        })
                        .unwrap_or(range.end);
                    hide(end..stop);
                    break;
                }
                nested = Some((kind, start));
            } else if !block {
                if closing {
                    if let Some((open, from)) = inline
                        && open == kind
                    {
                        hide(from..end);
                        inline = None;
                    }
                } else {
                    inline = Some((kind, start));
                }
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

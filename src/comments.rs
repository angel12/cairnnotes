//! Comment discovery and reversible byte offsets for the visible Markdown.
use pulldown_cmark::{Event, Parser, Tag, TagEnd};
use regex::Regex;
use std::{borrow::Cow, ops::Range, sync::LazyLock};

fn column(source: &str, at: usize) -> usize {
    let line = source[..at].rsplit(['\r', '\n']).next().unwrap();
    line.bytes()
        .fold(0, |col, b| col + if b == b'\t' { 4 - col % 4 } else { 1 })
}

// A quote marker consumes one optional column of whitespace. Measure list
// indentation from that point, since quote prefixes can vary between lines.
fn quote_base(source: &str, at: usize) -> usize {
    let line = source[..at].rsplit(['\r', '\n']).next().unwrap();
    let Some((_, rest)) = line.rsplit_once('>') else {
        return 0;
    };
    let end = at - rest.len();
    column(source, end) + usize::from(source[end..].starts_with([' ', '\t']))
}

// Treat HTML syntax and raw bodies as literals during marker discovery only.
// Unlike Markdown HTML blocks, these lexemes end at the closing delimiter,
// even across blank lines. The original newlines still delimit Markdown fences.
fn prose(source: &str) -> Cow<'_, str> {
    if !source.contains('<') {
        return Cow::Borrowed(source);
    }
    static HTML: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(concat!(
            r#"(?s)<!--.*?(?:-->|\z)|<!\[CDATA\[.*?(?:\]\]>|\z)|<\?.*?(?:\?>|\z)"#,
            r#"|</?([a-zA-Z][a-zA-Z0-9:-]*)(?:[ \t\n\r\x0c]+(?:[^"'<>]|"[^"]*"|'[^']*')*)?/?>"#
        ))
        .unwrap()
    });
    // Only HTML events can open a raw body. Code examples, escaped tags
    // and angle-bracket link destinations do not count.
    let mut bytes = source.as_bytes().to_vec();
    let mut hide = |range: Range<usize>, indent: usize| {
        // Keep the container prefix, but mask extra indentation so it
        // cannot turn prose after a closing tag into indented code.
        let mut column = indent;
        let mut pad = false;
        for byte in &mut bytes[range] {
            match *byte {
                b'\r' | b'\n' => {
                    column = 0;
                    pad = false;
                }
                _ if pad && column < indent => {
                    *byte = b' ';
                    column += 1;
                }
                b' ' | b'>' if column < indent => column += 1,
                b'\t' if column < indent => {
                    let next = column + 4 - column % 4;
                    if next > indent {
                        // The tab crosses the boundary. Use masked bytes
                        // to reach the exact column with spaces instead.
                        pad = true;
                        *byte = b' ';
                        column += 1;
                    } else {
                        column = next;
                    }
                }
                _ => {
                    column = indent;
                    *byte = b'x';
                }
            }
        }
    };
    const RAW: [&str; 4] = ["script", "style", "pre", "textarea"];
    // Raw text has only one meaningful token: its own end tag. In
    // particular, a string containing "<style>" is still script text.
    static CLOSE: LazyLock<[Regex; 4]> = LazyLock::new(|| {
        RAW.map(|name| Regex::new(&format!(r"(?i-u:</{name}[ \t\n\r\x0c]*>)")).unwrap())
    });
    let mut inline: Option<(usize, usize)> = None;
    // Inside a raw block Markdown may classify the closing tag as code.
    // Scan the source directly, advancing each iterator only forwards.
    let mut ends = CLOSE.each_ref().map(|re| re.find_iter(source).peekable());
    let mut containers = vec![source.len()];
    let mut masked_until = 0;
    for (event, range) in Parser::new_ext(source, super::structure::options()).into_offset_iter() {
        let block = match event {
            Event::InlineHtml(_) => false,
            Event::Start(Tag::HtmlBlock) => {
                inline = None;
                true
            }
            Event::Start(Tag::BlockQuote(_) | Tag::Item) => {
                inline = None;
                containers.push(range.end);
                continue;
            }
            Event::End(TagEnd::BlockQuote(_) | TagEnd::Item) => {
                inline = None;
                containers.pop();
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
        if range.end <= masked_until {
            continue;
        }
        let indent = if block && containers.len() > 1 {
            column(source, range.start)
        } else {
            0
        };
        let mut cursor = masked_until.saturating_sub(range.start);
        while let Some(hit) = HTML.captures_at(raw, cursor) {
            let tag = hit.get(0).unwrap();
            let start = range.start + tag.start();
            cursor = tag.end();
            hide(start..range.start + cursor, indent);
            let Some(name) = hit.get(1).map(|m| m.as_str()) else {
                continue;
            };
            let Some(kind) = RAW.iter().position(|s| name.eq_ignore_ascii_case(s)) else {
                continue;
            };
            // Match a pending opener only against an actual closing tag,
            // never a snippet of text in an attribute or a code example.
            if tag.as_str().starts_with("</") {
                if let Some((open, from)) = inline
                    && open == kind
                {
                    hide(from..range.start + cursor, indent);
                    inline = None;
                }
                continue;
            }
            if inline.is_some() {
                continue;
            }
            if !block {
                inline = Some((kind, start));
                continue;
            }
            // Nested elements can span blank lines, but cannot extend past
            // their enclosing Markdown list item or block quote.
            let limit = if raw[..tag.start()].trim().is_empty() {
                range.end
            } else {
                *containers.last().unwrap()
            };
            let end = &mut ends[kind];
            while end.next_if(|m| m.start() < range.start + cursor).is_some() {}
            masked_until = end
                .next_if(|m| m.end() <= limit)
                .map_or(range.end, |m| m.end());
            hide(range.start + cursor..masked_until, indent);
            if masked_until >= range.end {
                break;
            }
            cursor = masked_until - range.start;
        }
    }
    Cow::Owned(String::from_utf8(bytes).expect("HTML ranges cover complete characters"))
}

pub(crate) struct Comment {
    pub range: Range<usize>,
    quotes: usize,
    item_indent: Option<usize>,
}

fn comments(source: &str) -> Vec<Comment> {
    let mut out = Vec::new();
    if !source.contains("%%") {
        return out;
    }
    let input = prose(source);
    let mut opening = None;
    let mut items = Vec::new();
    let mut quotes = 0;
    let mut shared_quotes = 0;
    let mut literal_end = 0;
    for (event, range) in Parser::new_ext(&input, super::structure::options()).into_offset_iter() {
        match event {
            Event::Start(Tag::Item) => {
                // The item range starts at the marker or its leading spaces.
                // A task checkbox belongs to the content, not the marker.
                let marker = source[range.clone()].trim_start_matches([' ', '\t']);
                let after = marker.trim_start_matches(|c: char| {
                    c.is_ascii_digit() || matches!(c, '.' | ')' | '-' | '+' | '*')
                });
                let marker_end = column(source, range.end - after.len());
                let content = after.trim_start_matches([' ', '\t']);
                let col = column(source, range.end - content.len());
                // A blank item or code on the first line uses one column
                // after the marker for subsequent paragraphs.
                let padding = match col - marker_end {
                    n @ 1..=4 if !content.starts_with(['\r', '\n']) => n,
                    _ => 1,
                };
                let base = quote_base(source, range.start);
                items.push((range.start, quotes, marker_end + padding - base));
            }
            Event::End(TagEnd::Item) => {
                items.pop();
            }
            Event::Start(Tag::BlockQuote(_)) => quotes += 1,
            Event::End(TagEnd::BlockQuote(_)) => {
                quotes -= 1;
                shared_quotes = shared_quotes.min(quotes);
            }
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
                        out.push(Comment {
                            range: start..at + 2,
                            quotes: shared_quotes,
                            item_indent: items
                                .iter()
                                .rev()
                                .find(|(item, _, _)| *item <= start)
                                .map(
                                    |&(_, depth, indent)| {
                                        if depth == shared_quotes { indent } else { 0 }
                                    },
                                ),
                        });
                    } else {
                        opening = Some(at);
                        shared_quotes = quotes;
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
    pub comments: Vec<Comment>,
    // Visible byte boundary and cumulative bytes removed there.
    gaps: Vec<(usize, usize)>,
}

impl<'a> Markdown<'a> {
    pub fn new(source: &'a str) -> Self {
        Self::build(source, true)
    }

    pub fn reading(source: &'a str) -> String {
        Self::build(source, false).text.into_owned()
    }

    fn build(source: &'a str, parsing: bool) -> Self {
        static ITEM_PREFIX: LazyLock<Regex> = LazyLock::new(|| {
            Regex::new(r"^(?:[ >\t]*(?:[-+*]|[0-9]{1,9}[.)])[ \t]+(?:\[[ xX]\][ \t]+)?)+$").unwrap()
        });
        static CHECKBOX: LazyLock<Regex> =
            LazyLock::new(|| Regex::new(r"^\[[ xX]\][ \t]+$").unwrap());
        let comments = comments(source);
        let mut gaps = Vec::new();
        let text = if comments.is_empty() {
            Cow::Borrowed(source)
        } else {
            let mut out = String::with_capacity(source.len());
            let mut cursor = 0;
            let mut leading = false;
            let mut at_indent = true;
            for comment in &comments {
                let range = &comment.range;
                let before = &source[cursor..range.start];
                out.push_str(before);
                cursor = range.start;
                // Track only the newly appended text. A list prefix can
                // span several comments, including one before a checkbox.
                let prefix = if let Some((_, line)) = before.rsplit_once(['\r', '\n']) {
                    at_indent = true;
                    leading = false;
                    line
                } else {
                    before
                };
                leading = comment.item_indent.is_some()
                    && ((leading && (prefix.is_empty() || CHECKBOX.is_match(prefix)))
                        || ((at_indent || leading) && ITEM_PREFIX.is_match(prefix)));
                let multiline = source[range.clone()].contains(['\r', '\n']);
                at_indent =
                    multiline || (at_indent && prefix.trim_matches([' ', '\t', '>']).is_empty());
                let tail = source[range.end..].trim_start_matches([' ', '\t']);
                // CommonMark closes empty items at a blank line. Keep a
                // parser-only placeholder when no visible title follows.
                if parsing && leading && (multiline || tail.starts_with(['\r', '\n'])) {
                    out.push('\u{a0}');
                    cursor += 2;
                }
                for (i, _) in source[range.clone()].match_indices(['\r', '\n']) {
                    let at = range.start + i;
                    if at > cursor {
                        gaps.push((out.len(), at - out.len()));
                    }
                    out.push(source.as_bytes()[at] as char);
                    cursor = at + 1;
                    // Blank lines without their quote markers end the quote
                    // and can turn the next list continuation into code.
                    for _ in 0..comment.quotes {
                        let rest = source[cursor..range.end].trim_start_matches([' ', '\t']);
                        let Some(after) = rest.strip_prefix('>') else {
                            break;
                        };
                        let end = range.end - after.len();
                        out.push_str(&source[cursor..end]);
                        cursor = end;
                    }
                    // Extra padding inside a comment must not turn its
                    // visible tail into an indented code block.
                    if let Some(indent) = comment.item_indent {
                        let limit = quote_base(source, cursor) + indent;
                        let start = cursor;
                        let mut col = column(source, cursor);
                        while col < limit {
                            match source.as_bytes()[cursor] {
                                b' ' => col += 1,
                                b'\t' => col += 4 - col % 4,
                                _ => break,
                            }
                            cursor += 1;
                        }
                        out.push_str(&source[start..cursor]);
                    }
                }
                // Keep the existing indentation. Joining the spaces on
                // either side of a comment could create an indented code block.
                cursor = if leading || at_indent {
                    source.len() - tail.len()
                } else {
                    range.end
                };
                gaps.push((out.len(), cursor - out.len()));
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

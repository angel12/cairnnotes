//! Source-aware links for navigation and conservative rename planning.
use pulldown_cmark::{CowStr, Event, LinkType, Options, Parser, Tag, TagEnd};
use std::ops::Range;
use std::path::Path;
use unicode_casefold::UnicodeCaseFold;
use unicode_normalization::UnicodeNormalization;

/// Shared comparison key. Always return the original disk spelling to callers.
#[uniffi::export]
pub fn link_key(path: &str) -> String {
    path.nfd().case_fold().nfc().collect()
}

/// An inline link or embed, with UTF-16 ranges for both the link and destination.
#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct NoteLink {
    pub target: String,
    pub start: u64,
    pub length: u64,
    pub destination: u64,
    pub destination_length: u64,
    pub wiki: bool,
    pub embed: bool,
}

/// Read inline and wiki destinations without matching code, YAML, or escaped brackets.
///
/// Links are in document order, an outer link before an image nested in its
/// text. Destination ranges never overlap, so a caller that sorts by
/// destination can rewrite them in reverse order. Each destination range covers the
/// link's own source text, which may contain escapes or entities that `target`
/// has decoded. Reference-style links are not reported.
#[uniffi::export]
pub fn note_links(source: &str) -> Vec<NoteLink> {
    parse_note(source, false).links
}

/// Index search metadata alongside link destinations without constructing editor spans.
#[derive(Default, uniffi::Record)]
pub struct NoteIndex {
    pub links: Vec<NoteLink>,
    pub inline_tags: Vec<String>,
    pub aliases: Vec<String>,
    pub properties: std::collections::HashMap<String, Vec<String>>,
    pub has_open_tasks: bool,
    pub has_done_tasks: bool,
}

#[uniffi::export]
pub fn index_note(source: &str) -> NoteIndex {
    parse_note(source, true)
}

// Aliases are suggestions only. A chosen result still opens its real path.
fn index_properties(header: &str, result: &mut NoteIndex) {
    use serde_yaml_ng::Value;
    let Some((_, body)) = header.split_once('\n') else {
        return;
    };
    let Some((yaml, "---" | "...")) = body.trim_end().rsplit_once('\n') else {
        return;
    };
    let Ok(Value::Mapping(fields)) = crate::yaml::value(yaml) else {
        return;
    };
    for (key, value) in fields {
        let Some(name) = key.as_str() else {
            continue;
        };
        let alias = name.eq_ignore_ascii_case("aliases") || name.eq_ignore_ascii_case("alias");
        let items = match &value {
            Value::Sequence(items) => items.as_slice(),
            other => std::slice::from_ref(other),
        };
        let values = result.properties.entry(name.to_owned()).or_default();
        for item in items {
            match item {
                Value::String(s) => {
                    let text = s.trim();
                    if alias && !text.is_empty() && !text.contains(['\r', '\n']) {
                        result.aliases.push(text.to_owned());
                    }
                    values.push(s.clone());
                }
                Value::Bool(b) => values.push(b.to_string()),
                Value::Number(n) => values.push(n.to_string()),
                _ => {}
            }
        }
    }
}

fn parse_note(source: &str, collect_search: bool) -> NoteIndex {
    let options = Options::ENABLE_YAML_STYLE_METADATA_BLOCKS
        | Options::ENABLE_WIKILINKS
        | Options::ENABLE_TASKLISTS;
    let mut result = NoteIndex::default();
    let mut literal_end = 0;
    let mut tags = std::collections::BTreeSet::new();
    let mut open: Vec<OpenLink> = Vec::new();
    let mut found = Vec::new();
    let doc = crate::comments::Markdown::new(source);
    let visible = doc.text.as_ref();
    for (event, range) in Parser::new_ext(visible, options).into_offset_iter() {
        // Everything inside a link's text extends it; its own end event does not.
        if let Some(link) = open.last_mut()
            && !matches!(event, Event::End(TagEnd::Link | TagEnd::Image))
        {
            link.text_end = link.text_end.max(range.end);
        }
        match event {
            Event::Start(Tag::MetadataBlock(_)) => {
                literal_end = range.end;
                if collect_search && range.start == 0 && !doc.touches_gap(&range) {
                    index_properties(&visible[range], &mut result);
                }
            }
            Event::Start(Tag::CodeBlock(_)) => literal_end = range.end,
            Event::TaskListMarker(done) => {
                if doc
                    .original(crate::markdown::task_marker(visible, range))
                    .len()
                    != 3
                {
                    continue;
                }
                if done {
                    result.has_done_tasks = true;
                } else {
                    result.has_open_tasks = true;
                }
            }
            Event::Text(_) if collect_search && range.start >= literal_end => {
                for (offset, _) in visible[range.clone()].match_indices('#') {
                    let pos = range.start + offset;
                    if pos != 0 && !visible[..pos].ends_with(char::is_whitespace) {
                        continue;
                    }
                    // Markdown can split a tag at an underscore, so read through the full name.
                    let tail = &visible[pos + 1..];
                    let tag = tail
                        .split(|c: char| !c.is_alphanumeric() && !"_-/".contains(c))
                        .next()
                        .unwrap_or_default();
                    if tag.chars().any(|c| !c.is_numeric()) {
                        tags.insert(tag);
                    }
                }
            }
            Event::Start(Tag::Link {
                link_type,
                dest_url,
                ..
            }) => open.push(OpenLink::new(range, link_type, dest_url, false)),
            Event::Start(Tag::Image {
                link_type,
                dest_url,
                ..
            }) => open.push(OpenLink::new(range, link_type, dest_url, true)),
            Event::End(TagEnd::Link | TagEnd::Image) => {
                let Some(link) = open.pop() else { continue };
                if let Some(parent) = open.last_mut() {
                    parent.text_end = parent.text_end.max(link.range.end);
                }
                // A comment in the label leaves the visible destination editable.
                if let Some(mut found_link) = locate(visible, link)
                    && !doc.touches_gap(&found_link.destination)
                {
                    found_link.destination = doc.original(found_link.destination);
                    found_link.range = doc.original(found_link.range);
                    found.push(found_link);
                }
            }
            _ => {}
        }
    }
    result.links = to_utf16(source, found);
    result.inline_tags = tags.into_iter().map(str::to_owned).collect();
    result
}

/// A link or image whose text the parser is still emitting.
struct OpenLink<'a> {
    range: Range<usize>,
    kind: LinkType,
    dest: CowStr<'a>,
    embed: bool,
    /// The furthest byte covered by the link text so far.
    text_end: usize,
}

impl<'a> OpenLink<'a> {
    fn new(range: Range<usize>, kind: LinkType, dest: CowStr<'a>, embed: bool) -> Self {
        // Skip `[` or `![` so an empty text still starts inside the brackets.
        let text_end = range.start + 1 + usize::from(embed);
        Self {
            range,
            kind,
            dest,
            embed,
            text_end,
        }
    }
}

/// A link with byte ranges, before conversion to UTF-16.
struct FoundLink {
    target: String,
    range: Range<usize>,
    destination: Range<usize>,
    wiki: bool,
    embed: bool,
}

/// Find the source range of a link's own destination, or skip the link.
fn locate(source: &str, link: OpenLink<'_>) -> Option<FoundLink> {
    let raw = &source[link.range.clone()];
    let wiki = matches!(link.kind, LinkType::WikiLink { .. });
    let (destination, target) = if wiki {
        let inner = raw
            .strip_prefix(if link.embed { "![[" } else { "[[" })?
            .strip_suffix("]]")?;
        let mut target = inner.split('|').next().unwrap_or_default();
        if target.len() < inner.len() {
            // Obsidian escapes the alias pipe as `\|` inside tables.
            target = target.strip_suffix('\\').unwrap_or(target);
        }
        let at = 2 + usize::from(link.embed);
        (at..at + target.len(), target.to_owned())
    } else if link.kind == LinkType::Inline {
        let range = inline_destination(raw, link.text_end - link.range.start, &link.dest)?;
        (range, link.dest.into_string())
    } else {
        return None;
    };
    if target.is_empty() || target.contains(':') || target.starts_with("//") {
        return None;
    }
    let base = link.range.start;
    Some(FoundLink {
        target,
        destination: base + destination.start..base + destination.end,
        range: link.range,
        wiki,
        embed: link.embed,
    })
}

/// Locate the destination of an inline link whose text ends at or after `text_end`.
///
/// The parser reports only the whole link, so this reads the destination
/// syntax after the closing bracket and then checks it against the parser.
fn inline_destination(raw: &str, text_end: usize, dest: &str) -> Option<Range<usize>> {
    // Text events cover escapes, code spans and nested links, so the first
    // `](` after them normally closes the link text. A wikilink-shaped text
    // such as `[![[a.png]]](b.md)` leaves a stray bracket first, so try the
    // next few as well. Each attempt reparses the tail, hence the cap.
    raw.get(text_end..)?
        .match_indices("](")
        .take(4)
        .find_map(|(at, _)| destination_after(raw, text_end + at, dest))
}

/// The destination that follows the `]` at `close`, if the rest of `raw` is
/// exactly one destination and title for `dest`.
fn destination_after(raw: &str, close: usize, dest: &str) -> Option<Range<usize>> {
    let tail = &raw[close + 1..];
    let body = tail.strip_prefix('(')?;
    let body = body.trim_start_matches([' ', '\t', '\n', '\r']);
    let angle = body.starts_with('<');
    let length = if angle {
        angle_destination_len(&body[1..])?
    } else {
        bare_destination_len(body)
    };
    let start = raw.len() - body.len() + usize::from(angle);
    let range = start..start + length;
    // Confirm that the tail is one complete destination and title, and that
    // the slice decodes to the parser's destination after escapes and entities.
    if !is_inline_link_to(&format!("[x]{tail}"), dest) {
        return None;
    }
    let slice = &raw[range.clone()];
    if slice != dest {
        let wrapped = if angle {
            format!("[x](<{slice}>)")
        } else {
            format!("[x]({slice})")
        };
        if !is_inline_link_to(&wrapped, dest) {
            return None;
        }
    }
    Some(range)
}

/// Whether all of `text` is a single inline link to `dest`.
fn is_inline_link_to(text: &str, dest: &str) -> bool {
    matches!(
        Parser::new(text).into_offset_iter().nth(1),
        Some((
            Event::Start(Tag::Link {
                link_type: LinkType::Inline,
                dest_url,
                ..
            }),
            range,
        )) if range == (0..text.len()) && dest_url.as_ref() == dest
    )
}

/// Bytes up to the unescaped `>` that closes an angle-bracket destination.
fn angle_destination_len(body: &str) -> Option<usize> {
    let mut chars = body.char_indices().peekable();
    while let Some((i, c)) = chars.next() {
        match c {
            '\\' => {
                chars.next_if(|(_, n)| n.is_ascii_punctuation());
            }
            '>' => return Some(i),
            '<' | '\n' | '\r' => return None,
            _ => {}
        }
    }
    None
}

/// Bytes in a bare destination: up to whitespace, a control character or an
/// unbalanced `)`, skipping escaped punctuation.
fn bare_destination_len(body: &str) -> usize {
    let mut depth = 0usize;
    let mut chars = body.char_indices().peekable();
    while let Some((i, c)) = chars.next() {
        match c {
            '\\' => {
                chars.next_if(|(_, n)| n.is_ascii_punctuation());
            }
            '(' => depth += 1,
            ')' if depth == 0 => return i,
            ')' => depth -= 1,
            c if c == ' ' || c.is_ascii_control() => return i,
            _ => {}
        }
    }
    body.len()
}

/// Put links in document order, an outer link before the image inside it, and
/// convert byte offsets to UTF-16 for Swift.
fn to_utf16(source: &str, mut found: Vec<FoundLink>) -> Vec<NoteLink> {
    found.sort_by_key(|link| link.range.start);
    let mut offsets: Vec<usize> = found
        .iter()
        .flat_map(|l| {
            [
                l.range.start,
                l.range.end,
                l.destination.start,
                l.destination.end,
            ]
        })
        .collect();
    offsets.sort_unstable();
    offsets.dedup();
    let mut units = Vec::with_capacity(offsets.len());
    let (mut cursor, mut count) = (0, 0);
    for &offset in &offsets {
        count += source[cursor..offset].encode_utf16().count() as u64;
        cursor = offset;
        units.push(count);
    }
    let at = |offset: usize| units[offsets.partition_point(|&o| o < offset)];
    found
        .into_iter()
        .map(|link| NoteLink {
            start: at(link.range.start),
            length: at(link.range.end) - at(link.range.start),
            destination: at(link.destination.start),
            destination_length: at(link.destination.end) - at(link.destination.start),
            target: link.target,
            wiki: link.wiki,
            embed: link.embed,
        })
        .collect()
}

/// Resolve relative or vault paths and unique basenames. Never leave the vault.
#[uniffi::export]
pub fn resolve(notes: &[String], source: &str, link: &str) -> Option<String> {
    resolve_path(notes, source, link, true, None)
}

/// Resolve attachments without adding a Markdown extension.
#[uniffi::export]
pub fn resolve_asset(paths: &[String], source: &str, link: &str) -> Option<String> {
    resolve_path(paths, source, link, false, None)
}

/// Only offer notes tied for first place under the normal resolution rules.
#[uniffi::export]
pub fn ambiguous_targets(notes: &[String], source: &str, link: &str) -> Vec<String> {
    let mut matches = Vec::new();
    resolve_path(notes, source, link, true, Some(&mut matches));
    if matches.len() > 1 {
        matches
    } else {
        Vec::new()
    }
}

fn resolve_path(
    notes: &[String],
    source: &str,
    link: &str,
    note: bool,
    mut matches: Option<&mut Vec<String>>,
) -> Option<String> {
    let target = link.split(['#', '|']).next()?.trim();
    if target.is_empty() {
        return notes.iter().find(|p| p.as_str() == source).cloned();
    }
    let decoded = percent_encoding::percent_decode_str(target)
        .decode_utf8()
        .ok()?;
    if decoded.contains(['\\', ':']) || decoded.starts_with("//") {
        return None;
    }
    let name = if !note || decoded.to_ascii_lowercase().ends_with(".md") {
        decoded.into_owned()
    } else {
        format!("{decoded}.md")
    };
    let mut components: Vec<_> = source.split('/').collect();
    components.pop();
    if name.starts_with('/') {
        components.clear()
    }
    for part in name.split('/') {
        match part {
            "" | "." => {}
            ".." => {
                components.pop()?;
            }
            _ => components.push(part),
        }
    }
    let local = components.join("/");
    let local_key = link_key(&local);
    let name_key = link_key(&name);
    let mut best = 0;
    let mut found = None;
    for path in notes {
        let key = link_key(path);
        let rank = if path == &local {
            5
        } else if key == local_key {
            4
        } else if name.starts_with(['.', '/']) {
            continue;
        } else if name.contains('/') && path == &name {
            3
        } else if name.contains('/') && key == name_key {
            2
        } else if Path::new(&key).ends_with(&name_key) {
            1
        } else {
            continue;
        };
        if rank >= best
            && let Some(paths) = &mut matches
        {
            if rank > best {
                paths.clear();
            }
            paths.push(path.clone());
        }
        if rank > best {
            best = rank;
            found = Some(path)
        } else if rank == best {
            found = None
        }
    }
    found.cloned()
}

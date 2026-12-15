//! Source-aware links for navigation and conservative rename planning.
use pulldown_cmark::{Event, LinkType, Options, Parser, Tag};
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

/// Read inline destinations without matching code, YAML, or escaped brackets.
#[uniffi::export]
pub fn note_links(source: &str) -> Vec<NoteLink> {
    parse_note(source, false).links
}

/// Index search metadata alongside link destinations without constructing editor spans.
#[derive(Default, uniffi::Record)]
pub struct NoteIndex {
    pub links: Vec<NoteLink>,
    pub inline_tags: Vec<String>,
    pub has_open_tasks: bool,
    pub has_done_tasks: bool,
}

#[uniffi::export]
pub fn index_note(source: &str) -> NoteIndex {
    parse_note(source, true)
}

fn parse_note(source: &str, collect_search: bool) -> NoteIndex {
    let options = Options::ENABLE_YAML_STYLE_METADATA_BLOCKS
        | Options::ENABLE_WIKILINKS
        | Options::ENABLE_TASKLISTS;
    let mut result = NoteIndex::default();
    let mut literal_end = 0;
    let mut tags = std::collections::BTreeSet::new();
    let mut links = Vec::new();
    let mut cursor = 0;
    let mut start = 0;
    for (event, range) in Parser::new_ext(source, options).into_offset_iter() {
        let (kind, dest, embed) = match event {
            Event::Start(Tag::CodeBlock(_) | Tag::MetadataBlock(_)) => {
                literal_end = range.end;
                continue;
            }
            Event::TaskListMarker(done) => {
                if done {
                    result.has_done_tasks = true;
                } else {
                    result.has_open_tasks = true;
                }
                continue;
            }
            Event::Text(_) if collect_search && range.start >= literal_end => {
                for (offset, _) in source[range.clone()].match_indices('#') {
                    let pos = range.start + offset;
                    if pos != 0 && !source[..pos].ends_with(char::is_whitespace) {
                        continue;
                    }
                    // Markdown can split a tag at an underscore, so read through the full name.
                    let tail = &source[pos + 1..];
                    let tag = tail
                        .split(|c: char| !c.is_alphanumeric() && !"_-/".contains(c))
                        .next()
                        .unwrap_or_default();
                    if tag.chars().any(|c| !c.is_numeric()) {
                        tags.insert(tag);
                    }
                }
                continue;
            }
            Event::Start(Tag::Link {
                link_type,
                dest_url,
                ..
            }) => (link_type, dest_url, false),
            Event::Start(Tag::Image {
                link_type,
                dest_url,
                ..
            }) => (link_type, dest_url, true),
            _ => continue,
        };
        let raw = &source[range.clone()];
        let wiki = matches!(kind, LinkType::WikiLink { .. });
        let (index, target) = if wiki {
            let Some(inner) = raw
                .trim_start_matches('!')
                .strip_prefix("[[")
                .and_then(|r| r.strip_suffix("]]"))
            else {
                continue;
            };
            (
                2 + usize::from(embed),
                inner.split('|').next().unwrap_or_default(),
            )
        } else if kind == LinkType::Inline {
            let Some(index) = raw.match_indices("](").find_map(|(i, _)| {
                let tail = raw[i + 2..].trim_start().trim_start_matches('<');
                tail.starts_with(dest.as_ref())
                    .then_some(raw.len() - tail.len())
            }) else {
                continue;
            };
            (index, dest.as_ref())
        } else {
            continue;
        };
        if target.is_empty() || target.contains(':') || target.starts_with("//") {
            continue;
        }
        start += source[cursor..range.start].encode_utf16().count() as u64;
        cursor = range.start;
        links.push(NoteLink {
            target: target.to_owned(),
            start,
            length: raw.encode_utf16().count() as u64,
            destination: start + raw[..index].encode_utf16().count() as u64,
            destination_length: target.encode_utf16().count() as u64,
            wiki,
            embed,
        });
    }
    result.links = links;
    result.inline_tags = tags.into_iter().map(str::to_owned).collect();
    result
}

/// Resolve relative or vault paths and unique basenames. Never leave the vault.
#[uniffi::export]
pub fn resolve(notes: &[String], source: &str, link: &str) -> Option<String> {
    resolve_path(notes, source, link, true)
}

/// Resolve attachments without adding a Markdown extension.
#[uniffi::export]
pub fn resolve_asset(paths: &[String], source: &str, link: &str) -> Option<String> {
    resolve_path(paths, source, link, false)
}

fn resolve_path(notes: &[String], source: &str, link: &str, note: bool) -> Option<String> {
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
        if rank > best {
            best = rank;
            found = Some(path)
        } else if rank == best {
            found = None
        }
    }
    found.cloned()
}

//! Source-aware links for navigation and conservative rename planning.
use pulldown_cmark::{Event, LinkType, Options, Parser, Tag};
use std::path::Path;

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
    let options = Options::ENABLE_YAML_STYLE_METADATA_BLOCKS | Options::ENABLE_WIKILINKS;
    let mut links = Vec::new();
    let mut cursor = 0;
    let mut start = 0;
    for (event, range) in Parser::new_ext(source, options).into_offset_iter() {
        let (kind, dest, embed) = match event {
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
    links
}

/// Resolve relative or vault paths and unique basenames. Never leave the vault.
#[uniffi::export]
pub fn resolve(notes: &[String], source: &str, link: &str) -> Option<String> {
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
    let name = if decoded.to_ascii_lowercase().ends_with(".md") {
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
    if let Some(path) = notes.iter().find(|p| **p == local) {
        return Some(path.clone());
    }
    if name.starts_with(['.', '/']) {
        return None;
    }
    if name.contains('/') && notes.contains(&name) {
        return Some(name);
    }
    let mut candidates = notes.iter().filter(|p| Path::new(p).ends_with(&name));
    let first = candidates.next()?;
    candidates.next().is_none().then(|| first.clone())
}

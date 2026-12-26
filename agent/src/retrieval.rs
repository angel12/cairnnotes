//! Rank saved passages. Only embedding vectors are cached, never a list of authorized paths.
use crate::{Vault, line_ends, model};
use cairn::link_key;
use model2vec_rs::model::StaticModel;
use pulldown_cmark::{Event, Options, Parser, Tag, TagEnd};
use serde::Serialize;
use sha2::{Digest, Sha256};
use std::{
    collections::{HashMap, HashSet},
    io,
    path::{Path, PathBuf},
};

#[derive(Serialize, schemars::JsonSchema)]
pub struct Hit {
    pub path: String,
    pub revision: String,
    pub heading: Option<String>,
    pub start_line: usize,
    pub end_line: usize,
    pub excerpt: String,
    pub score: f32,
}

#[derive(Serialize, schemars::JsonSchema)]
pub struct Results {
    pub mode: String,
    pub hits: Vec<Hit>,
    pub warnings: Vec<String>,
}

pub enum Query<'a> {
    Text(&'a str),
    Related(&'a str),
}

pub struct Retriever {
    directory: Option<PathBuf>,
    model: Option<StaticModel>,
    vectors: HashMap<[u8; 32], Vec<f32>>,
}

struct Passage<'a> {
    heading: Option<&'a str>,
    start: usize,
    end: usize,
    text: &'a str,
}

/// The one-based first line and text of each heading, as CommonMark parses them, so
/// fenced and indented code and front matter never contribute headings.
fn headings(body: &str) -> Vec<(usize, String)> {
    let options = Options::ENABLE_YAML_STYLE_METADATA_BLOCKS
        | Options::ENABLE_WIKILINKS
        | Options::ENABLE_TASKLISTS;
    let mut result = Vec::new();
    let mut line = 1;
    let mut counted = 0;
    let mut current: Option<String> = None;
    for (event, range) in Parser::new_ext(body, options).into_offset_iter() {
        match event {
            Event::Start(Tag::Heading { .. }) => {
                let start = range.start.max(counted);
                line += line_ends(&body[counted..start]).count();
                counted = start;
                current = Some(String::new());
            }
            Event::End(TagEnd::Heading(_)) => result.extend(current.take().map(|t| (line, t))),
            Event::Text(text) | Event::Code(text) => {
                if let Some(title) = current.as_mut() {
                    title.push_str(&text);
                }
            }
            Event::SoftBreak | Event::HardBreak => {
                if let Some(title) = current.as_mut() {
                    title.push(' ');
                }
            }
            _ => (),
        }
    }
    result
}

// Keep line numbers from the original bytes, including CRLF and split long lines.
fn passages(body: &str, mut emit: impl FnMut(Passage<'_>)) {
    const MAX: usize = 768;
    let titles = headings(body);
    let mut titles = titles.iter().peekable();
    let mut heading = None;
    let mut start = 0;
    let mut first = 1;
    let mut offset = 0;
    let mut last = 0;
    let tail = (!body.is_empty() && !body.ends_with(['\r', '\n'])).then_some(body.len());
    for (i, end) in line_ends(body).chain(tail).enumerate() {
        let line = &body[offset..end];
        let line_no = i + 1;
        let trimmed = line.trim();
        let title = titles
            .next_if(|(at, _)| *at == line_no)
            .map(|(_, title)| title.trim());
        if title.is_some() || trimmed.is_empty() || end - start > MAX {
            if start < offset {
                emit(Passage {
                    heading,
                    start: first,
                    end: i,
                    text: body[start..offset].trim(),
                });
            }
            start = offset;
            first = line_no;
        }
        offset = end;
        last = line_no;
        if let Some(title) = title {
            heading = Some(&title[..title.floor_char_boundary(160)]).filter(|t| !t.is_empty());
        }
        if trimmed.is_empty() {
            start = offset;
            first = line_no + 1;
        }
        while offset - start > MAX {
            let boundary = body.floor_char_boundary(start + MAX);
            let end = body[start..boundary]
                .rfind(char::is_whitespace)
                .filter(|n| *n >= MAX / 2)
                .map_or(boundary, |n| start + n);
            let text = body[start..end].trim();
            if !text.is_empty() {
                emit(Passage {
                    heading,
                    start: line_no,
                    end: line_no,
                    text,
                });
            }
            start = offset - body[end..offset].trim_start().len();
            first = line_no + usize::from(start == offset);
        }
    }
    if start < offset {
        emit(Passage {
            heading,
            start: first,
            end: last,
            text: body[start..offset].trim(),
        });
    }
}

// Repeated folder names should not make unrelated notes look similar.
fn title(path: &str) -> &str {
    Path::new(path)
        .file_stem()
        .and_then(|name| name.to_str())
        .unwrap_or(path)
}

fn terms(text: &str) -> HashSet<&str> {
    text.split(|c: char| !c.is_alphanumeric())
        .filter(|s| {
            !matches!(
                *s,
                "" | "a"
                    | "an"
                    | "the"
                    | "of"
                    | "to"
                    | "for"
                    | "is"
                    | "in"
                    | "on"
                    | "and"
                    | "how"
                    | "what"
                    | "my"
                    | "are"
                    | "with"
                    | "do"
                    | "i"
            )
        })
        .collect()
}

impl Retriever {
    pub fn new(directory: Option<PathBuf>) -> Self {
        Self {
            directory,
            model: None,
            vectors: HashMap::new(),
        }
    }

    fn similarity(&mut self, text: &str, query: &[f32]) -> f32 {
        let Some(model) = &self.model else { return 0.0 };
        let key = Sha256::digest(text.as_bytes()).into();
        if self.vectors.len() >= 32768 {
            self.vectors.clear();
        }
        let vector = self
            .vectors
            .entry(key)
            .or_insert_with(|| model.encode_single(text));
        query
            .iter()
            .zip(vector.iter())
            .map(|(a, b)| a * b)
            .sum::<f32>()
            .clamp(0.0, 1.0)
    }

    pub fn search(&mut self, vault: &Vault, query: Query<'_>, limit: usize) -> io::Result<Results> {
        if !(1..=20).contains(&limit) {
            return Err(io::Error::other("limit must be between 1 and 20"));
        }
        if let Query::Text(text) = query
            && (text.trim().is_empty() || text.len() > 4096)
        {
            return Err(io::Error::other(
                "provide a nonempty query up to 4096 bytes",
            ));
        }
        let mut report = vault.list()?;
        let (text, exclude) = match query {
            Query::Text(text) => (text.trim().to_owned(), None),
            Query::Related(path) => {
                let note = vault.read(path)?;
                if !report.paths.contains(&note.path) {
                    return Err(io::Error::other("use a visible Markdown path"));
                }
                let end = note.body.floor_char_boundary(32768);
                if end < note.body.len() {
                    report
                        .warnings
                        .push("Related-note query uses the first 32 KiB of the source.".into());
                }
                (
                    format!("{}\n{}", title(&note.path), &note.body[..end]),
                    Some(note.path),
                )
            }
        };
        if self.model.is_none() {
            if let Some(path) = self.directory.as_ref() {
                self.model = Some(model::load(path)?);
            } else if let Some(path) = model::default_directory()
                && path.try_exists()?
            {
                self.model = Some(model::load(&path)?);
            }
        }
        let dense = self.model.as_ref().map(|model| model.encode_single(&text));
        let key = link_key(&text);
        let words = terms(&key);
        let mut hits = Vec::new();
        for path in report.paths {
            if Some(&path) == exclude.as_ref() {
                continue;
            }
            let note = match vault.read_listed(&path) {
                Ok(note) => note,
                Err(error) => {
                    report.warnings.push(format!("{path}: {error}"));
                    continue;
                }
            };
            let title = title(&path);
            let mut best: Option<Hit> = None;
            passages(&note.body, |passage| {
                let context = format!(
                    "{title}\n{}\n{}",
                    passage.heading.unwrap_or_default(),
                    passage.text
                );
                let normalized = link_key(&context);
                let tokens = terms(&normalized);
                let overlap = words.intersection(&tokens).count() as f32;
                let divisor = if exclude.is_some() {
                    ((words.len() * tokens.len()) as f32).sqrt()
                } else {
                    words.len() as f32
                };
                let coverage = overlap / divisor.max(1.0);
                let exact = exclude.is_none()
                    && normalized.contains(&key)
                    && (words.is_empty() || overlap > 0.0);
                let similarity = dense.as_ref().map_or(0.0, |q| self.similarity(&context, q));
                if !exact && coverage == 0.0 && similarity < 0.30 {
                    return;
                }
                // Exact phrase, distinct term coverage and normalized vector similarity.
                let lexical = 0.75 * coverage + if exact { 0.25 } else { 0.0 };
                let score = if dense.is_some() {
                    0.60 * similarity + 0.40 * lexical
                } else {
                    lexical
                };
                if best.as_ref().is_none_or(|prior| score > prior.score) {
                    best = Some(Hit {
                        path: path.clone(),
                        revision: note.revision.clone(),
                        heading: passage.heading.map(str::to_owned),
                        start_line: passage.start,
                        end_line: passage.end,
                        excerpt: passage.text.to_owned(),
                        score,
                    });
                }
            });
            if let Some(hit) = best {
                hits.push(hit);
                hits.sort_by(|a, b| {
                    b.score
                        .total_cmp(&a.score)
                        .then_with(|| a.path.cmp(&b.path))
                });
                hits.truncate(limit);
            }
        }
        Ok(Results {
            mode: if dense.is_some() { "hybrid" } else { "keyword" }.into(),
            hits,
            warnings: report.warnings,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::passages;
    use proptest::prelude::*;

    /// (heading, start line, end line, trimmed text) of each passage.
    fn split(body: &str) -> Vec<(Option<String>, usize, usize, String)> {
        let mut result = Vec::new();
        passages(body, |p| {
            result.push((
                p.heading.map(str::to_owned),
                p.start,
                p.end,
                p.text.to_owned(),
            ))
        });
        result
    }

    fn heading_of(body: &str, text: &str) -> Option<String> {
        split(body)
            .into_iter()
            .find(|p| p.3 == text)
            .unwrap_or_else(|| panic!("no passage {text:?} in {body:?}"))
            .0
    }

    #[test]
    fn backtick_info_string_cannot_open_a_fence() {
        let body = "# One\n\n```inline``` code span\n\n# Two\n\nafter";
        assert_eq!(heading_of(body, "after").as_deref(), Some("Two"));
    }

    #[test]
    fn fences_close_only_with_the_same_marker_and_enough_length() {
        let body = "# Out\n\n````\n```\n# Not a heading\n~~~~\n````\n\ntext\n\n~~~ rust\n# Also not\n~~~\n\nend";
        assert_eq!(heading_of(body, "text").as_deref(), Some("Out"));
        assert_eq!(heading_of(body, "end").as_deref(), Some("Out"));
    }

    #[test]
    fn indented_code_and_front_matter_have_no_headings() {
        let body =
            "---\ntitle: x\n# yaml comment\n---\n\n# Real\n\nPara\n\n    # code comment\n\nafter";
        assert_eq!(heading_of(body, "after").as_deref(), Some("Real"));
        assert_eq!(heading_of(body, "Para").as_deref(), Some("Real"));
    }

    #[test]
    fn headings_with_crlf_closing_hashes_and_setext() {
        let body = "## Closed ##\r\nbody\r\n\r\nSetext `code`\r\n===\r\n\r\nlast";
        let parts = split(body);
        assert_eq!(
            parts[0],
            (Some("Closed".into()), 1, 2, "## Closed ##\r\nbody".into())
        );
        assert_eq!(heading_of(body, "last").as_deref(), Some("Setext code"));
        assert_eq!(parts.last().unwrap().1, 7);
    }

    #[test]
    fn citations_follow_each_markdown_line_ending() {
        for newline in ["\n", "\r\n", "\r"] {
            let body = [
                "# One", "", "first", "# Two", "", "second", "# Three", "", "third",
            ]
            .join(newline);
            let parts = split(&body);
            assert_eq!(parts[3], (Some("Two".into()), 6, 6, "second".into()));
            assert_eq!(parts[5], (Some("Three".into()), 9, 9, "third".into()));

            let full = "x".repeat(768);
            let body = format!("{full}{newline}banana");
            assert_eq!(
                split(&body),
                [(None, 1, 1, full), (None, 2, 2, "banana".into())]
            );
        }
    }

    proptest! {
        #[test]
        fn passages_cover_every_visible_byte_within_their_lines(
            body in proptest::collection::vec(
                prop_oneof![
                    Just("`"), Just("~"), Just("#"), Just(" "), Just("    "), Just("\n"),
                    Just("\r"), Just("\r\n"), Just("é"), Just("🌲"), Just("word"), Just("> "), Just("---"),
                ],
                0..400,
            ).prop_map(|parts| parts.concat())
        ) {
            let line_of = |offset: usize| body[..offset].replace("\r\n", "\n").matches(['\r','\n']).count() + 1;
            let mut covered = vec![false; body.len()];
            let mut previous = 0;
            passages(&body, |p| {
                let at = p.text.as_ptr() as usize - body.as_ptr() as usize;
                assert!(at >= previous, "passages overlap or go backwards");
                assert!(!p.text.is_empty() && p.text.len() <= 768);
                assert_eq!(p.text, p.text.trim());
                assert_eq!(line_of(at), p.start);
                assert_eq!(line_of(at + p.text.len()), p.end);
                assert!(p.heading.is_none_or(|h| !h.is_empty() && h.len() <= 160));
                covered[at..at + p.text.len()].fill(true);
                previous = at + p.text.len();
            });
            for (i, c) in body.char_indices() {
                assert!(c.is_whitespace() || covered[i], "byte {i} not in any passage");
            }
        }
    }
}

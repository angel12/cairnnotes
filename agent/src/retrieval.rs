//! Rank saved passages. Only embedding vectors are cached, never a list of authorized paths.
use crate::{Vault, model};
use cairn::link_key;
use model2vec_rs::model::StaticModel;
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

// Keep line numbers from the original bytes, including CRLF and split long lines.
fn passages(body: &str, mut emit: impl FnMut(Passage<'_>)) {
    const MAX: usize = 768;
    let mut heading = None;
    let mut start = 0;
    let mut first = 1;
    let mut offset = 0;
    let mut last = 0;
    let mut fence = None;
    for (i, line) in body.split_inclusive('\n').enumerate() {
        let line_no = i + 1;
        let trimmed = line.trim();
        if let Some(delimiter) = trimmed.chars().next().filter(|c| matches!(c, '`' | '~')) {
            let rest = trimmed.trim_start_matches(delimiter);
            let length = trimmed.len() - rest.len();
            match fence {
                Some((open, count)) if delimiter == open && length >= count && rest.is_empty() => {
                    fence = None
                }
                None if length >= 3 => fence = Some((delimiter, length)),
                _ => (),
            }
        }
        let title = trimmed.trim_start_matches('#');
        let is_heading = fence.is_none()
            && (1..=6).contains(&(trimmed.len() - title.len()))
            && title.starts_with(char::is_whitespace);
        if is_heading || trimmed.is_empty() || offset + line.len() - start > MAX {
            if start < offset {
                emit(Passage {
                    heading,
                    start: first,
                    end: i,
                    text: &body[start..offset],
                });
            }
            start = offset;
            first = line_no;
        }
        offset += line.len();
        last = line_no;
        if is_heading {
            let title = title.trim();
            heading = Some(&title[..title.floor_char_boundary(160)]);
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
            emit(Passage {
                heading,
                start: first,
                end: line_no,
                text: &body[start..end],
            });
            start = end;
            first = line_no;
        }
    }
    if start < offset {
        emit(Passage {
            heading,
            start: first,
            end: last,
            text: &body[start..offset],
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
                if !report.paths.iter().any(|p| p == path) {
                    return Err(io::Error::other("use an exact visible Markdown path"));
                }
                let note = vault.read(path)?;
                let end = note.body.floor_char_boundary(32768);
                if end < note.body.len() {
                    report
                        .warnings
                        .push("Related-note query uses the first 32 KiB of the source.".into());
                }
                (
                    format!("{}\n{}", title(path), &note.body[..end]),
                    Some(path),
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
            if Some(path.as_str()) == exclude {
                continue;
            }
            let note = match vault.read(&path) {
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
                    passage.text.trim()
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
                        excerpt: passage.text.trim().to_owned(),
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

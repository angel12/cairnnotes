//! Markdown checkboxes with the context a combined to-do list needs.
use crate::markdown::task_marker;
use pulldown_cmark::{Event, Options, Parser, Tag, TagEnd};

/// Characters of a heading copied into each task below it. Shared folders can
/// deliver a huge heading above thousands of tasks.
const MAX_HEADING: usize = 200;

/// A checkbox list item.
#[derive(Clone, Debug, PartialEq, Eq, Hash, uniffi::Record)]
pub struct NoteTask {
    /// The item's first paragraph without Markdown syntax, on one line.
    pub text: String,
    pub checked: bool,
    /// UTF-16 offset of the marker's `[`. The state character follows it.
    pub marker: u64,
    /// Enclosing list items.
    pub depth: u32,
    /// The start of the closest heading above the item, or empty.
    pub heading: String,
}

/// List checkboxes in document order, skipping code and YAML.
#[uniffi::export]
pub fn note_tasks(source: &str) -> Vec<NoteTask> {
    let options = Options::ENABLE_STRIKETHROUGH
        | Options::ENABLE_TASKLISTS
        | Options::ENABLE_YAML_STYLE_METADATA_BLOCKS
        | Options::ENABLE_WIKILINKS;
    let mut tasks = Vec::new();
    let mut heading = String::new();
    let mut in_heading = false;
    // The item whose first paragraph is still being read.
    let mut current: Option<NoteTask> = None;
    let mut depth = 0u32;
    let (mut cursor, mut units) = (0, 0);
    let doc = crate::comments::Markdown::new(source);
    let visible = doc.text.as_ref();
    for (event, range) in Parser::new_ext(visible, options).into_offset_iter() {
        // Any block boundary ends the item's own text; inline tags do not.
        let boundary = match &event {
            Event::Start(tag) => !is_inline(&tag.to_end()),
            Event::End(tag) => !is_inline(tag),
            Event::TaskListMarker(_) | Event::Rule => true,
            _ => false,
        };
        if boundary {
            tasks.extend(current.take().map(finish));
        }
        match event {
            Event::Start(Tag::Item) => depth += 1,
            Event::End(TagEnd::Item) => depth = depth.saturating_sub(1),
            Event::Start(Tag::Heading { .. }) => {
                heading.clear();
                in_heading = true;
            }
            Event::End(TagEnd::Heading(_)) => {
                in_heading = false;
                if !doc.comments.is_empty() {
                    heading = heading.trim().to_owned();
                }
                if let Some((end, _)) = heading.char_indices().nth(MAX_HEADING) {
                    heading.truncate(end);
                }
            }
            Event::TaskListMarker(checked) => {
                // Markers arrive in document order, so count only the gap.
                let marker = doc.original(task_marker(visible, range));
                if marker.len() != 3 {
                    continue;
                }
                let start = marker.start;
                units += source[cursor..start].encode_utf16().count() as u64;
                cursor = start;
                current = Some(NoteTask {
                    text: String::new(),
                    checked,
                    marker: units,
                    depth: depth.saturating_sub(1),
                    heading: heading.clone(),
                });
            }
            Event::Text(text) | Event::Code(text) => {
                let text = if !doc.comments.is_empty() && text.as_ref() == &visible[range.clone()] {
                    doc.label(range)
                } else {
                    std::borrow::Cow::Borrowed(text.as_ref())
                };
                if let Some(task) = current.as_mut() {
                    task.text.push_str(&text);
                } else if in_heading {
                    heading.push_str(&text);
                }
            }
            Event::SoftBreak | Event::HardBreak => {
                if let Some(task) = current.as_mut() {
                    task.text.push(' ');
                } else if in_heading {
                    heading.push(' ');
                }
            }
            _ => {}
        }
    }
    tasks.extend(current.map(finish));
    tasks
}

fn is_inline(tag: &TagEnd) -> bool {
    matches!(
        tag,
        TagEnd::Emphasis | TagEnd::Strong | TagEnd::Strikethrough | TagEnd::Link | TagEnd::Image
    )
}

fn finish(mut task: NoteTask) -> NoteTask {
    task.text = task.text.trim().to_owned();
    task
}

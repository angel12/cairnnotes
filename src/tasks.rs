//! Markdown checkboxes with the context a combined to-do list needs.
use crate::{
    Failure,
    markdown::{table_budget_prefix, task_marker},
};
use pulldown_cmark::{Event, Options, Parser, Tag, TagEnd};
use regex::Regex;
use std::{ops::Range, sync::LazyLock};

/// Characters of a heading copied into each task below it. Shared folders can
/// deliver a huge heading above thousands of tasks.
const MAX_HEADING: usize = 200;

/// A checkbox list item.
#[derive(Clone, Debug, Default, PartialEq, Eq, Hash, uniffi::Record)]
pub struct NoteTask {
    /// The item's first paragraph without Markdown syntax or its due date, on one line.
    pub text: String,
    pub checked: bool,
    /// UTF-16 offset of the marker's `[`. The state character follows it.
    pub marker: u64,
    /// Enclosing list items.
    pub depth: u32,
    /// The start of the closest heading above the item, or empty.
    pub heading: String,
    /// `YYYY-MM-DD`, from a date written the way Obsidian's Tasks plugin does.
    pub due: Option<String>,
}

/// Replace `length` UTF-16 units at `start` with `text`.
#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct TaskEdit {
    pub start: u64,
    pub length: u64,
    pub text: String,
}

/// JavaScript's line ends, where the Tasks plugin stops reading a to-do.
const LINE_ENDS: [char; 4] = ['\r', '\n', '\u{2028}', '\u{2029}'];

/// Where a to-do's due date is, or could go. Ranges are bytes in the line.
struct DueField<'a> {
    /// The end of the to-do, before any trailing space and `^block-id`.
    end: usize,
    /// Symbol to date, rightmost first.
    dates: Vec<Range<usize>>,
    /// The line's other fields.
    others: Vec<&'a str>,
    /// Whether the plugin could read the line another way.
    unclear: bool,
}

/// JavaScript's whitespace, which the plugin's patterns and trimming use.
fn is_space(c: char) -> bool {
    c == '\u{feff}' || (c.is_whitespace() && c != '\u{85}')
}

fn trim_end(text: &str) -> &str {
    text.trim_end_matches(is_space)
}

/// Read the fields that end a line as the Tasks plugin does: dates, priority, recurrence,
/// IDs and tags in any order. A date followed by ordinary words is only text.
fn due_field(line: &str) -> DueField<'_> {
    /// The plugin gives up on a line after this many passes.
    const PASSES: usize = 21;
    const DUE: usize = 3;
    static BLOCK: LazyLock<Regex> =
        LazyLock::new(|| Regex::new(r"(?:^|[\s\x{FEFF}--\x{85}])\^[A-Za-z0-9-]+$").unwrap());
    // Each pass removes at most one of each, in the plugin's order.
    static FIELDS: LazyLock<Vec<Regex>> = LazyLock::new(|| {
        let date = |symbols| format!(r"[{symbols}]\x{{FE0F}}? *[0-9]{{4}}-[0-9]{{2}}-[0-9]{{2}}$");
        [
            r"[🔺⏫🔼🔽⏬]\x{FE0F}?$".into(),
            date("✅"),
            date("❌"),
            date("📅📆🗓"),
            date("⏳⌛"),
            date("🛫"),
            date("➕"),
            r"🔁\x{FE0F}? *[A-Za-z0-9, !]+$".into(),
            r"🏁\x{FE0F}? *[A-Za-z]+$".into(),
            r##"(?:^|[\s\x{FEFF}--\x{85}])#[^ !@#$%^&*(),.?":{}|<>]+$"##.into(),
            r"🆔\x{FE0F}? *[A-Za-z0-9_-]+$".into(),
            r"⛔\x{FE0F}? *[A-Za-z0-9_-]+(?: *, *[A-Za-z0-9_-]+ *)*$".into(),
        ]
        .iter()
        .map(|pattern: &String| Regex::new(pattern).unwrap())
        .collect()
    });
    let mut rest = trim_end(line);
    let mut unclear = false;
    if let Some(id) = BLOCK.find(rest) {
        // Only an ordinary space starts an ID for the plugin.
        unclear = !id.as_str().starts_with([' ', '^']);
        rest = trim_end(&rest[..id.start()]);
    }
    let end = rest.len();
    let (mut dates, mut others) = (Vec::new(), Vec::new());
    for _ in 0..PASSES {
        let before = rest.len();
        for (index, field) in FIELDS.iter().enumerate() {
            if let Some(found) = field.find(rest) {
                if index == DUE {
                    dates.push(found.range());
                } else {
                    others.push(found.as_str().trim());
                }
                rest = trim_end(&rest[..found.start()]);
            }
        }
        if rest.len() == before {
            break;
        }
    }
    DueField {
        end,
        dates,
        others,
        unclear,
    }
}

/// The ten ASCII characters ending a date field, if they are a real calendar date.
fn calendar_date(field: &str) -> Option<&str> {
    let date = field.get(field.len().checked_sub(10)?..)?;
    let b = date.as_bytes();
    let digits = |range: Range<usize>| -> Option<u32> {
        b[range].iter().try_fold(0, |n, d| {
            d.is_ascii_digit().then(|| n * 10 + u32::from(d - b'0'))
        })
    };
    let (year, month, day) = (digits(0..4)?, digits(5..7)?, digits(8..10)?);
    let days = match month {
        2 if year.is_multiple_of(4) && (!year.is_multiple_of(100) || year.is_multiple_of(400)) => {
            29
        }
        2 => 28,
        4 | 6 | 9 | 11 => 30,
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        _ => return None,
    };
    (b[4] == b'-' && b[7] == b'-' && year > 0 && (1..=days).contains(&day)).then_some(date)
}

/// The rest of the line after a marker that ends at `start`, as far as the plugin reads.
fn line_after(source: &str, start: usize) -> &str {
    source[start..].split(LINE_ENDS).next().unwrap_or_default()
}

/// Plan the smallest edit that sets, changes or (with `None`) removes one due date.
/// `marker` is the task's `NoteTask::marker`.
///
/// # Errors
/// Refuses a to-do whose date is ambiguous or unreadable, and any edit that would change
/// more than that one date when the note is read again.
#[uniffi::export]
pub fn set_task_due(source: &str, marker: u64, due: Option<String>) -> Result<TaskEdit, Failure> {
    let refuse = |reason: &str| Failure::Invalid {
        reason: reason.into(),
    };
    if due
        .as_ref()
        .is_some_and(|d| d.len() != 10 || calendar_date(d).is_none())
    {
        return Err(refuse("Choose a valid date."));
    }
    let mut expected = note_tasks(source);
    let index = expected
        .iter()
        .position(|t| t.marker == marker)
        .ok_or_else(|| refuse("This to-do is no longer in the note."))?;
    let mut units = 0;
    let at = source
        .char_indices()
        .find(|(_, c)| {
            let here = units == marker;
            units += c.len_utf16() as u64;
            here
        })
        .map(|(i, _)| i + 3)
        .ok_or_else(|| refuse("This to-do is no longer in the note."))?;
    let line = line_after(source, at);
    let field = due_field(line);
    if field.unclear {
        return Err(refuse(
            "The end of this to-do can’t be read reliably. Open the note to change its date.",
        ));
    }
    let (range, text) = match (field.dates.as_slice(), &due) {
        ([], None) => (field.end..field.end, String::new()),
        ([], Some(date)) => (field.end..field.end, format!(" 📅 {date}")),
        ([one], _) if calendar_date(&line[one.clone()]).is_none() => {
            return Err(refuse(
                "This to-do has a due date that isn’t a real day. Open the note to fix it.",
            ));
        }
        ([_], _) if expected[index].due.is_none() => {
            return Err(refuse(
                "This to-do’s date is inside a comment, code or a link. Open the note to change it.",
            ));
        }
        // Keep the symbol and spacing already there.
        ([one], Some(date)) => (one.end - 10..one.end, date.clone()),
        ([one], None) => {
            let start = trim_end(&line[..one.start]).len();
            let after = line[one.end..].chars().next();
            // Fields may touch the date, and would join the word before it. A bare `[ ]`
            // ending the file is no longer a checkbox.
            let joins = after.is_some_and(|c| !is_space(c));
            let bare = start == 0 && at + one.end == source.len();
            let gap = if joins || bare { " " } else { "" };
            (start..one.end, gap.to_owned())
        }
        _ => {
            return Err(refuse(
                "This to-do has more than one due date. Open the note to keep one.",
            ));
        }
    };
    let range = at + range.start..at + range.end;
    let mut updated = source.to_owned();
    updated.replace_range(range.clone(), &text);
    let length = source[range.clone()].encode_utf16().count() as u64;
    let added = text.encode_utf16().count() as u64;
    // Read the result back. Multi-line code, links and comments can give the line's end
    // another meaning, so nothing but this date may differ.
    expected[index].due = due;
    for task in &mut expected[index + 1..] {
        task.marker = task.marker + added - length;
    }
    // A tag can also swallow a field that touches it once a date follows them.
    let after = due_field(line_after(&updated, at)).others;
    let kept = field.others.iter().all(|other| after.contains(other));
    if !kept || note_tasks(&updated) != expected || !same_structure(source, &updated) {
        return Err(refuse(
            "This date can’t be changed safely here. Open the note to edit it.",
        ));
    }
    Ok(TaskEdit {
        start: source[..range.start].encode_utf16().count() as u64,
        length,
        text,
    })
}

/// Whether two notes differ only in plain text, with tables and formulas read as Obsidian does.
fn same_structure(a: &str, b: &str) -> bool {
    let options = Options::ENABLE_STRIKETHROUGH
        | Options::ENABLE_TASKLISTS
        | Options::ENABLE_YAML_STYLE_METADATA_BLOCKS
        | Options::ENABLE_WIKILINKS
        | Options::ENABLE_TABLES
        | Options::ENABLE_MATH;
    let (a, b) = (
        crate::comments::Markdown::new(a),
        crate::comments::Markdown::new(b),
    );
    // Wide tables cost far more memory than their text.
    let readable = |text: &str| table_budget_prefix(text) == text.len();
    if !readable(a.text.as_ref()) || !readable(b.text.as_ref()) {
        return false;
    }
    let events = |text| Parser::new_ext(text, options).filter(|e| !matches!(e, Event::Text(_)));
    events(a.text.as_ref()).eq(events(b.text.as_ref()))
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
    // Its due date as written, until the end of the line it is on.
    let mut due: Option<&str> = None;
    // Where the item's latest text outside code, links and emphasis starts.
    let mut plain = 0;
    let mut inline = 0u32;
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
            tasks.extend(current.take().map(|task| finish(task, due.take(), plain)));
            inline = 0;
        }
        let code = matches!(event, Event::Code(_));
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
                let line = line_after(source, marker.end);
                // Ambiguous and impossible dates stay in the text.
                let field = due_field(line);
                due = match field.dates.as_slice() {
                    [one] if !field.unclear && calendar_date(&line[one.clone()]).is_some() => {
                        Some(&line[one.clone()])
                    }
                    _ => None,
                };
                plain = 0;
                let start = marker.start;
                units += source[cursor..start].encode_utf16().count() as u64;
                cursor = start;
                current = Some(NoteTask {
                    text: String::new(),
                    checked,
                    marker: units,
                    depth: depth.saturating_sub(1),
                    heading: heading.clone(),
                    due: None,
                });
            }
            Event::Text(text) | Event::Code(text) => {
                let text = if !doc.comments.is_empty() && text.as_ref() == &visible[range.clone()] {
                    doc.label(range)
                } else {
                    std::borrow::Cow::Borrowed(text.as_ref())
                };
                if let Some(task) = current.as_mut() {
                    // The plugin's line can end inside this text.
                    let end = text.find(LINE_ENDS).unwrap_or(text.len());
                    for (part, ends) in [(&text[..end], end < text.len()), (&text[end..], false)] {
                        task.text.push_str(part);
                        if code || inline > 0 {
                            plain = task.text.len();
                        }
                        if ends {
                            take_due(task, due.take(), plain);
                        }
                    }
                } else if in_heading {
                    heading.push_str(&text);
                }
            }
            Event::SoftBreak | Event::HardBreak => {
                if let Some(task) = current.as_mut() {
                    take_due(task, due.take(), plain);
                    task.text.push(' ');
                } else if in_heading {
                    heading.push(' ');
                }
            }
            Event::Start(tag) if is_inline(&tag.to_end()) => inline += 1,
            Event::End(tag) if is_inline(&tag) => inline = inline.saturating_sub(1),
            _ => {}
        }
    }
    tasks.extend(current.map(|task| finish(task, due, plain)));
    tasks
}

fn is_inline(tag: &TagEnd) -> bool {
    matches!(
        tag,
        TagEnd::Emphasis | TagEnd::Strong | TagEnd::Strikethrough | TagEnd::Link | TagEnd::Image
    )
}

/// Move a date from the end of the text so far into `due`. Only plain text, from `plain`
/// on, counts: a date in a comment, code or a link is not the to-do's.
fn take_due(task: &mut NoteTask, due: Option<&str>, plain: usize) {
    if let Some(field) = due
        && let Some(at) = task.text.rfind(field)
        && at >= plain
        && let Some(date) = calendar_date(field)
    {
        task.due = Some(date.to_owned());
        let after = task.text.split_off(at + field.len());
        task.text.truncate(at);
        task.text.truncate(trim_end(&task.text).len());
        if after.starts_with(|c| !is_space(c)) {
            task.text.push(' ');
        }
        task.text.push_str(&after);
    }
}

fn finish(mut task: NoteTask, due: Option<&str>, plain: usize) -> NoteTask {
    take_due(&mut task, due, plain);
    task.text = task.text.trim().to_owned();
    task
}

//! Markdown styling with original source offsets for native text systems.
use pulldown_cmark::{Event, LinkType, Options, Parser, Tag, TagEnd};
use std::ops::Range;

/// Overlapping styles are applied from outermost to innermost.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum MarkdownStyle {
    Heading {
        level: u8,
    },
    Strong,
    Emphasis,
    Strike,
    Highlight,
    Code,
    Metadata,
    Comment,
    Quote,
    Link,
    ListMarker,
    Task {
        checked: bool,
    },
    /// Syntax that can be visually collapsed outside the edited line.
    Delimiter,
}

/// A UTF-16 range into the unmodified Markdown.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct MarkdownSpan {
    pub start: u64,
    pub length: u64,
    pub style: MarkdownStyle,
}

/// Recognize Markdown and wikilinks without rendering or rewriting the document.
#[uniffi::export]
pub fn markdown_spans(source: &str) -> Vec<MarkdownSpan> {
    use MarkdownStyle as Style;
    let options = Options::ENABLE_STRIKETHROUGH
        | Options::ENABLE_TASKLISTS
        | Options::ENABLE_YAML_STYLE_METADATA_BLOCKS
        | Options::ENABLE_WIKILINKS;
    // Nested spans can end out of order. Keep one UTF-16 prefix per 256
    // bytes, then decode only the short tail at each boundary.
    const STEP: usize = 256;
    let mut prefixes = Vec::new();
    if !source.is_ascii() {
        let mut previous = 0;
        let mut offset = 0;
        for byte in (0..=source.len()).step_by(STEP) {
            let end = source.floor_char_boundary(byte);
            offset += source[previous..end].encode_utf16().count() as u64;
            prefixes.push(offset);
            previous = end;
        }
    }
    let position = |byte: usize| {
        // Never slice inside a character, even if a range is miscomputed.
        let byte = source.floor_char_boundary(byte.min(source.len()));
        if prefixes.is_empty() {
            return byte as u64;
        }
        let block = byte / STEP;
        let start = source.floor_char_boundary(block * STEP);
        prefixes[block] + source[start..byte].encode_utf16().count() as u64
    };
    let mut spans = Vec::new();
    let doc = crate::comments::Markdown::new(source);
    let mut emit = |range: Range<usize>, style| {
        let range = doc.original(range);
        if !range.is_empty() {
            let start = position(range.start);
            spans.push(MarkdownSpan {
                start,
                length: position(range.end) - start,
                style,
            });
        }
    };
    let mut literal_end = 0;
    let mut inline_ends = Vec::new();
    let mut previous_end = 0;
    let visible = doc.text.as_ref();
    for (event, range) in Parser::new_ext(visible, options).into_offset_iter() {
        let raw = &visible[range.clone()];
        let (start, end) = (range.start, range.end);
        // The last child covers the end of the label, including any nested
        // image or code span. An empty link follows its own full start range.
        let label_end = std::mem::replace(&mut previous_end, end);
        let (style, edge) = match event {
            Event::End(TagEnd::Link) if inline_ends.last() == Some(&end) => {
                inline_ends.pop();
                if let Some(offset) = visible.get(label_end..end).and_then(|tail| tail.find("](")) {
                    emit(start..start + 1, Style::Delimiter);
                    emit(label_end + offset..end, Style::Delimiter);
                }
                continue;
            }
            Event::Start(Tag::Heading { level, .. }) => {
                emit(range, Style::Heading { level: level as u8 });
                let prefix = raw.len() - raw.trim_start_matches('#').len();
                if prefix > 0
                    && raw
                        .as_bytes()
                        .get(prefix)
                        .is_some_and(u8::is_ascii_whitespace)
                {
                    emit(
                        start..start + prefix + usize::from(raw.as_bytes()[prefix] == b' '),
                        Style::Delimiter,
                    );
                }
                continue;
            }
            Event::Start(Tag::Strong) => (Style::Strong, 2),
            Event::Start(Tag::Emphasis) => (Style::Emphasis, 1),
            Event::Start(Tag::Strikethrough) => {
                (Style::Strike, if raw.starts_with("~~") { 2 } else { 1 })
            }
            Event::Code(_) => {
                // Inside links pulldown-cmark can report a range whose opening
                // and closing backtick runs differ; only mark what both share.
                let opening = raw.len() - raw.trim_start_matches('`').len();
                let closing = raw.len() - raw.trim_end_matches('`').len();
                (Style::Code, opening.min(closing))
            }
            Event::Start(Tag::CodeBlock(_)) => {
                literal_end = end;
                (Style::Code, 0)
            }
            Event::Start(Tag::MetadataBlock(_)) => {
                literal_end = end;
                (Style::Metadata, 0)
            }
            Event::Text(_) if start >= literal_end && raw.contains("==") => {
                // Pair standalone markers only inside one ordinary text run.
                let mut opening = None;
                for (i, _) in raw.match_indices("==") {
                    if raw[..i].ends_with('=') || raw[i + 2..].starts_with('=') {
                        continue;
                    }
                    if let Some(left) = opening.take() {
                        let inner = &raw[left + 2..i];
                        if !inner.trim().is_empty() && !inner.contains(['\n', '\r']) {
                            emit(start + left + 2..start + i, Style::Highlight);
                            emit(start + left..start + left + 2, Style::Delimiter);
                            emit(start + i..start + i + 2, Style::Delimiter);
                        }
                    } else {
                        opening = Some(i);
                    }
                }
                continue;
            }
            Event::Start(Tag::BlockQuote(_)) => (Style::Quote, 0),
            Event::Start(Tag::Item) => {
                // The item range can include indentation left over from its parent.
                let item = raw.trim_start_matches([' ', '\t']);
                let marker = start + raw.len() - item.len();
                if let Some(i) = item.find(char::is_whitespace) {
                    emit(marker..marker + i, Style::ListMarker);
                }
                continue;
            }
            Event::TaskListMarker(checked) => {
                let marker = task_marker(visible, range);
                if doc.original(marker.clone()).len() == 3 {
                    emit(marker, Style::Task { checked });
                }
                continue;
            }
            Event::Start(Tag::Link { link_type, .. }) => {
                emit(range, Style::Link);
                let label = match link_type {
                    LinkType::WikiLink { has_pothole } => {
                        let first = if has_pothole {
                            raw.find('|').map_or(2, |i| i + 1)
                        } else {
                            2
                        };
                        Some(first..raw.len() - 2)
                    }
                    LinkType::Inline => {
                        inline_ends.push(end);
                        None
                    }
                    LinkType::Autolink | LinkType::Email => Some(1..raw.len() - 1),
                    _ => None,
                };
                if let Some(label) = label.filter(|r| !r.is_empty()) {
                    emit(start..start + label.start, Style::Delimiter);
                    emit(start + label.end..end, Style::Delimiter);
                }
                continue;
            }
            _ => continue,
        };
        emit(range, style);
        if edge > 0 && raw.len() > 2 * edge {
            emit(start..start + edge, Style::Delimiter);
            emit(end - edge..end, Style::Delimiter);
        }
    }
    for comment in doc.comments {
        let range = comment.range;
        let start = position(range.start);
        spans.push(MarkdownSpan {
            start,
            length: position(range.end) - start,
            style: Style::Comment,
        });
    }
    spans
}

/// The `[ ]` of a task marker. After extra tabs, pulldown-cmark's range also
/// covers the whitespace before it.
pub(crate) fn task_marker(source: &str, range: Range<usize>) -> Range<usize> {
    let indent = source[range.clone()].find('[').unwrap_or(0);
    range.start + indent..range.end
}

/// Tables for the table viewer, plus notices when limits cut them short.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct MarkdownTables {
    pub tables: Vec<Vec<Vec<String>>>,
    /// Original UTF-16 source ranges, in the same order as the displayed tables.
    pub ranges: Vec<MarkdownRange>,
    pub notices: Vec<String>,
}

/// Half-open UTF-16 range in the original Markdown source.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MarkdownRange {
    pub start: u64,
    pub end: u64,
}

/// Tables kept per document.
const MAX_TABLES: usize = 100;
/// Cells kept per table. Rows are padded to the header width, so a wide
/// header followed by many short rows multiplies a small file into many cells.
const MAX_TABLE_CELLS: usize = 10_000;
/// Cells read across the document before giving up, kept or not.
const MAX_CELL_EVENTS: usize = 200_000;
/// Bytes kept per cell; longer text ends with an ellipsis.
const MAX_CELL_BYTES: usize = 4_096;

/// Append `text` within `MAX_CELL_BYTES`, ending a clipped cell with an
/// ellipsis inside the limit. Returns whether anything was cut.
fn push_bounded(cell: &mut String, text: &str) -> bool {
    const MORE: char = '…';
    if cell.len() + text.len() <= MAX_CELL_BYTES {
        cell.push_str(text);
        return false;
    }
    let mut end = MAX_CELL_BYTES.saturating_sub(cell.len() + MORE.len_utf8());
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    cell.push_str(&text[..end]);
    // An earlier fragment may already fill the room for the ellipsis.
    while cell.len() + MORE.len_utf8() > MAX_CELL_BYTES {
        cell.pop();
    }
    cell.push(MORE);
    true
}

/// Columns declared if `line`, or what follows any of its blockquote or list
/// markers, is a table delimiter row. Tables inside blockquotes and list
/// items are padded like any other, so their markers must not hide them.
/// Takes the widest reading, since over-counting is the safe direction.
fn delimiter_width(line: &str) -> Option<usize> {
    let mut rest = line;
    let mut widest = None;
    loop {
        rest = rest.trim();
        if rest.contains('-') && rest.chars().all(|c| "|:- \t".contains(c)) {
            let columns = rest.split('|').filter(|cell| cell.contains('-')).count();
            widest = widest.max(Some(columns));
        }
        rest = if let Some(inner) = rest.strip_prefix('>') {
            inner
        } else if let Some(inner) = list_item(rest) {
            inner
        } else {
            return widest;
        };
    }
}

/// The content after a bullet (`-`, `+`, `*`) or ordered (`1.`, `1)`) list
/// marker, which must be followed by whitespace.
fn list_item(line: &str) -> Option<&str> {
    let digits = line.bytes().take_while(u8::is_ascii_digit).count();
    let marker = match line.as_bytes().get(digits) {
        Some(b'.' | b')') if (1..=9).contains(&digits) => digits + 1,
        Some(b'-' | b'+' | b'*') if digits == 0 => 1,
        _ => return None,
    };
    let inner = &line[marker..];
    inner.starts_with([' ', '\t']).then_some(inner)
}

/// pulldown-cmark pads every table row to its header width while building its
/// first-pass tree, before any event reaches us. Estimate that padding from
/// the source (the widest delimiter row times following non-blank lines, which
/// over-counts safely) and return the length of the prefix that stays within
/// the read limit, so a wide header over many short rows never reaches it.
pub(crate) fn table_budget_prefix(source: &str) -> usize {
    let mut cells = 0usize;
    let mut width = 0usize;
    let mut offset = 0;
    let mut previous = "";
    for line in source.split_inclusive(['\r', '\n']) {
        let trimmed = line.trim();
        if line == "\n" && previous.ends_with('\r') {
            // The second half of a CRLF is not a blank line.
        } else if line.trim_matches([' ', '\t', '\r', '\n']).is_empty() {
            width = 0;
        } else if let Some(columns) = delimiter_width(trimmed) {
            // A body row can look like a narrower delimiter.
            width = width.max(columns);
            cells = cells.saturating_add(width);
        } else {
            cells = cells.saturating_add(width);
        }
        if cells > MAX_CELL_EVENTS {
            return offset;
        }
        offset += line.len();
        previous = line;
    }
    source.len()
}

/// Return disjoint exclusions for all candidate markers in a single pass.
/// Include the unread tail so shortcuts stay disabled beyond the parser budget.
#[uniffi::export]
pub fn table_and_html_ranges(source: &str) -> Vec<MarkdownRange> {
    let doc = crate::comments::Markdown::new(source);
    let text = doc.text.as_ref();
    let readable = table_budget_prefix(text);
    let options = Options::ENABLE_TABLES | Options::ENABLE_YAML_STYLE_METADATA_BLOCKS;
    let mut ranges = Vec::new();
    let mut previous = 0;
    let mut position = 0;
    let mut push = |range: Range<usize>| {
        if range.end <= previous {
            return;
        }
        let start = range.start.max(previous);
        let offset = position + source[previous..start].encode_utf16().count() as u64;
        position = offset + source[start..range.end].encode_utf16().count() as u64;
        previous = range.end;
        ranges.push(MarkdownRange {
            start: offset,
            end: position,
        });
    };
    for (event, range) in Parser::new_ext(&text[..readable], options).into_offset_iter() {
        if matches!(event, Event::Start(Tag::Table(_) | Tag::HtmlBlock)) {
            push(doc.original(range));
        }
    }
    if readable < text.len() {
        push(doc.offset(readable, false)..source.len());
    }
    ranges
}

/// Extract text cells for the table viewer, ignoring fenced examples.
/// Shared folders can deliver hostile Markdown, so tables, cells per table,
/// total cells read and cell length are all capped; a notice reports each cut.
#[uniffi::export]
pub fn markdown_tables(source: &str) -> MarkdownTables {
    read_tables(source, None).0
}

fn read_tables(source: &str, target: Option<usize>) -> (MarkdownTables, Option<Range<usize>>) {
    let original = source;
    let doc = crate::comments::Markdown::new(source);
    let source = doc.text.as_ref();
    let mut table_range = 0..0;
    let mut previous = 0;
    let mut position = 0;
    let mut selected = None;
    let mut depth = 0;
    let options = Options::ENABLE_TABLES | Options::ENABLE_YAML_STYLE_METADATA_BLOCKS;
    let mut result = MarkdownTables::default();
    let readable = table_budget_prefix(source);
    let mut stopped = readable < source.len();
    let mut rows: Vec<Vec<String>> = Vec::new();
    let mut row = Vec::new();
    let mut cell: Option<String> = None;
    let mut cells = 0;
    let mut events = 0;
    let mut truncated = false;
    let mut clipped = false;
    let mut cell_clipped = false;
    let mut skipped = 0;
    let mut finish = |rows: Vec<Vec<String>>,
                      truncated: bool,
                      result: &mut MarkdownTables,
                      range: Range<usize>| {
        if result.tables.len() >= MAX_TABLES {
            skipped += 1;
            return;
        }
        if rows.is_empty() {
            // Only a header wider than the cell limit leaves nothing to show.
            result.notices.push(format!(
                "A table with more than {MAX_TABLE_CELLS} header cells is not shown."
            ));
            return;
        }
        if truncated {
            result.notices.push(format!(
                "Table {} shows its first {} rows ({MAX_TABLE_CELLS} cell limit).",
                result.tables.len() + 1,
                rows.len()
            ));
        }
        // Tables are disjoint and emitted in document order. Convert each byte once.
        let start = position + original[previous..range.start].encode_utf16().count() as u64;
        position = start + original[range.clone()].encode_utf16().count() as u64;
        previous = range.end;
        result.ranges.push(MarkdownRange {
            start,
            end: position,
        });
        result.tables.push(rows);
    };
    for (event, range) in Parser::new_ext(&source[..readable], options).into_offset_iter() {
        match &event {
            Event::Start(_) => depth += 1,
            Event::End(_) => depth -= 1,
            _ => {}
        }
        match event {
            Event::Start(Tag::Table(_)) => {
                table_range = doc.original(range.clone());
                if target == Some(result.tables.len()) && depth == 1 && !doc.touches_gap(&range) {
                    selected = Some(doc.original(range));
                }
                cells = 0;
                truncated = false;
            }
            Event::Start(Tag::TableCell) => {
                events += 1;
                if events > MAX_CELL_EVENTS {
                    stopped = true;
                    break;
                }
                cell = Some(String::new());
                cell_clipped = false;
            }
            Event::Text(text) | Event::Code(text) => {
                if !cell_clipped && let Some(value) = cell.as_mut() {
                    cell_clipped = push_bounded(value, &text);
                    clipped |= cell_clipped;
                }
            }
            Event::End(TagEnd::TableCell) => row.push(cell.take().unwrap_or_default()),
            Event::End(TagEnd::TableHead | TagEnd::TableRow) => {
                let row = std::mem::take(&mut row);
                if truncated || cells + row.len() > MAX_TABLE_CELLS {
                    truncated = true;
                } else {
                    cells += row.len();
                    rows.push(row);
                }
            }
            Event::End(TagEnd::Table) => finish(
                std::mem::take(&mut rows),
                truncated,
                &mut result,
                table_range.clone(),
            ),
            _ => {}
        }
    }
    // Keep what was read of a table cut off by the read limit.
    if !rows.is_empty() {
        finish(
            std::mem::take(&mut rows),
            truncated,
            &mut result,
            table_range.clone(),
        );
    }
    if skipped > 0 {
        result.notices.push(format!(
            "Showing the first {MAX_TABLES} tables; {skipped} more not shown."
        ));
    }
    if clipped {
        result.notices.push(format!(
            "Some cells are shortened to {MAX_CELL_BYTES} bytes."
        ));
    }
    if stopped {
        result.notices.push(format!(
            "Stopped reading tables after about {MAX_CELL_EVENTS} cells."
        ));
    }
    (result, selected)
}

/// Raw Markdown and the exact native editor range, excluding cell padding.
#[derive(Debug, uniffi::Record)]
pub struct TableCellSource {
    pub text: String,
    pub start: u64,
    pub length: u64,
}

// Require explicit outer pipes and reject ambiguous backslash runs. The
// viewer may pad short rows or discard extra cells. Neither is safe to edit.
fn cell_ranges(line: &str, width: usize) -> Option<Vec<Range<usize>>> {
    let line = line.trim_end_matches([' ', '\t']);
    if !line.starts_with('|') {
        return None;
    }
    let mut start = 1;
    let mut cells = Vec::new();
    for (i, _) in line.match_indices('|').skip(1) {
        if line[..i].ends_with("\\\\") {
            return None;
        }
        if !line[..i].ends_with('\\') {
            let raw = &line[start..i];
            if cells.len() >= width
                || raw.len() > MAX_CELL_BYTES
                || raw.matches("[[").count() != raw.matches("]]").count()
            {
                return None;
            }
            cells.push(start..i);
            start = i + 1;
        }
    }
    (cells.len() == width && start == line.len()).then_some(cells)
}

#[derive(Clone, Copy, Debug, uniffi::Enum)]
pub enum TableAction {
    InsertBefore,
    InsertAfter,
    MoveEarlier,
    MoveLater,
    Remove,
}

// Keep the original Markdown slices, including padding. The separator is a
// physical row: it moves with columns but is never a selectable body row.
struct Grid<'a> {
    range: Range<usize>,
    lines: Vec<&'a str>,
    cells: Vec<Vec<Range<usize>>>,
}

impl<'a> Grid<'a> {
    fn parse(source: &'a str, table: usize) -> Option<Self> {
        let (view, range) = read_tables(source, Some(table));
        let range = range?;
        let grid = view.tables.get(table)?;
        let width = grid.first()?.len();
        if !view.notices.is_empty() || width == 0 {
            return None;
        }
        let lines: Vec<_> = source[range.clone()].lines().collect();
        if lines.len() != grid.len() + 1 {
            return None;
        }
        let cells = lines
            .iter()
            .map(|s| cell_ranges(s, width))
            .collect::<Option<_>>()?;
        Some(Self {
            range,
            lines,
            cells,
        })
    }
}

#[uniffi::export]
pub fn markdown_table_cell(
    source: &str,
    table: u32,
    row: u32,
    column: u32,
) -> Option<TableCellSource> {
    let grid = Grid::parse(source, table as usize)?;
    let line = (row as usize).checked_add(usize::from(row != 0))?;
    let range = grid.cells.get(line)?.get(column as usize)?.clone();
    let raw = &grid.lines[line][range.clone()];
    let text = raw.trim_matches([' ', '\t']);
    let start = grid.range.start
        + source[grid.range.clone()]
            .split_inclusive('\n')
            .take(line)
            .map(str::len)
            .sum::<usize>()
        + range.start
        + raw.len()
        - raw.trim_start_matches([' ', '\t']).len();
    Some(TableCellSource {
        text: text.to_owned(),
        start: source[..start].encode_utf16().count() as u64,
        length: text.encode_utf16().count() as u64,
    })
}

fn rearrange<T>(items: &mut Vec<T>, index: usize, action: TableAction, blank: T) -> Option<()> {
    items.get(index)?;
    match action {
        TableAction::InsertBefore => items.insert(index, blank),
        TableAction::InsertAfter => items.insert(index + 1, blank),
        TableAction::MoveEarlier if index > 0 => items.swap(index, index - 1),
        TableAction::MoveLater if index + 1 < items.len() => items.swap(index, index + 1),
        TableAction::Remove if items.len() > 1 => {
            items.remove(index);
        }
        _ => return None,
    }
    Some(())
}

/// One native replacement for the selected table. No other note bytes change.
#[uniffi::export]
pub fn markdown_table_change(
    source: &str,
    table: u32,
    by_column: bool,
    index: u32,
    action: TableAction,
) -> Option<TableCellSource> {
    let table = table as usize;
    let grid = Grid::parse(source, table)?;
    let index = index as usize;
    let original = &source[grid.range.clone()];
    let newline = if original.contains("\r\n") {
        "\r\n"
    } else {
        "\n"
    };
    if original
        .split_inclusive('\n')
        .any(|l| l.ends_with('\n') && !l.ends_with(newline))
    {
        return None;
    }
    let width = grid.cells[0].len();
    let mut lines = Vec::new();
    if by_column {
        for (i, (line, ranges)) in grid.lines.iter().zip(&grid.cells).enumerate() {
            let mut cells: Vec<_> = ranges.iter().map(|r| &line[r.clone()]).collect();
            let suffix = &line[ranges.last()?.end..];
            rearrange(
                &mut cells,
                index,
                action,
                if i == 1 { " --- " } else { " " },
            )?;
            lines.push(format!("|{}{suffix}", cells.join("|")));
        }
    } else {
        let mut body = grid.lines[2..].to_vec();
        let blank = format!("|{}", " |".repeat(width));
        if index == 0 && matches!(action, TableAction::InsertAfter) {
            body.insert(0, &blank);
        } else {
            rearrange(&mut body, index.checked_sub(1)?, action, blank.as_str())?;
        }
        lines.extend(grid.lines[..2].iter().chain(&body).map(|s| s.to_string()));
    }
    let mut text = lines.join(newline);
    if original.ends_with('\n') {
        text.push_str(newline);
    }
    if text == original {
        return None;
    }
    let mut candidate = source.to_owned();
    candidate.replace_range(grid.range.clone(), &text);
    let next = Grid::parse(&candidate, table)?;
    if next.range != (grid.range.start..grid.range.start + text.len())
        || next.lines.len() != lines.len()
    {
        return None;
    }
    Some(TableCellSource {
        start: source[..grid.range.start].encode_utf16().count() as u64,
        length: original.encode_utf16().count() as u64,
        text,
    })
}

#[uniffi::export]
pub fn valid_table_cell(text: &str) -> bool {
    text.len() <= MAX_CELL_BYTES
        && !text.contains(['\r', '\n', '\0'])
        && !text.contains("%%")
        && !text.ends_with('\\')
        && cell_ranges(&format!("|{text}|"), 1).is_some()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn delimiter_rows_are_found_inside_containers() {
        for line in [
            "|-|-|-|",
            "> |-|-|-|",
            ">|-|-|-|",
            "> > |:-|-:|-|",
            "- |-|-|-|",
            "  |-|-|-|",
            "1. |-|-|-|",
            "12) |-|-|-|",
            "> - |-|-|-|",
            "- > |-|-|-|",
            "* > 3. |-|-|-|",
        ] {
            // At least the three columns; a leading `-` marker may add one.
            assert!(
                delimiter_width(line.trim()).is_some_and(|w| w >= 3),
                "{line:?}"
            );
        }
        for line in ["> text", "- item", "1.|-|", "-|x|", "| a | b |", ">"] {
            assert_eq!(delimiter_width(line.trim()), None, "{line:?}");
        }
        // The unstripped reading is wider, and over-counting is safe.
        assert_eq!(delimiter_width("- | - | -"), Some(3));
    }

    /// Quoted and listed tables are padded by pulldown-cmark too, so a flood
    /// of them is cut before parsing, like an unquoted one.
    #[test]
    fn nested_table_floods_are_budgeted() {
        for (first, rest) in [("> ", "> "), (">", ">"), ("> - ", ">   "), ("- > ", "  > ")] {
            let mut source = String::new();
            while source.len() < 200_000 {
                source.push_str(&format!("{first}{}|\n", "|h".repeat(500)));
                source.push_str(&format!("{rest}{}|\n", "|-".repeat(500)));
                for _ in 0..520 {
                    source.push_str(&format!("{rest}x\n"));
                }
                source.push('\n');
            }
            assert!(table_budget_prefix(&source) < source.len(), "{first:?}");
        }
    }
}

# Phase 9B · Structured editing on Apple platforms

## Tables

Open **Tables** and choose a cell. Apply replaces only its Markdown, leaving the surrounding padding in place. Escape a pipe as `\|` even inside a wikilink. Clear the field to empty the cell. To change the structure instead, use the **Row** or **Column** menu before changing the field. Confirm removal of a whole row or column.

Columns carry their alignment markers when moved. The header stays at the top. Insert below it to add the first body row. Use Source to remove the last body row or column. A structure change replaces one table using its original cell slices. Both kinds of edit use native undo. If the note changes while the sheet is open, copy any pending text, reopen Tables and retry against the new version.

Editing requires a complete preview and a rectangular top-level table with outer pipes on every line. Quoted or nested tables, ambiguous escapes, clipped cells, hidden comments and uneven rows can still be inspected. Use Source for those edits and for structural changes with mixed line endings. The grid is separate from Reading view and Bases.

## Properties and templates

Properties accepts flat block lists such as the following example. Enter the items separated by commas. Tags can include nested paths. Local date-times use a 24-hour clock with optional seconds.

```yaml
---
tags:
  - trail/day
  - hike  # trip
when: 2026-01-02T09:30
---
```

Changing a field keeps the order, comments and raw spelling of untouched rows. Surviving block items keep their spelling and comments when moved. Removing a commented item requires Source. Use Source for nested mappings, multiline scalars, complex quoting or list values containing commas. Unsupported headers stop the form or merge before an edit.

**Insert template** expands the existing template variables. With a frontmatter header, it appends missing properties in template order and inserts the body at the selection. Existing keys win, ignoring case, including the entire tags list. A caret inside the header inserts the body just below it. A selection spanning header text is refused. A plain template still replaces the selection directly.

## Comparison with Obsidian

A disposable desktop vault used a synthetic note in Obsidian Reading view. The comparison used the rendered elements and the Cairn parser and attributed text tests, without enabling plugins or trusting diagrams. It checks content and formatting semantics, not pixel layout.

| Example | Obsidian | Cairn |
| --- | --- | --- |
| Parent bullet and four-space child `- [x] ==**Camp**==` | Nested checked task with strong text inside a highlight | Indented checked marker and highlighted bold text in Reading. Use Formatted for interactive tasks. |
| `> [!tip]+ **Weather**` with a quoted body | Expanded collapsible tip | Expanded disclosure with a styled title. Nested quotes in a callout show source. |
| `$\pi r^2 \approx 3$` and `$\binom{n}{k}$` | Both loaded as math | Unicode π r² ≈ 3 and literal binomial source with dollar signs |
| Mermaid LR with a walk arrow from Camp to Lake | Trust prompt left in place | Native labeled arrow. Unsupported syntax such as click actions shows the fenced source. No scripts run. |
| Escaped alias and pipe | Table displayed Base and A\|B. Replacing the escaped pipe cell with New in the source editor changed only those four bytes of input. | Raw escaped markup is editable. Tests compare the entire buffer before and after cell edits, undo and column moves. |
| Block tags and local date-time | Two property rows | Typed fields with comment-preserving block edits |

Mixed code or math and highlights on one line can retain literal delimiters. The native diagram view shows at most 100 connections and does not implement Mermaid layout. Check physical keyboards, touch menus and accessibility on real devices before release.

See the [Rust table tests](../tests/markdown.rs), [native edit tests](../tests/apple/MarkdownTests.swift) and [reading examples](../tests/apple/ReadingFenceTests.swift).

# Phase 9A · Long notes

See [Editing and navigation](../README.md#editing-and-navigation) for controls and the [compatibility audit](obsidian-parity.md) for the pre-change baseline.

## Source and navigation

- Literal find works on the unsaved Markdown buffer. Replacements require the same source bytes and a committed selection. Find waits for input method composition to finish. Replace All makes one native edit from the first through the last match. This includes text inside folds and comments.
- The outline uses the parser’s UTF-16 offsets for top-level ATX and setext headings and multiline list items. Duplicate labels have independent outline positions. Links to a duplicated heading use its first occurrence. Folds are local text attributes. A selection reveals the enclosing folds. Source changes, including incoming edits, invalidate folds. Neither folds nor the return position are saved in the vault.
- Footnote navigation supports named and numbered Markdown definitions. Repeated references share a definition. The note menu returns to the last reference followed in Formatted mode. Inline footnotes and footnote renumbering remain outside this release.
- Paired unescaped percent markers in ordinary Markdown text delimit comments. Code and YAML markers stay literal. Unpaired markers stay visible. Reading preserves line breaks. Formatted mode can leave vertical space for hidden lines.

## Comment boundaries and edits

The [comment parser](../src/comments.rs) protects HTML tags, HTML comments and raw bodies such as scripts during marker detection. Markdown parsing still recognizes inline code and fenced blocks. Reading, styling, links, tasks and the outline parse the same visible text with the original line breaks. A map translates positions on either side of a removed comment back to the original bytes before conversion to UTF-16. Rename skips destinations interrupted by comments. A comment in the link label leaves an intact destination eligible for rename.

Comments are a display convention. They remain in saved files, history and sync. Use Source to inspect ambiguous or malformed markup.

## Compatibility check

A disposable Obsidian 1.13.7 profile indexed a synthetic note containing inline and multiline comments, a backslash escape and a code span. Its local metadata cache contained link and tag records from both kinds of comments, an escaped example’s tag and no tag record for the code span. The note bytes stayed unchanged. This is an observation about the cache, not proof of what every Obsidian view displays.

Cairn deliberately omits commented links, tags and task markers from derived lists and leaves commented destinations alone during rename. Removing comment markers can therefore reveal a stale link. Plain text search still sees the source. The [parser fixtures](../tests/structure.rs) cover code, YAML, escapes, Unicode offsets and nested sections.

## Performance sample

A temporary Mac Debug test run on 29 December 2026 used native text storage and repeated a 248-byte section with one heading and one match. Times are milliseconds. Peak memory is the running test process high-water mark in MiB. The edit includes synchronous formatting. The sample excludes keyboard delivery and screen drawing.

| Bytes | Insert and format | Find | Build outline | Fold first section | Peak MiB |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 2,480 | 0.33 | 0.05 | 0.43 | 0.45 | 110.7 |
| 992,000 | 85.54 | 9.33 | 38.80 | 116.11 | 118.5 |

These single-run measurements preceded the optimization to reuse parsed spans when folding. They are reference points for future measurements. Physical keyboard, input method and touch behavior on real iPhones and iPads still need hands-on verification.

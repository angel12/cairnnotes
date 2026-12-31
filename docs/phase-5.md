# Phase 5 · Broader compatibility

Open the note menu, Vault options or the command palette while editing. Reading view includes the current draft. Graph and Bases use the saved vault index. Refresh after editing files outside Cairn. Work on a backed-up copy when testing.

## Graph

Open **Graph** (⌃⌘G). Choose All notes or Local, then set local depth from one to four links. Type a search such as `tag:trips -path:Archive`. The current note stays in a local graph even when it misses the filter. Use Options to hide isolated notes or select a list with full paths. Pinch or use the magnifiers to zoom, scroll to pan and tap a point to open its note.

Cairn uses resolved Markdown links and embeds in either direction, including links from Markdown boxes on handwritten notes. Drawings appear in indigo. Duplicate links collapse. Self-links, other attachments, unresolved destinations and ambiguous targets have no graph edge. At most 400 notes appear at once, prioritized by connection count globally or distance locally. The footer shows the match count. Link counts in the list include filtered neighbors outside the displayed slice. No tag vertices, custom color groups or time animation.

## Canvas and Bases

Open **Canvas and Bases** (⌃⌘B). Select a file, or choose a format and enter a vault-relative name such as `Plans/Trail`. Creation never replaces an existing file.

**Canvas.** Drag the background to pan and a card to reposition it. Use the magnifiers and Fit to change scale. Tap a card or choose it from Cards to edit content or dimensions, connect to a second card, or remove outgoing connections. File and link cards require a path or URL. Apply changes in memory, then Save on the canvas. Applying an unchanged card keeps the original file bytes. Discard removes the current checkpoint and closes the board. A competing save offers a separate copy. Applied edits are checkpointed locally. Reopen the board to review the draft before saving. Use Save as copy if the original changed or disappeared.

Cairn accepts text, file, link and group cards with integer coordinates. It displays file paths and URLs as text. It draws straight connections with labels and destination arrows. File previews, group backgrounds, source arrowheads, edge colors and custom shapes are outside this subset. Saving can change JSON formatting and key order. Unknown fields and numeric values survive edits. Duplicate identifiers, unsupported node types, missing endpoints and out-of-range dimensions prevent editing. Limits include 16 MiB, 2,000 cards and 5,000 connections. Renaming a note does not rewrite Canvas references.

**Bases.** Cairn opens the first supported table. Choose another view, tap a column header to sort and use the column picker to restrict the text filter. Tap a row to open the note. New files start with a table of names and folders. Existing definitions are read-only. Sorting and filtering in the UI last until you close or switch the table. Edit YAML in Obsidian to persist a custom view. Use **Close and refresh vault** to pick up external changes, then reopen the table.

```yaml
filters:
  and:
    - file.inFolder("Plans")
    - file.hasTag("trail")
formulas:
  total: count * price
views:
  - type: table
    name: Orders
    order: [file.name, count, formula.total]
    sort:
      - property: count
        direction: DESC
```

Rows come from readable Markdown notes. Supported fields include flat YAML properties, `file.name`, `file.path`, `file.ext`, `file.folder`, `file.tags` and `formula.name`. Folder filters ignore case, accept a trailing slash and include subfolders. An empty folder means the vault root. Tag filters match nested tags and ignore case. The tags column displays the # prefix. Views support order, multi-column sort, limits and filters. Missing sort directions default to ascending. A zero limit leaves the result uncapped within the safety limits. Expressions support comparisons, boolean operators, arithmetic, string concatenation, `if`, `file.inFolder`, `file.hasTag`, `.contains`, `.lower()` and `.upper()`. Whole numbers and equivalent decimal results compare equally. The if function evaluates only the chosen branch. No plugin execution, grouped views, cards, maps, date arithmetic or inline property editing. Unknown settings produce notices. An unsupported filter or expression can prevent a table from loading. Limits include 256 KiB definitions, 64 KiB property blocks, 64 columns, 20,000 matching rows, 500,000 cells and 16 MiB of row data. Cairn compiles each expression once per query and limits work across the whole table, including intermediate results.

## Reading view

Use **Reading view** for a separate, read-only view. Tap an ATX heading to fold its section. A block beginning with `> [!tip]- Title` starts collapsed. Use `+` to start expanded. Expand a standalone `![[Note]]`, heading embed or single-line block reference to read the target in place. A section in the same note can be embedded. Repeating the same note and section within a chain or exceeding four nested embeds stops expansion with a notice.

Inline math delimiters must touch the expression, and a closing dollar sign cannot be followed by a digit. This keeps prices like “$5 and $10” intact. Inline dollar math and double-dollar blocks use native text for numeric scripts, common symbols, simple roots and fractions. Mermaid fences support basic `graph` and `flowchart` arrows in LR, TD or TB directions with optional square-bracket labels. Each connection appears as a pair of boxes. Unsupported diagrams remain code. This is a subset of TeX and Mermaid. Reading view shows standalone vault images and offers a choice of paths for ambiguous note links. Use Formatted mode for inline image previews, complex lists and tables. Reading view never executes HTML, scripts or remote content.

## Personal workspace

**Bookmarks and workspaces** (⌃⌘L) saves note paths, searches, and named sets of tabs, reference note, selection and search text. Missing notes are skipped when loading a layout. Bookmarks and layouts follow notes renamed in Cairn or by private sync from another device, but not notes renamed in Finder. These preferences stay on this device, separate from Obsidian settings. In **Vault options → Settings**, choose System, Light or Dark and assign different Control-Command letters to the three new workspace shortcuts. Theme and shortcuts apply across vaults.

Search supports uppercase `OR` between groups of terms, `links:Camp` for outgoing targets, `linkedby:Welcome` for incoming sources and `is:orphan` for notes with no indexed incoming or outgoing links. Quoted "OR" or a standalone OR searches for the word. Empty groups beside OR are ignored. Link filters match parts of resolved paths. No nested boolean expressions or regular expressions.

## Comparison and checks

| Area | Automated comparison | Remaining check |
| --- | --- | --- |
| Graph | Rust tests cover reachability, duplicates, deterministic layout and a 10,000-note input. Apple tests check resolved links and saved edits. | Compare visual grouping and navigation on large real vaults. |
| Canvas | Tests create a card, reject a competing save, preserve raw metadata and remove incident edges. | Compare visual positions and styling in Obsidian. |
| Bases | Tests create and read a table without modifying it, sort numeric values and reject unsupported filters and recursive formulas. | Compare complex property types and formula semantics. |
| Reading | Tests verify heading boundaries, literal fences, callout state, embeds, math and diagrams. | Verify typography, accessibility and gestures on physical devices. |
| Workspace | Tests check vault scoping, layout persistence, missing files and compound queries. | Check custom shortcuts with external keyboards. |

Run `scripts/prepare.sh`, `scripts/check.sh` and `scripts/roundtrip.sh <simulator-UDID>`. On a Mac with Obsidian installed, pass the resulting Vault directory to `python3 scripts/obsidian.py <Vault> --parity`. It uses an isolated profile, verifies the synthetic Canvas and Base output, adds a fixed reading fixture, checks metadata indexing and compares file bytes. This checks preservation and indexing only. It does not establish identical rendering or complete feature parity.

The comparison run used Obsidian 1.13.7 on macOS. Its metadata cache contained all three new file keys and the reading fixture heading. All 11 content files remained byte-for-byte identical. The Apple suites passed 47 tests on macOS and 48 each on iPhone and iPad simulators. Physical-device checks remain open.

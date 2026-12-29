# Obsidian compatibility audit

29 December 2026 · Cairn `c5d2eec` · macOS, iPhone and iPad · Obsidian desktop 1.13.7

This audit records the baseline before [Phase 9A](phase-9a.md). The tables below describe that revision.

**Recommendation.** Start with long Markdown notes. Give people a way to find text, jump to a heading and collapse sections while editing. Then make changing one table cell as safe as editing one line of prose. Both improvements should operate on the existing source buffer so they also work with undo, autosave and sync.

Cairn can already open a folder, edit local Markdown, follow links, recover drafts and sync through its own server. A person who needs editable Bases, rich PDF navigation, an Obsidian plugin runtime or identical Obsidian settings across devices still has reasons to keep Obsidian available. For a switch, try a backed-up copy and review the vault report. Keep a single sync writer per folder.

## Scope and evidence

The reference is the [official core plugin inventory](https://obsidian.md/help/plugins) and linked help pages consulted on the audit date. Help is a rolling reference. Only the desktop checks below used the installed version. An Obsidian feature listed in Help was not necessarily present or enabled in that build. Community plugins are outside the first-release target. No compatibility with their APIs, hosting or sync protocol is implied.

| Evidence | What it establishes | Limit |
| --- | --- | --- |
| Fresh core run | `cargo test --locked -p cairn --lib --tests` passed 113 tests with no failures or skips | Rust core only. See [links](../tests/links.rs), [Markdown](../tests/markdown.rs), [tasks](../tests/tasks.rs) and [Canvas](../tests/canvas.rs). |
| Fresh Obsidian comparison | Reused a synthetic Mac and iPhone round-trip output. [The comparison](../scripts/obsidian.py) passed with eight files and again with 18 using `--daily --parity`. It checked indexing signals and compared every fixture content file byte for byte after Obsidian exited. | One-way reopen in a disposable profile. Does not prove visual parity, correct formulas, or a reverse edit and save. |
| Prior Apple validation | [Phase 8E](phase-8e.md) recorded 249 tests per platform per paired run, zero failures, one dictation skip per simulator, and fresh viewer recovery in both directions. | Existing evidence from `ffc3e3a`. No new physical-device or production sync result. |
| Inspection | Compared the app UI, Rust parsers, test cases and documentation. The probes below used synthetic strings. | A gap means no equivalent was identified in this revision. OS-provided actions can vary. No exhaustive gesture, accessibility, plugin or theme test. |

To repeat the desktop comparison, prepare the Apple build per the [README](../README.md), run `scripts/roundtrip.sh <simulator-UDID>`, then run `python3 scripts/obsidian.py build/roundtrip.<id>/Vault --daily --parity` with the resulting fixture path. Keep disposable credentials and logs out of Git. The comparison script expects synthetic samples.

## Core plugin inventory

Each row assesses the named everyday workflow. **Working** means a direct path exists for that task. **Partial** means a material part of the task is missing. **Gap** means no corresponding workflow was found. **Separate** identifies a different service or an intentional product boundary. Of 29 entries, 4 are working at this scope, 13 partial, 9 gaps and 3 separate. A single missing workflow can prevent a switch regardless of these counts.

| Obsidian workflow | Status | Cairn today and remaining difference | Evidence |
| --- | --- | --- | --- |
| [Audio recorder](https://obsidian.md/help/plugins/audio-recorder) | Working | Record while typing, insert and play M4A. Clips stop after 30 minutes or on backgrounding. Broader audio playback is separate. | [Recording and playback](../apps/apple/NoteMedia.swift) |
| [Backlinks](https://obsidian.md/help/plugins/backlinks) | Partial | Open incoming notes. Missing contextual snippets and unlinked mentions. | [Links menu](../apps/apple/Cairn.swift) |
| [Bases](https://obsidian.md/help/bases) | Partial | Create a starter table, open supported table views, sort and filter. No editing existing definitions or cells. | [Browser](../apps/apple/BaseBrowser.swift), [engine](../src/bases.rs) |
| [Bookmarks](https://obsidian.md/help/plugins/bookmarks) | Partial | Save notes and searches. Missing grouped bookmarks and precise heading or block destinations. | [Layouts](../apps/apple/Layouts.swift) |
| [Canvas](https://obsidian.md/help/plugins/canvas) | Partial | Create, connect, move and checkpoint supported cards. File and URL cards show text. Rendering and rename coverage are limited. | [Editor](../apps/apple/CanvasEditor.swift), [format](../src/canvas.rs) |
| [Command palette](https://obsidian.md/help/plugins/command-palette) | Working | Filter and run built-in actions by keyboard. Fixed command set and limited shortcut remapping. | [Commands](../apps/apple/Commands.swift) |
| [Daily notes](https://obsidian.md/help/plugins/daily-notes) | Working | Open or create today’s note with a configured folder and template. Fixed date filename. | [Capture](../apps/apple/Capture.swift), [daily trial](phase-3.md) |
| [File explorer](https://obsidian.md/help/plugins/file-explorer) | Partial | Folder tree, nested creation, note moves, Trash and restore. No equivalent general bulk asset and folder management workflow. | [Workspace](../apps/apple/Workspace.swift), [disk](../apps/apple/VaultDisk.swift) |
| [File recovery](https://obsidian.md/help/plugins/file-recovery) | Partial | Drafts, local Markdown editor versions and Canvas checkpoints. Editor history excludes changes such as sync installs. | [History](../apps/apple/NoteHistory.swift), [draft tests](../tests/apple/DraftSafetyTests.swift) |
| [Footnotes view](https://obsidian.md/help/plugins/footnotes) | Gap | No footnote list, reference jump or return navigation. | [Reader](../apps/apple/Reading.swift) |
| [Graph view](https://obsidian.md/help/plugins/graph) | Partial | Local and global graph, filters, depth and zoom. At most 400 nodes, no tag nodes, color groups or time animation. | [Graph](../apps/apple/Graph.swift), [limits](phase-5.md#graph) |
| [Note composer](https://obsidian.md/help/plugins/note-composer) | Gap | No coordinated split, extract or merge that maintains links across files. | [Commands](../apps/apple/Commands.swift) |
| [Outgoing links](https://obsidian.md/help/plugins/outgoing-links) | Partial | List and follow detected destinations. Missing mention suggestions and create-on-missing flow. | [Navigation](../apps/apple/Cairn.swift) |
| [Outline](https://obsidian.md/help/plugins/outline) | Gap | Reading headings can fold. No navigable tree of the active draft or heading rearrangement. | [Reader](../apps/apple/Reading.swift), [panes](../apps/apple/Panes.swift) |
| [Page preview](https://obsidian.md/help/plugins/page-preview) | Gap | A reference pane and embeds exist. No contextual preview on hover or touch hold. | [Panes](../apps/apple/Panes.swift) |
| [Properties view](https://obsidian.md/help/plugins/properties) | Partial | Edit simple fields for one note. No vault-wide type registry or property manager. | [Properties](../apps/apple/Properties.swift) |
| [Publish](https://obsidian.md/help/publish) | Separate | No public note hosting workflow. The server dashboard administers sync. | [Server](server-admin.md) |
| [Quick switcher](https://obsidian.md/help/plugins/quick-switcher) | Partial | Keyboard path and title search with ranked results. No frontmatter alias matching or creation from an unmatched query. | [Switcher](../apps/apple/QuickSwitcher.swift) |
| [Random note](https://obsidian.md/help/plugins/random-note) | Gap | No random-note command. | [Commands](../apps/apple/Commands.swift) |
| [Search](https://obsidian.md/help/plugins/search) | Partial | Saved-note search with filters. No equivalent full query language, result context or embedded query blocks. | [Index](../apps/apple/VaultIndex.swift) |
| [Slash commands](https://obsidian.md/help/plugins/slash-commands) | Gap | Commands are available through the palette, with no inline slash menu. | [Commands](../apps/apple/Commands.swift) |
| [Slides](https://obsidian.md/help/plugins/slides) | Gap | No presentation mode for Markdown sections. | [Reader](../apps/apple/Reading.swift) |
| [Sync](https://obsidian.md/help/sync) | Separate | Cairn has encrypted private sync, sharing, conflict recovery and opt-in coediting. Obsidian Sync accounts and remote vaults are incompatible. | [Sync](phase-7.md), [recovery](phase-8e.md) |
| [Tags view](https://obsidian.md/help/plugins/tags) | Gap | Inline and frontmatter tag filtering exists. No dedicated nested browser with counts and navigation. | [Index](../apps/apple/VaultIndex.swift), [sidebar](../apps/apple/Workspace.swift) |
| [Templates](https://obsidian.md/help/plugins/templates) | Partial | Create from a template or insert one. Basic title, date and time expansion. No custom date formatting or frontmatter merging on insertion. | [Guide](../README.md#local-workflows), [tests](../tests/apple/TemplateSyncTests.swift) |
| [Unique note creator](https://obsidian.md/help/plugins/unique-note) | Gap | No configurable time-based unique note command. | [Commands](../apps/apple/Commands.swift) |
| [Web viewer](https://obsidian.md/help/plugins/web-viewer) | Separate | No embedded browser. Reading keeps remote content inactive. | [Reader](phase-5.md#reading-view) |
| [Word count](https://obsidian.md/help/plugins/word-count) | Partial | Footer reports note words. No equivalent selection and character breakdown identified. | [Footer](../apps/apple/Cairn.swift) |
| [Workspaces](https://obsidian.md/help/plugins/workspaces) | Working | Save and recall named tab sets, selected note, reference and search. Settings stay local. Arbitrary pane geometry is outside this model. | [Layouts](../apps/apple/Layouts.swift), [tests](../tests/apple/ParityTests.swift) |

## File and editing compatibility

**Preserve** describes opening and leaving data alone. **Display** describes what a person can understand inside Cairn. **Edit** describes intentional changes and what can break. A file that survives a scan can still become stale when another file moves.

| Format or feature | Preserve | Display | Edit and principal risk |
| --- | --- | --- | --- |
| [Markdown](https://obsidian.md/help/obsidian-flavored-markdown) | UTF-8 files remain ordinary text. Unreadable notes are reported. | Source, editable Formatted and separate Reading view. Formatted reveals delimiters on active lines. | Shared buffer, undo, autosave, drafts and explicit save. Verify Unicode, CRLF and unrelated bytes after every new editor operation. |
| [Headings, lists and tasks](https://obsidian.md/help/syntax) | Plain Markdown markers stay in source. | Styled spans, clickable tasks and a scoped To-dos list. Reading folds ATX sections. | Task toggles work. Missing editable section and list folding. Test continuation, indentation, numbering and nested tasks separately. |
| [Tables](https://obsidian.md/help/advanced-syntax) | Text survives opening the grid. | Separate grid with parsing limits and notices. Reading has no equivalent table layout. | Source edits only. Do not serialize a clipped grid over its source. Keep escapes, alignment, inline formatting and link labels. |
| [Comments and footnotes](https://obsidian.md/help/syntax) | Literal source remains. | No dedicated comment suppression or footnote navigation. | Commented links and tasks can enter derived lists. Check moves before committing rewrites. |
| [Callouts](https://obsidian.md/help/callouts), highlights, math and diagrams | Original markup stays editable. | Reading supports collapsible callouts, limited math and simple Mermaid flowcharts. Formatted highlights a single plain run. | Source edits. Missing nested rich callout fidelity, general TeX, complex diagrams and highlights spanning styled runs. Keep unsupported content visible as source and never execute scripts. |
| [Internal links](https://obsidian.md/help/links) and [aliases](https://obsidian.md/help/aliases) | Wiki and inline Markdown destinations retain source ranges. | Display labels, heading jumps and simple block targets. Missing alias-based discovery, link suggestions and robust duplicate heading disambiguation. | Note move preview rewrites supported resolved destinations. Reference definitions, YAML links, ambiguous paths, Canvas and plugin expressions need manual checks. |
| [Transclusion](https://obsidian.md/help/embeds) | Embed syntax remains in the file. | Expand standalone notes, headings and single-line blocks in Reading. Recursion stops on repeated targets or at depth four. | Edit the original. No general in-place embedded editor. Check multi-line blocks and relative nested media. |
| [Properties](https://obsidian.md/help/properties) | Unchanged header lines and comments are retained for supported fields. | Text, number, checkbox, date and simple lists. Search recognizes common tag lists separately. | Complex YAML requires Source. Missing common block-list editing, dedicated date-time and tags fields, typed links and vault-wide type consistency. |
| [Images and audio](https://obsidian.md/help/file-formats) | Ordinary attachments remain in their folders. | Image previews cover PNG, JPEG, GIF, HEIC, WebP and TIFF by extension. Audio detection is M4A. Actual decoding varies by OS. | Paste creates a PNG beside the note. Recording creates an M4A. Discarding the text can leave a file behind. Missing broader format coverage and configurable placement. |
| [PDF](https://obsidian.md/help/pdf), video and other files | Kept as assets. | No equivalent PDF viewer, page or selection navigation, or general video player identified. | No native annotation workflow. Drawing export to PDF is a different operation. |
| [Canvas](https://obsidian.md/help/plugins/canvas) | No-op edits preserve bytes. Unknown fields survive supported edits. | Text, link, file and group cards with integer geometry. Limits of 16 MiB, 2,000 cards and 5,000 connections. | Explicit saves can reformat JSON. Unsupported cases refuse editing. Moving a referenced note can leave a stale path. |
| [Bases](https://obsidian.md/help/bases/syntax) | Existing definitions stay read-only. | Table subset over readable Markdown, with limited fields, formulas, filters and sorting. No grouped or card views. | Create a starter definition. Interactive filters are temporary. No persistent view or cell editing. See [expression and size limits](phase-5.md#canvas-and-bases). |
| [Vault configuration](https://obsidian.md/help/data-storage) and [plugins](https://obsidian.md/help/community-plugins) | Hidden settings and plugin data are left in place and skipped by normal indexing. | Vault report flags a plugins directory, without identifying required plugins or evaluating their blocks. | Local Cairn preferences are independent. No automatic settings import, theme or JavaScript execution. Keep independent backups of hidden content. |
| Cairn-specific documents | [Handwriting](handwritten-notes.md) uses `.cairnink`. | Cairn renders ink, text, media and graph connections. | No native Obsidian editor for this format assumed. Export PDF for viewing and keep the original for editing. |

Implementation references: [styles](../apps/apple/MarkdownPresentation.swift), [parser](../src/markdown.rs), [tasks](../src/tasks.rs), [reader](../apps/apple/Reading.swift), [fragment navigation](../apps/apple/EditorActions.swift), [rename and index](../apps/apple/VaultIndex.swift), [link tests](../tests/links.rs), [property form](../apps/apple/Properties.swift), [view tests](../tests/apple/ParityTests.swift) and [integrity record](phase-8a.md).

### Reproducible parser findings

A temporary Rust probe called `note_links`, `note_tasks` and `markdown_spans` directly at the audited revision. These are Cairn parser results. Compare the same examples in both apps before deciding precise Obsidian semantics. In the table, `↵` means a newline.

| Input | Observed | Why it matters |
| --- | --- | --- |
| `%%↵[[Inside]]↵- [ ] hidden↵%%` | One link and one task. An inline commented link also produced a target. | A comment can affect navigation and task lists. Test link rewrites and search alongside visual hiding. |
| The same link and task inside a fenced code block | Zero links and tasks. | Preserve literal behavior when implementing comments. |
| `---↵related: "[[Inside]]"↵---` | Metadata span and no link target. | A property can contain a link a move preview misses. |
| `[Caption][ref]↵↵[ref]: Inside.md` | Link style, no indexed destination. | Styling cannot establish backlink or rename support. |
| `Footnote[^1]↵↵[^1]: text` | Generic link styling with no footnote target. | Test reference-to-definition and return jumps independently. |
| `==bold **word** here==` | Strong span and delimiters, no highlight span. | Retain inline styles inside a highlighted passage. |
| `> [!tip]- Example↵> [[Inside]]` | Quote and link spans, one target. | Reading callout support does not provide equivalent editor styling. |

## Interaction and platform gaps

| Workflow | Audit result | Verification needed |
| --- | --- | --- |
| [Editing modes](https://obsidian.md/help/edit-and-read), [folding](https://obsidian.md/help/folding) and [find](https://obsidian.md/help/find-and-replace) | No consistent note-local find and replace across Apple targets was identified. Vault search uses saved text. Reading folding is separate from editing. | Search an unsaved draft, replace one or all, undo once, reveal folded matches and preserve selection through a mode switch. Check native shortcuts explicitly. |
| [Aliases](https://obsidian.md/help/aliases), [tags](https://obsidian.md/help/tags) and [search](https://obsidian.md/help/plugins/search) | Cairn supports phrases, exclusions, uppercase OR, file, path, content, nested tags, links, linkedby and orphan filters. Cairn’s `task:open` and `task:done` are state filters. Obsidian’s `task:` takes task text. | Compare result paths for property, regex, line, block, section, grouped and task queries. Unsupported syntax can become literal text. Label dialect-specific filters and never silently convert saved queries. |
| [Tabs](https://obsidian.md/help/tabs) and [workspaces](https://obsidian.md/help/plugins/workspaces) | Eight tabs per window. One editor plus a saved, read-only reference with swap. Named layouts are local. Multiple windows exist, without full tab detachment or arbitrary editable splits. | Check per-pane back and forward stacks, focus, draft safety, navigation after moves, narrow layouts and external window closure. |
| [Hotkeys](https://obsidian.md/help/hotkeys), [multiple cursors](https://obsidian.md/help/multiple-cursors) and [appearance](https://obsidian.md/help/appearance) | Basic shortcuts, limited customization and system, light and dark appearance. No general Vim layer, local multi-cursor editor, CSS snippets or theme runtime identified. Remote carets are collaboration indicators. | Verify command conflicts, input methods, hardware keyboards, dynamic type, VoiceOver and contrast on each target. |
| [Mobile](https://obsidian.md/help/mobile), [attachments](https://obsidian.md/help/attachments) and [URI](https://obsidian.md/help/uri) | Folder access, image paste, audio and in-app capture exist. No general inbound share extension, configurable mobile editing toolbar or compatible deep-link action set identified. | Exercise capture while locked, offline, during provider eviction and with duplicate paths. Never silently overwrite or execute a received action. |
| [Sync settings](https://obsidian.md/help/sync/settings) and recovery | Whole vault or selected folder, preview, conflict copies, automatic checks, shared roles and live Markdown. Settings, hidden content, exclusions, filenames and recovery windows differ. | Complete the [8E field checks](phase-8e.md#remaining-device-checks). Compare restored files, access after revocation and independent backups. Do not run two sync services on one copy. |
| [CLI](https://obsidian.md/help/cli), [import](https://obsidian.md/help/import) and desktop coverage | [Cairn CLI and MCP](phase-6.md) support their own commands and reviewed proposals. No CLI argument compatibility, general importer or Windows, Linux and Android GUI parity. | Keep automation interfaces explicit. Run shared fixtures on Windows and Linux, then prove Kotlin bindings before picking additional UI shells. |

See [editor integration](../apps/apple/SourceEditor.swift), [workspace state](../apps/apple/Workspace.swift), [file operations](../apps/apple/VaultDisk.swift), [sync constraints](phase-7.md), [private sync](private-sync.md) and [index performance](performance.md).

## Proposed Phase 9 delivery plan

Priorities reflect how often a gap interrupts ordinary editing, how easily it can change unrelated content, and whether multiple features depend on the same source ranges. These are proposals. Existing [field validation](phase-8e.md) continues in parallel.

### 9A · Long notes and editor correctness

1. **Find and replace in the active note.** Start with literal find, next, previous, case sensitivity, replace and replace all. Search the unsaved buffer. On Mac, phone and tablet, match across Unicode and CRLF, preserve marked text and undo a batch in one step. Use the same range in Source and Formatted.
2. **Outline and folding.** Share heading ranges between the outline, section jumps and editor folds. Fold nested headings and list items without modifying file bytes. Ignore heading-like lines in fences or metadata. Test duplicate titles, setext headings, moving between tabs, edits inside hidden ranges, peer edits and restored selections. Reveal matches before moving the caret.
3. **Comments and footnotes.** Use the parser cases above as fixtures. Compare Obsidian results for literal, escaped, inline and multi-line comments before setting link, rename and task expectations. Preserve delimiters in Source. Follow numbered and named footnotes and return to the exact reference. Support repeated references without duplicating definitions.

Run [native editor tests](../tests/apple/NativeTests.swift) and [Markdown tests](../tests/apple/MarkdownTests.swift) with a long note and a small control. Record typing, find and fold latency and peak memory on the same builds. Recheck first-word typing, paste, undo and composition. A fold or navigation action must produce zero file changes.

### 9B · Tables and structured editing

- Edit one cell, then insert, move or remove a row or column. Assert exact untouched bytes including escaped pipes, wikilink labels, alignment, empty cells and CRLF. Reject unsafe or clipped grids. Undo and reapply after a concurrent change without overwriting it.
- Extend the property form to block lists, tags and date-time. Preserve unknown YAML, comments, key order and scalar spelling. Round-trip template insertion into notes that already have properties without a second header. Refuse unsupported merges explicitly.
- Compare nested lists, styled highlights, callouts, equations and Mermaid examples side by side. Track each unsupported example with a visible source fallback. Do not broaden execution permissions to gain rendering fidelity.

### 9C · Links, search and navigation

- Add alias-aware suggestions and quick creation, previews, unlinked mentions, a tag browser and back/forward history. Disambiguate duplicate names and preserve fragments. Never create a file for an ambiguous existing target.
- Test rename previews against linked properties, reference definitions, block links, Canvas file nodes and attachment moves. Either update the correct target or identify the unhandled reference before applying. Verify cancellation changes nothing.
- Compare search paths and matched contexts on a shared corpus. Start with task text, properties and grouped queries, then implement embedded queries. Unsupported syntax needs a clear result. Preserve existing Cairn filters.
- Extend existing bookmarks and named layouts. Restore pane focus and navigation through renames, missing files and reopening. Test simultaneous edits in separate windows before allowing additional editable splits.

### 9D · Migration, attachments and structured files

- Expand the report with unsupported syntax counts, unresolved targets, plugin dependencies where detectable and an explicit list of skipped files. Preview optional import of attachment, daily note and exclusion settings. Opening or declining must leave all vault hashes unchanged.
- Support configurable attachment locations, PDF reading with page links, file capture and safe deep links. Verify cancellation, duplicate names, traversal rejection and offline behavior. Add video and further audio formats as demand warrants.
- Extend Canvas previews and edge styling. Compare edited documents in both apps and preserve unknown fields. Start Bases writes with one typed property on one note. Reject stale writes and unsupported definitions. Verify the same rows, ordering and types after reopening.

### 9E · Advanced controls and optional workflows

Prioritize shortcut editing, customizable mobile controls and selection counts. Evaluate multi-cursor and Vim input independently against undo, composition and live sync. Test note extraction and merge with interruption and rollback before exposing them. Track slash commands, unique notes and random navigation separately. Slides, publishing, web browsing, executable extensions and hosted-service compatibility require separate product decisions. Accessibility checks apply throughout the sequence.

## Repeatable acceptance protocol

1. Start from two identical disposable folders with an external path-to-SHA-256 manifest. Include hidden configuration, unknown fields, attachments, Unicode names and mixed line endings. Start with [the fixture](../tests/fixtures/Vault) and add a case for the feature under test. Keep plugins disabled.
2. Record app versions, platform, input method, expected changed paths, link targets and expected rendered behavior before each action. Open without editing, close and compare hashes. Account separately for Obsidian’s own settings writes.
3. Edit one copy in Cairn and the other in Obsidian. Reopen each in the opposite app. Compare source changes, resolved targets and visible output separately. Repeat with a stale disk version and with undo. Record failures against the specific workflow.
4. Run paired and offline checks on disposable shares. Keep original vaults and real pairing material out of fixtures. A successful simulator result leaves physical device checks open.

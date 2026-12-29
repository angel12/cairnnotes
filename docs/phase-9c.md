# Phase 9C · Links, search and navigation

## Find the right note

Type `[[` and a name in the Apple editor. Up to five suggestions appear above the status line. The Links menu also offers **Insert link** and **Preview notes**. Expand a path for the first 480 characters of saved source. Add `#Heading` or `#^block` to the query to carry a fragment through selection. Open a missing or ambiguous wikilink to choose a target manually.

Quick Switcher, the reference picker and link suggestions share a ranking. Exact filenames come first, then exact aliases. Matching words can span a folder and a single alias. Top-level `aliases` and legacy `alias` accept strings or lists of strings. Existing links still resolve by path. Inserted links use a vault-root path and a display label. Filenames containing a percent sign use Markdown links so literal percent escapes resolve in both apps. The editor verifies the destination after parsing the proposed text. Use Source on lines with pipes and for complex labels.

If Quick Switcher has no matches, confirm **Create** to make a plain note at the vault root. Cairn checks the current disk index for conflicting names or aliases before a non-overwriting write. Use New note for folders, names containing dots and templates. Opening a missing link never creates a file automatically.

**Unlinked mentions** shows one excerpt per other saved Markdown note containing the current name or an alias as a word outside recognized links, comments, code and metadata. Mentions are suggestions and may refer to namesakes. **Browse tags** shows direct counts. Selecting a tag searches for it and its descendants.

## Search and compare

Combine terms with spaces, uppercase `OR`, exclusions and parentheses. Use `[region]` for presence and `[region:west]` for a case-insensitive substring in a top-level scalar or list. Task text searches use checkbox lines. `task-todo:` and `task-done:` narrow by state. The existing `task:open` and `task:done` retain their state meanings.

Expand a fenced query in Reading view to see up to 50 results from the saved index. This runs the same local search as the sidebar and shows an excerpt when available.

````markdown
```query
(region OR Lake) -path:Archive
```
````

The [search test](../tests/apple/NavigationTests.swift) starts with three notes for the comparison below and adds two more for the path-filter checks. A disposable Obsidian desktop vault used the original three notes and a fourth note containing the queries, excluded with `-file:Welcome`. Both apps returned the following paths and matching lines.

| Search | Matches and context |
| --- | --- |
| `task:Pack` | Camp.md · `- [ ] Pack tent` and Trail.md · `- [x] Pack stove`. Map.md's fenced task is excluded. |
| `[region:west]` | Camp.md · `region: west` |
| `(Lake OR Forest) -file:Map` | Camp.md · `Lake shore` and Trail.md · `Forest` |

Cairn shows one excerpt per path. Quote literal punctuation such as a colon in a plain term. Use `"/Lake" path:Archive/` to find literal `/Lake` under Archive. Obsidian reads `/Lake path:Archive/` as a regular expression, which Cairn rejects. Explicit filters have separate values, so `path:/Archive OR path:Trips/` searches for either path fragment. Regular expressions, nested property traversal and the full Obsidian operator set are outside this subset. Unknown operators, unbalanced groups and queries above 4,096 bytes, 128 tokens or 12 levels report a search error.

## Return to a location

Back and Forward are per window. Workspaces can bookmark a visited heading or block. Save a named layout to restore the active note, reference, tabs, search and navigation history after reopening. A missing active file falls back to an available tab. Known moves update stored paths. Missing bookmark destinations remain disabled until removed or restored. The reference stays read-only. Swap it into the active pane to edit. Existing multi-window draft and rename tests exercise independent windows.

## Review a move

Check the move sheet before applying. The automatic preview includes resolved block links and relative attachment links when moving a note. A separate list flags potential property links, reference definitions and Canvas file cards for manual review. These hints are conservative and can include namesakes and examples. They can miss HTML entity spellings. Obsidian may treat encoded wikilink characters literally after a rename, so review the warning before moving to a name containing percent signs, brackets, pipes or #. They do not rewrite YAML, reference definitions or Canvas JSON. Standalone binary attachment moves remain external. Cancel leaves the files unchanged.

Automated checks cover the Rust index, Apple editor models and file operations. Touch interaction, physical keyboards and VoiceOver still need device checks.

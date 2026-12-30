# Phase 9D · Migration, attachments and structured files

## Vault report

Open **Vault report → Migration review** on Mac, iPhone or iPad. The report uses a snapshot of the vault index. Dismissing it requires no cleanup. It reads no plugin files, executes no plugin code and writes no settings.

- **Skipped documents** lists Markdown notes and Cairn drawings whose contents were unavailable to the index. Check the warnings below the report for details. Hidden files, inaccessible directories and other file types are outside this list.
- **Missing or ambiguous targets** lists each distinct destination once per source document. A missing image or a name shared by several notes may need attention. Cairn uses its normal link resolver for indexed inline links, wikilinks and embeds. It does not validate section names, block IDs, reference definitions or external URLs.
- **Plugin blocks** counts recognized Dataview, DataviewJS, Tasks and Tracker fences by plugin and source note. These are hints about workflows a vault may rely on. Unsupported query and Mermaid block counts use the local parsers and are estimates, especially for nested Markdown. These hints do not establish which plugins are installed or enabled. Cairn preserves the source.

The automated fixture compares file hashes before indexing and after inspection, including hidden configuration and invalid UTF-8. Existing vault recovery operations run separately from this report.

## Capture and attachments

Open **Capture and attachments → Preview Obsidian settings**. Choose attachment placement, the daily folder or literal sidebar exclusions individually, then Save. Cancel drops the proposed changes. Only local Cairn preferences change. The preview reads up to 256 KiB each from `.obsidian/app.json` and `.obsidian/daily-notes.json`. It does not import date formats, plugins, templates or regular expression rules. Exclusions affect sidebar search only.

Markdown paste, Attach file and new audio clips use `./` for the current folder, `/` for the vault root, `./Media` for a child folder or `Media` for a vault-relative folder. Attachments must stay in the note's sync share. The file picker copies a nonempty local file up to 16 MiB, rejects vault document formats and unsafe names, and adds a numeric suffix for collisions. Choose a plain folder and file name without wiki delimiters or percent escapes. Cancel before choosing a file to avoid creating a copy. An attachment already copied stays in the vault if insertion fails or the edit is discarded. Drawing media still stays beside the drawing.

Tap a link such as `[[Guide.pdf#page=2]]` in formatted editing mode to read a local unlocked PDF up to 64 MiB. Pages start at one. The reader does not fetch missing files. New video and audio playback codecs remain demand-driven.

With the vault already open, `cairnnotes://open?file=Places%2FLake.md` offers to open an exact indexed Markdown path. Confirm the vault and path or cancel. It cannot select a different vault, run commands, create a missing note or write content. Busy windows and windows with unsaved edits ignore these requests.

## Canvas and Bases

File cards show the first 320 characters of indexed Markdown for an exact vault path. In the source card's outgoing connections menu, choose a palette color and either a line or an arrow. Apply commits pending connection and card changes together to the board draft. Cancel discards them. Save the board to publish it. Existing unknown JSON fields keep their original representation.

For a single named table with direct columns, use the checkbox menu beside a row to toggle one existing lowercase YAML boolean. Review the note, property and proposed value before saving. The table closes and the vault reloads. A changed definition, changed note, recovery draft or unsupported frontmatter blocks the write. Cairn never rewrites the Base itself. Formula, custom setting and multi-view definitions stay read-only. Editing allows an optional exact Markdown filter and explicit column sorts. For example

```yaml
filters: file.ext == "md"
views:
  - type: table
    name: Tasks
    order: [file.name, note.done]
    sort: [{property: file.name, direction: DESC}]
```

Cairn queries Markdown notes. Obsidian can also include other vault files in unfiltered tables. In a disposable desktop vault the example returned B (unchecked), then A (checked), matching the reopened Cairn fixture. Obsidian also displayed the file and text cards and the styled connection label in a synthetic Canvas with a custom edge field. The comparison checked that opening these files left their bytes unchanged. It did not verify pixel-level rendering, provider eviction, physical devices or OS delivery of links.

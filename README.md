# Cairn Notes

Cairn is a local-first Markdown editor for Mac, iPhone and iPad. It opens an existing Obsidian vault as a folder and stores ordinary Markdown files and attachments. The shared Rust library handles parsing, link resolution and experimental sync. The Apple apps use SwiftUI and TextKit.

[Obsidian compatibility audit](docs/obsidian-parity.md) · [Roadmap](docs/roadmap.md) · [Production readiness](docs/phase-8e.md)

**Phase 7 · Seamless sync preview.** [Set up automatic vault sync, background refresh, QR pairing and collaborative editing](docs/phase-7.md). Shared-folder editors can type together, see labeled selections and merge offline changes. See [device sessions](docs/identity.md) and [server monitoring, quotas and recovery](docs/operations.md).

**Phase 6E · Semantic retrieval preview.** [Find passages and related notes](docs/phase-6.md#phase-6e--semantic-retrieval) in local vaults and headless replicas. Run `cairn install-model` once for offline English embeddings. Ranked keyword search works without a model.

**Phase 6D · Headless sync preview.** [Set up a viewer replica](docs/headless.md) for agents on Linux or macOS. Pull once or poll a private share and query the last complete snapshot through MCP.

**Phase 6 · Agent access preview.** [Connect Hermes or use the CLI](docs/phase-6.md) to search saved Markdown, read notes, find open tasks and follow links in one local folder. By default agents can only read. On Mac, open **Vault options → AI Agents** to grant folder access, review proposed creations and appends, revoke a connection or undo an approved change.

**Handwritten notes preview.** [Create a drawing on Mac, iPad or iPhone](docs/handwritten-notes.md#create-a-handwritten-note), add searchable text and link to a specific spot from Markdown. On all three platforms you can [move, rename, trash and restore drawings](docs/handwritten-notes.md#manage-drawings). Use Markdown labels, explore drawing links in Graph, recognize handwriting locally and export a PDF. For a paired private vault, enable [live drawing previews](docs/handwritten-notes.md#live-drawing-previews) to see completed strokes on another device before Save. Choose [Draw together](docs/handwritten-notes.md#draw-together) to see live cursors, write simultaneously and save completed strokes automatically.

**Phase 5 · Broader compatibility.** Explore [graphs, Canvas, Bases tables, reading view and saved workspaces](docs/phase-5.md). The guide describes the supported subsets and file safety limits.

**Phase 4 · Shared folders beta.** [Set up a shared folder](docs/shared-folders.md), invite viewers or editors from Cairn and enable live updates while the vault is open. Each folder has its own membership, revision history and keys.

**Phase 3 · Daily use candidate.** The Apple apps now include daily notes, templates, properties, keyboard commands, tabs, a reference pane and search filters. The [daily-use trial](docs/phase-3.md) is still open.

**Private sync remains in alpha.** Local editing still works without an account or server. Use **Private sync** in the vault or note menu to pair a device, review changes and sync a vault or folder. Start with a backed-up test vault. See the [setup and recovery guide](docs/private-sync.md).

The optional [server web console](docs/server-admin.md#web-console) manages accounts, shares, invitations, backups and history retention at `/app/`.

## Build on Apple Silicon

Install Xcode with an iOS simulator runtime, XcodeGen, Git, Python 3 and rustup. `rust-toolchain.toml` pins the Rust version, components and iOS targets; rustup installs them on first use. Then run the following commands from the repository root.

```sh
./scripts/prepare.sh
./scripts/build.sh
open build/mac/Build/Products/Debug/Cairn.app
```

Preparation generates the Swift bindings, Rust libraries and Xcode project. Repeat it after changing Rust or adding source files. Open the generated Cairn.xcodeproj and run CairnMobile on an arm64 simulator for iPhone or iPad.

Each Xcode configuration links the Rust library built with the matching Cargo profile. Preparation builds only the debug libraries by default, which keeps the everyday loop fast. Before a Release build, build the optimized libraries too:

```sh
./scripts/prepare.sh --release
./scripts/build.sh Release
open build/mac/Build/Products/Release/Cairn.app
```

### Keep Mac Keychain access across local builds

For a Mac that uses private sync, sign successive installs with the same Apple Development identity. Run `security find-identity -v -p codesigning` to locate the certificate's 40-character SHA-1 fingerprint. Save these settings in `~/.config/cairn/mac-signing.xcconfig`, replacing both placeholders with your own values.

```xcconfig
CODE_SIGN_STYLE = Manual
DEVELOPMENT_TEAM = YOUR_TEAM_ID
CODE_SIGN_IDENTITY = YOUR_CERTIFICATE_SHA1
```

Run `xcodegen generate` once in each existing checkout after this update. Both Debug and Release builds of CairnMac read the same local file. Without it, Xcode uses its default signing settings and an ad hoc build can prompt for Keychain access after each update. Update the fingerprint when you renew the certificate.

## Local workflows

- **Vault options** in the sidebar opens a folder, switches back to the sample, refreshes the index, creates folders and opens Trash. Review the vault report for unavailable files, duplicate names and formats preserved without editing.
- **Manage vaults** in Vault options shows the full path of each recent folder. Select a folder to switch vaults, or choose **Remove** to forget it without changing its files. Cairn reopens the last vault on launch. If that folder is unavailable, Cairn opens the sample and keeps the entry so you can try again.
- **New note** or ⌘N accepts nested paths such as `Projects/Field trip`. Cairn creates missing directories. Search matches filenames and saved note text, including tags.
- **Quick switcher** (⌘O) searches note names, folders and saved frontmatter aliases. For example, `camp north` finds `North/Base.md` with `aliases: [Camp]`. Exact filenames rank ahead of aliases. Check the path when several notes share a name. The reference pane uses the same suggestions. Use ↑ and ↓ then Return, or tap a result.
- **Open today’s note** (⇧⌘D) opens `Daily/YYYY-MM-DD.md` using the device’s local date. Cairn creates the note with a date heading or your chosen template on first use. Opening it again leaves existing text intact.
- **Templates** are ordinary notes. Create `Templates/Meeting.md`, write `# {{title}} · {{date}} {{time}}` and save. Choose it in **New note** or use **☰ → Insert → Insert template** to replace the current selection. Cairn substitutes the destination filename without its extension, local date (`YYYY-MM-DD`) and 24-hour time (`HH:mm`). Other expressions stay literal. Inserting a template with properties adds missing keys to the note’s header and keeps existing values.
- **Vault options → Capture and attachments** sets the folders and starting template per vault on this device. Enter paths relative to the vault, without a trailing slash. Leave the daily folder empty to use the vault root. Refresh after editing templates outside Cairn.
- **☰ Note options** switches between editable Source and Formatted modes. Formatted reveals Markdown on the active line. Both modes share the same text buffer. Cairn autosaves the Markdown file after a 350 ms typing pause, when you leave the note, when the app becomes inactive, or when you quit the Mac app. During a long burst of typing without a pause, Cairn writes a recovery draft at least every 2 seconds. Text an input method is still composing is saved once you confirm it, or when you leave the note. **Save** or ⌘S saves immediately. While edits are unsaved, **Discard changes** loads the version on disk. Use Undo to reverse edits that have already autosaved.
- **Reading view** opens internal note links by label, offers a choice when several notes match and displays standalone local image embeds. See the [Apple usability review](docs/phase-10a.md) for platform coverage.
- **Links** and **Backlinks** navigate between notes. Tap an internal link or task marker in Formatted mode. Switch to Source to edit the syntax. Choose **Tables** to inspect a grid. Select a cell to edit its Markdown, then choose **Apply**. Use `\|` for literal pipes, including wikilink labels. Use **Row** or **Column** to insert, move or remove one. Undo restores the previous Markdown. The grid edits rectangular, top-level tables with outer pipes on every line. Tables containing comments or ambiguous separators stay read-only. If the viewer reports clipping, edit the note in Source.
- Choose **Note options → Insert → Record audio** and keep typing while the microphone is on. **Stop and insert** saves an M4A beside the note and inserts a wikilink embed at the cursor. Use the playback strip in either editor mode. **Cancel** discards the recording. Clips stop automatically after 30 minutes or when the app enters the background. On Mac, switching apps can leave a window inactive and recording. Removing the embed leaves the audio file in the vault.
- Starting a recording stops playback. If a call interrupts recording, Cairn tries to insert the audio captured so far. If insertion fails, choose **Retry insert**, **Keep for later** or **Cancel**. A pending clip stays in local recovery until you insert or cancel it. Closing the editor makes it available in another open editor for the same note, or the next time you edit the note. Insert or cancel it before moving the note, sending it to Trash or starting **Draw together** in a drawing.
- Select text for word and character counts. Use **Extract or merge a copy** to create a new note while keeping the originals. Customize the theme, shortcuts and mobile editing toolbar in **Vault options → Settings** (⌘, on Mac). See [Phase 9E](docs/phase-9e.md) for limits and rollback.
- **Attach file** copies a local attachment into the vault. Tap a PDF link in formatted mode to open a page. See [Phase 9D](docs/phase-9d.md) for migration checks, settings import, deep links, Canvas styles and checkbox editing in Bases.
- **Paste image** or ordinary image paste stores a PNG in the configured folder (beside the note by default) and inserts an Obsidian embed. Formatted mode displays a thumbnail strip. Tap a thumbnail for a larger view. The attachment is written immediately and stays on disk if you discard the text.
- **To-dos** (⌃⌘T) in Vault options lists the checkboxes from your saved notes, grouped by note and heading. To narrow it, select **All notes** above the list, turn off the **All notes** switch and pick notes and folders. A folder includes its subfolders and any notes added later. Pick a folder again if you rename it. All notes skips the templates folder. Check an item to update its note, or select its text to open the note there. The choice is kept per vault on this device. To see several vaults in one list, switch **This vault** to **All vaults**. It reads the vaults you have opened on this device, and the button above the list lets you leave vaults out or choose notes in each. Selecting an item from another vault opens that vault. Checkboxes inside drawings are not listed. To give a to-do a due date, select the calendar beside it, or put the cursor on its line and run **Set due date** from Commands. Cairn writes the date at the end of the line as `📅 2027-01-08`, the format used by the Obsidian Tasks plugin, and you can type it yourself. Filter the list by overdue, today, the next 7 days or no due date. Cairn leaves a to-do alone if it has two due dates or one that is not a real day.
- **Rename or move** previews which files need link updates. Use a vault-relative destination. Cairn keeps wikilinks that still resolve and uses the shortest unique suffix when rewriting them. Relative Markdown links to attachments move with the note. **Move to Trash** stores a note under a unique folder inside `.trash/Cairn`. Restore preserves its original path and refuses to overwrite a replacement.
- **Note options → Manage note → Local versions** previews and restores earlier Markdown editor saves. The first autosave preserves the starting text, then continuous autosaves share a five-minute history window. Explicit saves and restores retain the prior contents separately. Sync installs, agent edits and move rewrites are excluded. Cairn keeps up to 20 distinct versions per note path, 256 per vault and 64 MiB total. Notes above 4 MiB are skipped. History stays on this device and uses the same protected recovery directory as drafts. Reusing a path can show its earlier contents. Resolve pending drafts before restoring. Restore checks for changes on disk and keeps the replaced contents as another version.
- **Canvas recovery** allows one editing window per board and checkpoints applied card edits and completed moves. Reopen the marked board under **Canvas and Bases** to save or discard it. If the file changed or disappeared, use **Save as copy**. In-progress gestures and unsubmitted forms are outside the checkpoint.
- **Draft recovery** keeps a local copy in Application Support if autosave fails. Look under **Drafts** in the sidebar or reopen the same vault after quitting. Cairn preserves conflicting external edits and recovers your text in a separate copy when you reopen the note. Each editor window keeps its own draft, so a save in one window never removes another window's draft. When several windows kept drafts of one note, the newest reopens in place and the others are recovered as separate copies. For a drawing, the others are offered one at a time instead. Drafts and move records are tied to the vault folder itself rather than its path: they follow a renamed or moved vault and never appear in a different folder opened at the same path. Drafts kept by earlier versions under the old path are adopted when the vault is next opened. If a draft cannot be reopened, the note stays read-only and shows the error. A crash can lose up to about 2 seconds of typing. The vault report identifies unreadable drafts, skipped folders and interrupted moves. Cairn keeps conflicting move records as `.unresolved` files alongside the drafts so you can review missed link updates. These files contain plaintext note bodies. Cairn writes drafts, move records, private sync state and `SyncScopes.json` with file protection (unreadable while an iPhone or iPad is locked unless already open), and excludes the recovery folder from device backups, because the vault itself is the copy to back up. A restored device therefore has no pending drafts. `SyncScopes.json` (connected folder paths and share IDs) stays in backups so a restore still blocks overlapping connections. On macOS, FileVault provides the at-rest protection. Maintain independent backups of your vault. If Cairn quits mid-save it can leave a hidden `.cairn-<id>` file beside the note; these are removed automatically when the vault is next opened, once they are a day old.

## Editing and navigation

In **Formatted** mode, press Return in a Markdown list to continue the bullet, advance the number or start an unchecked task. Return in the middle splits the item. Return on an empty item removes its marker and indentation, keeping any blockquote prefix. Existing numbers below the edit stay unchanged. Use **Source** for a plain newline.

Type `/` on a blank line for block suggestions. Tap a choice or press Tab to insert the first match. Tab and Shift-Tab also indent and outdent list items or selected lines. Move the caret onto an image, table or callout to [preview it below the editor](docs/phase-10b.md).

Open **☰ → Commands** (⌘P) in a note to filter the available actions. Use the arrow keys and Return to run one. The palette includes Source and Formatted modes, Save, sync, template settings and formatting actions. Use ⌘B or ⌘I to wrap a selection in bold or italic Markdown. **Highlight selection** wraps text in `==`. Formatted mode highlights plain text between paired markers and reveals the markers on the active line.

**Find and replace** (⌘F) searches the open note’s Markdown, including unsaved edits, in Source and Formatted modes. Use the arrows or ⌘G and ⇧⌘G to wrap through matches. Toggle **Match case** for case-sensitive searches. Expand the replacement field to change the selected match or choose **Replace All** for one undoable edit. An empty replacement deletes matches. Replace All limits the combined inserted text to 16 MiB. Escape closes the bar.

**Outline and footnotes** lists headings, foldable list items and footnotes. Tap a label to jump. Use the chevrons to collapse or expand sections, then choose **Done**. A shaded line marks a fold. Searching or navigating into a fold reveals it. Editing the note or switching notes clears the folds.

In Formatted mode, tap a numbered or named reference such as `[^map]` to jump to its definition. Choose **Return to reference** in the note menu to go back to the occurrence you tapped. Editing the text invalidates the return position.

Put comments between `%%` markers. Source shows the original text, Formatted reveals a comment when editing its line, and Reading omits it. Cairn excludes commented links from rename operations. See the [Phase 9A notes](docs/phase-9a.md) for differences from Obsidian.

**Properties** (⇧⌘P) edits text, numbers, checkboxes, dates, local date-times, tags and flat lists. Apply updates the editor buffer and triggers autosave. The form preserves unchanged frontmatter lines and comments. Use Source for nested YAML and multiline values. See [structured editing](docs/phase-9b.md) for block lists, template merges and Reading view examples.

The workspace keeps up to eight tabs per pane. Use ⇧⌘[ and ⇧⌘] to cycle through them. Right-click or long-press a tab to pin it or move it left or right within its group. You can also pin the current note in **Bookmarks and workspaces**, even when the tab strip is hidden. Up to seven pins stay at the front of the strip so there is always room to open another note. Unpin a tab before closing it. Pins and their order are saved locally for the vault. Restoring a named workspace keeps your current pins.

In Commands, choose **Split side by side** or **Split stacked** to edit two notes. Drag tabs between panes or use the tab menu. Each pane has its own navigation history. See [workspace and navigation](docs/phase-10c.md) for saved layouts and compact screens.

**Open reference pane** (`⌘\`) shows the saved version of a second note beside the editor, or below it in narrow windows. Use the arrows to swap the two notes. The magnifier changes the reference without leaving the editor.

### Links and navigation

Type `[[` to see note suggestions, or open **Links** to insert a link, preview a note, browse tags or find unlinked mentions. Use Back and Forward to revisit headings and blocks. [Phase 9C](docs/phase-9c.md) covers safe quick creation, saved navigation and manual move checks.

### Search saved notes

Combine terms to require every match. Quote phrases and prefix a term with a minus sign to exclude it.

| Query | Matches |
| --- | --- |
| `path:Work file:"trip plan"` | Names containing “trip plan” under a path containing “Work” |
| `content:"next steps" -path:Archive` | Notes containing the phrase outside paths matching “Archive” |
| `tag:field task:open` | Notes tagged `field` or a child such as `field/trips` with an unchecked task |
| `task-todo:pack` | Unchecked task lines containing “pack” |
| `[region:west] (Lake OR Forest)` | Notes matching the region property and either term |
| `task:done -task:open` | Notes with completed tasks and no open tasks |

## Limits

While active, Cairn checks for external file changes every 5 seconds, or 15 seconds above 3,000 entries. Checks wait during editing, pending drafts, dialogs and sync installs. Refresh manually if a provider delays metadata or preserves file identity, size and modification time. The search index is rebuilt in memory and ignores hidden folders. Link rewrites cover resolved inline Markdown links and wikilinks. Check ambiguous names, reference-style links, plugin expressions and links inside structured files manually. Tables are edited as Markdown. No plugin code runs. Physical-device, real cloud-provider and assistive-technology validation remain open.

**Sync sample** applies only to Welcome in the bundled sample. Interrupted updates are retried from a local journal when the sample opens. If Welcome changed externally, Cairn keeps both versions and reports the pending sync. Start `target/debug/relay` after running the checks below. The relay is loopback-only, in-memory, unencrypted and unauthenticated. It is unsuitable for personal data. The relay and the **Sync sample** button exist only in debug builds: `cargo build --release` refuses to build the relay (so use `cargo test --release --test <name>` rather than `--all-features` across the workspace in release), and release app builds omit the sample exchange. Use **Private sync** for the separate encrypted service.

## Verification

Run `./scripts/check.sh` for Rust checks, two-client convergence, fixture hashes and a forced-exit local recovery test. Use the recovery directory printed at the end with `python3 scripts/obsidian.py build/recovery.<id>/Vault --local` to verify the renamed link and pasted PNG in an isolated installation profile. This optional check expects Obsidian in /Applications.

App-hosted tests use `@testable import`, so they run in the Debug configuration; the schemes pin it and Release keeps testability off. To exercise a Release build, add `ENABLE_TESTABILITY=YES` to that `xcodebuild` run rather than shipping it enabled.

Run `./scripts/native.sh` for Mac tests or `./scripts/roundtrip.sh <simulator-UDID>` for paired Mac and mobile app-hosted tests. The latter starts the sample relay and a separate SQLite server, tests encrypted note and image exchange, and prints the output directory. Run `python3 scripts/obsidian.py build/roundtrip.<id>/Vault` to check the merged note. Add `--daily` to include seven generated daily notes from the same run.

See the [roadmap](docs/roadmap.md), [architecture](docs/architecture.md) and [Phase 0 experiments](docs/phase-zero.md).

## License and security

Cairn is licensed under the [Apache License 2.0](LICENSE). The server web console includes Kazuhiko Arase's QR Code Generator under the MIT license. Its notice is at the top of `server/web/qrcode.js`.

To report a vulnerability, follow the [security policy](SECURITY.md).

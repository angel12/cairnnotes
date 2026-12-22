# Handwritten notes

Phase 7 · Drawing feedback, recovery and link navigation · December 2026

## Create a handwritten note

1. On Mac, iPad or iPhone, choose **New note** (⌘N) or **New note here** from a folder. Select **Handwritten**, enter a name such as `Field notes/Creek`, and choose a paper template. Under **Canvas size**, keep **Pages** (the default) or choose **Infinite canvas**. This choice is fixed when you create the note. Choose **Create** to open the new `.cairnink` file for editing. To change an existing drawing, open it and tap **Edit**.
2. On iPad or iPhone, draw with Apple Pencil or enable **Finger drawing** using the hand icon. Choose **Pen** or **Marker** and tap the color swatch. Use **Erase** to remove part of a stroke or **Select** to move ink. Pinch to zoom. On Mac, draw with a mouse or trackpad. Click a stroke to erase it or drag one stroke with **Select**. The Mac eraser removes a whole stroke. Wait until you release the mouse or trackpad before pressing Command-S. Cairn blocks saves during a drag. On iPad, resizing or extending the current page preserves the visible center and zoom within the new page limits.
3. Choose **Text** and tap the paper to type. Tap an existing label to edit or delete it. Drag a label in Text mode to move it. Undo and redo cover both text and strokes. Closing a new box without text leaves the paper unchanged. Each label can hold up to 65,536 UTF-8 bytes.
4. Choose **Pin** and tap a location, then **Save and copy link to here**. Paste the wikilink into a Markdown note. Drag the pin in Pin mode to change its location while keeping the same link. **Copy fixed coordinates** works during editing if the page and point already exist in the saved drawing. Save new pages or extended areas first. If saving a pin fails, retry or copy a valid fixed location. A fixed link stays at the same coordinates when the pin moves. On iPad or iPhone with finger drawing off, you can also long-press with a finger in Pen or Marker mode.
5. Finish the current stroke before choosing **Save** to return to the reader. If an edit exceeds a drawing limit, Cairn rejects that edit and keeps the previous version available to save. **Discard** removes unsaved changes and keeps the last saved file. Discarding the first edits leaves the blank drawing in the vault.

### Thickness, photos and recordings

- Choose **Pen** or **Marker**, then open the point-size menu next to the color swatch. Each tool remembers its own width on this device. Changes apply to new strokes.
- Choose **Photo**, pick an image and tap the page to place its upper-left corner. Cairn saves a JPEG copy up to 2,048 pixels on its longest edge. Photos sit above the ink and appear in PDF exports. If an image is missing, unreadable or larger than 16 MiB, the PDF includes a placeholder and Cairn lists the skipped images after export.
- Choose **Record audio** and continue drawing. **Stop and insert** adds a recording near the top of the current page. **Cancel** discards it. Recording stops automatically after 30 minutes or when the app enters the background. On Mac, switching apps can leave a window inactive and recording. Tap a recording in the reader to play or pause it.
- Starting a recording stops playback. If a call interrupts recording, Cairn tries to insert the audio captured so far. If insertion fails, choose **Retry insert**, **Keep for later** or **Cancel**. A pending clip stays in local recovery until you insert or cancel it. Closing the editor makes it available in another open editor for the same note, or the next time you edit the note. Insert or cancel it before moving the note, sending it to Trash or starting **Draw together**.
- In **Text** mode, drag a photo or recording to move it. Tap it to resize the photo, play the recording or remove the attachment from the page. Undo and redo include these edits. Adding media is available during ordinary editing outside **Draw together**.
- Cairn writes photos beside the drawing when placed and publishes recordings there once the drawing draft saves the link. Removing an attachment or discarding the drawing edits leaves those files in the vault. Paired vaults can sync them even before you save the drawing.

### Paper, labels and links

- While editing, open the page counter → **Paper template** or use the grid button on an infinite canvas. Choose blank paper, ruled lines spaced 20, 28 or 36 points apart, or graph squares measuring 12, 20 or 32 points. Guides appear in the editor, reader and PDF, and stay separate from erasable ink and handwriting recognition.
- On an **Infinite canvas**, pan in any direction to keep working. The saved page grows in 256-point increments as you add or move ink, labels and pins. Each axis runs from −16,384 to +16,384 points. The original top-left corner stays at (0, 0), so fixed links keep their destinations. Update Cairn on other devices before opening drawings with negative coordinates. Panning alone leaves the saved area unchanged.
- With **Pages**, each page starts at 768 × 1,024 points. New pages inherit the current template. Open the page counter to add or switch pages, move a page earlier or later, or choose **Extend paper**. Each extension adds up to 1,024 points below the page, up to 16,384 points total. Existing pins and page coordinates stay put. Undo and redo include page changes.
- Enable **Markdown** in a text box to write inline formatting, tags and links such as `**Route** [[Trip log#Creek|Meeting notes]]`. The editor shows the source. Save to see formatting and follow internal links in the reader. Relative paths start at the drawing’s folder. Plain labels keep their literal text. Embeds participate in folder checks but do not render embedded files inside the box.
- Open **Graph** to explore links in both directions. Drawings appear in indigo and the current selection in orange. Local scope follows links from the selected note or drawing.

### Handwriting search and export

Choose **Drawing options → Recognize handwriting…**. Cairn runs Apple Vision locally on ink, independently of the typed labels. Review and correct the result, then choose **Add to search**. Recognition regions overlap by 128 points on each side to cover words near their edges. Accuracy depends on language and writing style. You can also add search terms manually. Use **Remove from search** to remove the saved text for this version.

The search text stays in local Application Support, keyed by vault and drawing content. Identical copies in a vault share it. Renaming a file keeps recognition available. Editing the drawing changes its content key. When the reader reports that handwriting search is out of date, choose **Recognize again** to update it. Old results can remain on disk and become available again if you restore that version. They are excluded from vault sync.

Choose **Drawing options → Export PDF…** to save a copy with one PDF page per drawing page. Ink is rasterized at preview resolution and typed labels are drawn separately. Navigation pins are omitted. Keep the original drawing for editing.

### Drafts and conflicts

The editor checkpoints changes in local Application Support after 350 ms of inactivity, or 800 ms for larger drawings. Save reuses a completed checkpoint for the same revision. When the app goes inactive, the editor queues pending changes immediately on its serial checkpoint queue. On iPhone and iPad, it requests extra background time to finish the write. Wait for **Draft protected** before quitting. An abrupt exit can lose edits made since the last checkpoint.

When a draft exists, the reader opens the saved file first. **View draft** shows the local changes, and **View saved version** switches back. You can export the displayed version to PDF. Recognition uses the saved version only. Rename and Trash remain unavailable until you resolve the draft. If the original file is missing, choose **View draft** to access the recovered drawing. Each editor window keeps its own draft. When several remain for one drawing, the reader offers the newest first and the next one after you resolve it.

Choose **View draft → Resume draft** to continue editing. Choose **Save** to write the drawing. Choose **Close → Keep draft and close** to continue later or **Close → Delete recovered draft** to remove it. A competing save or deletion causes Cairn to write the edited drawing to a separate recovered file on save. Check the vault report if a file cannot be opened.

If a drawing draft cannot be read, **Archive unreadable draft…** lets you set the checkpoint aside in local recovery storage. This keeps its original bytes with the extension `.archived-draft` and unlocks the saved drawing. Archiving does not repair a draft or change the saved drawing.

For paired folders, the editor uses the access level from the last sync preview. Run a preview if access is unknown or your role changed. Viewer access blocks authoring. A new role may be undetected while offline. The server checks upload access independently.

## Manage drawings

On Mac, iPhone or iPad, open a drawing and choose **Drawing options → Rename or move…**. Enter a vault-relative name such as `Projects/Creek` and choose **Review**. Expand a Markdown filename to see the old and new link targets, then choose **Move**. Save or discard drafts for affected files first.

Cairn keeps the original drawing bytes unless a Markdown box needs a link update. It updates Markdown links and wikilinks, preserving aliases, pin IDs and fixed coordinates. Moving a Markdown note also updates its relative links to drawings. If a new filename would redirect a link to another drawing with the same name, Cairn makes that link more specific. Review covers links Cairn can resolve in the current vault. Preview includes links in Markdown boxes.

**Drawing options → Move to Trash** leaves referring notes untouched. Choose **Vault options → Trash → Restore** to put the drawing back at its original path. If that path is occupied, move the other file first. Search and backlinks refresh when the vault reloads. If a move is interrupted, reopening the vault resumes pending link updates. Check the vault report for any conflicts that need manual review.

### Sync and recovery

#### Live drawing previews

Update both apps and the private sync server, then finish a normal sync of the drawing. In **Private sync**, turn on **Automatic sync** and **Live drawing previews** on each device. Open the same drawing in the reader on one device and choose **Edit** on the other. Look for **Sharing unsaved ink** on the writer and **Live preview · Unsaved** on the reader. Choose the same page on both devices. Pan and zoom stay independent.

Anyone authorized for the private connection could see marks you later undo or discard. The relay holds encrypted previews in memory and sees activity timing and sizes. The setting defaults off. Managed shared folders and recovered drafts are excluded.

Pen, marker, selection moves, erasing, undo and redo can appear before Save. Changes to text, pins, paper templates or page structure stop the preview. This includes growing the bounds of an infinite canvas. Two writers pause viewing. If the preview pauses, **Save** and allow ordinary sync to finish. Leaving the foreground stops sharing for that editing session. **Discard** clears the preview. A lost connection may leave the last marks visible briefly. Export, search and editing on the receiving device use the saved drawing.

See [live ink](live-ink.md) for protocol limits and verification.

#### Draw together

1. On each device, use an editor credential for the same private vault. Enable **Automatic sync** and sync the drawing at least once. Resolve any drafts or pending sync issues first. This mode works independently of **Live drawing previews**.
2. Open the drawing on each device. Choose **Drawing options → Draw together…** and confirm that strokes will be saved automatically. Everyone can write with Pen or Marker on existing pages. Choose the page you want to view on each device.
3. **Undo** and **Redo** apply to your own additions in this session. To erase or move other strokes, change the paper, or edit text and pins, finish the session and use ordinary **Edit**.
4. Choose **Done** when finished. Shared changes are saved in the drawing and encrypted vault history. Closing cannot discard them. An undo changes the current drawing and leaves earlier versions in history.

The people menu shows who is drawing and which page each person has open. On the same page, a colored cursor shows where someone is pointing and a temporary line follows their pen or marker. Mac pointers and compatible Apple Pencils also share hover positions. Choose **Your cursor name** in sync settings before joining or use the automatic device label. Names are self-reported.

Cursor positions and temporary lines stay out of saved drawings, exports and history. A line can disappear briefly after pen lift while the completed stroke syncs. If someone disconnects, their cursor disappears within a few seconds and their name drops from the list after about ten seconds. The server sees timing and message sizes.

If the network drops, the editor keeps a local draft and retries. If sharing pauses or Done cannot finish, choose **Keep local draft and close** when offered. Check the saved drawing and draft before resuming. A restore, another kind of vault update or an external file change can require a regular sync before rejoining. Wait for **Saved and synced** before switching devices. Frequent updates to large drawings can use substantial bandwidth and server storage.

#### Saved drawings

When two devices edit a drawing offline, [sync](../src/ink.rs) compares stable page, stroke, box and pin IDs with their common base. Independent edits can combine, including moving one pin while editing a different text box or extending the paper while adding a pin. Equivalent numeric spellings such as `1.0` and `1e0` compare equally. Concurrent additions keep each writer’s layer order with a deterministic order between groups.

Conflicting edits to one element, deletion versus movement, ambiguous replacements, reordering and incompatible metadata can require separate copies. When both devices delete the same stroke and either adds strokes that may be split fragments, Cairn keeps separate copies to avoid restoring erased ink. In that case the remote version stays at the original path and the local edit becomes a drawing such as `Creek recovered 1.cairnink`. An edit can also survive a remote deletion as a recovered copy. Links to the original path do not follow a recovered copy automatically. Compare the drawings before deleting either one.

The [vault tests](../tests/apple/InkVaultTests.swift) cover interrupted moves and sync installs. The [sync suite](../tests/apple/SyncTests.swift) exercises offline changes, deletion, rename and backup recovery. Run `scripts/roundtrip.sh <simulator-UDID>` to test both platforms and restore each platform’s backup on the other.

## Try the reader

1. After rebuilding with `scripts/prepare.sh` and `scripts/build.sh`, choose **Open vault** and select [the Ink sample folder](../tests/fixtures/Ink). It contains [Summary.md](../tests/fixtures/Ink/Summary.md) and [Example.cairnink](../tests/fixtures/Ink/Example.cairnink).
2. Open **Summary** in Formatted mode or Reading view. Follow the whole-note link, the named pin or the highlighter gap. The latter two center and highlight the requested point for two seconds. Use **Back** to return to the source. In Source mode, use the Links menu.
3. Drag to pan, pinch or use the magnifiers to zoom, and choose **Fit** to recenter. A page menu appears on multi-page drawings. Backlinks list each referring Markdown note once. The quick switcher, tabs, saved workspaces and reference pane also accept drawings.
4. Search for `content:Slope` to find the typed label. Cairn indexes plain text boxes and filenames. Recognized handwriting is searchable after you add it to the local index.

### Reader limits

The [Rust inspector](../src/ink.rs) checks the experimental format before the [Apple reader](../apps/apple/Ink/InkReader.swift) sends geometry to PencilKit. Files can contain up to 16 MiB, 256 pages, and 10,000 strokes, 1,024 boxes and 4,096 pins per page. IDs use 1–128 ASCII letters, digits, hyphens or underscores and must be unique across the document. Supported strokes are pen and marker. Use the full extension in every link. A missing or ambiguous file leaves the source open. An invalid fragment opens the first page with a warning.

Cairn never rewrites a drawing when opening it. Unsupported or damaged files remain on disk and appear in the vault report. Additional metadata stays in the original bytes. The current reader displays the page template on white paper and uses a bounded preview while panning, then renders the visible region at higher resolution. The rest of this document describes the longer-term design and the prototype measurements.

## What it should feel like

Choose **New note → Handwritten** beside a Markdown note. Write on the iPad, type a label above a diagram, then long-press the diagram and choose **Copy link to here**. Paste the link into a meeting summary. On a Mac, follow it to the highlighted diagram and use Back to return to the summary. The summary stays ordinary Markdown.

Give handwritten notes a pen icon in the file tree, quick switcher, tabs and search. Search saved text boxes and filenames. Keep text selectable and accessible. Offer **Draw**, **Text** and **Select** modes with a shared undo history. Pencil draws, fingers pan and pinch, and finger drawing is an explicit option. Lock the text layer against accidental edits while drawing.

## File and page model

Use one versioned UTF-8 JSON file per note, provisionally `.cairnink`. One file keeps moves, recovery, sharing and sync together. Use an ordered list of fixed-size pages with immutable IDs. Start the prototype with one page. Fixed dimensions give handwriting, text, links and print output the same coordinate system. Test a long lecture before committing to page size or adding continuous paper.

- Store each page's width, height and optional paper style. Measure x rightward and y downward from the top left in logical page points. Keep zoom, scroll offsets and display scale out of the document.
- Store ordered vector strokes with stable IDs, tool, color, width and sampled path data. Test timing, pressure, tilt, transforms, randomness and erased regions before freezing the encoding. A polyline alone loses information. Never infer identity from array index.
- Store text boxes with stable IDs, a page frame, plain Unicode text and basic type settings. Put them above the ink for v1. Test wrapping, font metrics and editing at different zooms. Enable Markdown only for boxes explicitly marked with `"markdown": true`.
- Store pins with a stable ID, page ID and point or rectangle. A pin can instead reference a text box with a fallback rectangle. Generate fresh IDs on duplication. Preserve IDs on move.
- Validate versions, ID uniqueness, finite geometry, counts and payload sizes before rendering. Follow the unknown-field preservation pattern in [Canvas](../src/canvas.rs). Open unsupported versions read-only and never silently drop data. Keep thumbnails and derived search data outside the vault.

A separate extension keeps JSON out of the Markdown editor and prose merge. Keep Obsidian Canvas interoperable by leaving its card format alone. External editors will need a reader for Cairn ink. Offer an explicit PDF export for sharing. Avoid automatic sidecars that can drift from the editable note.

## Link contract

Assuming the summary and sketch share a folder, all of these are ordinary source text.

| Destination | Example |
| --- | --- |
| Whole note | `[[Workshop.cairnink]]` |
| Named region | `[[Workshop.cairnink#^a7k29|Whiteboard diagram]]` |
| Same region in a Markdown link | `[Whiteboard diagram](Workshop.cairnink#^a7k29)` |
| Fixed spot without editing the drawing | `[Here](Workshop.cairnink#page=p3&x=420&y=280)` |

The short IDs illustrate the syntax. Generate document-unique random IDs. Use a vault-relative wikilink for copying without a known source, and compute a relative, percent-encoded path when inserting into a known Markdown file. Interpret these fragments only on ink destinations. In Reading view, drawing embeds such as `![[Workshop.cairnink#^a7k29|Diagram]]` open as clickable links, including on their own line. The syntax borrows the block reference convention. Other viewers may ignore the fragment.

**Copy link to here** persists a pin before copying. If saving fails, offer the coordinate link or cancel. For a read-only document, copy coordinates directly. Page IDs survive reordering. A pin stays at its location unless moved, included in a group move or attached to a movable object. It cannot infer which handwriting the author meant. Allow **Move pin here** to retarget every reference without editing Markdown.

Open a region by fitting its bounds with padding, or center a point at a readable scale. Briefly highlight it. If a pin, page or coordinate is invalid, open the note overview with a visible warning. If the file itself is ambiguous or missing, keep the source open. Show backlinks by source note regardless of how many pins it references.

## First technical decision

Both design reviews favored portable strokes. Prototype them against a native PencilKit save before committing. [PKCanvasView](https://developer.apple.com/documentation/pencilkit/pkcanvasview) provides mobile editing. [PKDrawing](https://developer.apple.com/documentation/pencilkit/pkdrawing-swift.struct) supports saved drawings and rendering on native macOS. Use a Mac viewer first. Keep one page transform for ink, text, pin hit testing and navigation.

Draw a pressure-varying curve, overlap highlighters, partially erase one, move a selection, add a text box and save. Reopen, edit and save again. Compare the portable round trip against native output on the oldest supported systems and a current iPad and Mac. Verify erased marks stay erased, untouched strokes retain IDs, and text and pins stay aligned. Measure input latency, save time, file size and sync bytes on a dense page.

Prefer the portable model if these checks pass. Restrict tools to a faithful subset if necessary. If even basic pen and eraser edits lose fidelity, use a tagged native PKDrawing payload per page inside the same envelope for v1. Keep text and pins portable, limit content versions to supported readers, and document the Apple dependency. Maintain only one authoritative ink representation. Avoid per-stroke links until identity survives edits.

## Original delivery sequence

1. **Prove the round trip.** Run the experiment above on real hardware. Publish example files and format tests before accepting user documents.
2. **Build the reader and link route.** Add a bounded Rust inspector and fixtures. [VaultIndex](../apps/apple/VaultIndex.swift) already tries [asset resolution](../src/links.rs) and records incoming links. Keep Markdown lookup intact. Add a document kind for navigation and search without putting JSON in the Markdown text cache. Route ink before the attachment fallback in [Cairn](../apps/apple/Cairn.swift). Preserve the fragment through workspace navigation, including a second jump within the same open file. Test formatted links, aliases, spaces, duplicate names, missing pins and ordinary headings.
3. **Add safe authoring.** Create, draw, erase, type, move, undo, save, discard and copy a pin link. Use [coordinated replacement](../apps/apple/NoteFile.swift) with original bytes. Add ink draft checkpoints after edits and on backgrounding, with recovery on relaunch. Preserve competing edits in separate files. Respect viewer permissions and existing navigation guards.
4. **Complete vault integration before release.** Extend Markdown-only move planning and trash/restore to ink. Preview incoming link rewrites, preserve fragments and aliases, and test moving either endpoint. Reindex after creation, rename, deletion and sync. Keep [sync's existing conflict copies](../apps/apple/SyncPlan.swift) for v1. Verify two offline edits, edit versus deletion, interrupted saves and recovery on a second device. Measure changed [archive chunks](../apps/apple/SyncArchive.swift) before optimizing serialization.
5. **Expand after daily use.** Consider Markdown text boxes, graph nodes, handwriting recognition, Mac drawing, continuous paper and ID-based three-way merge independently. Require conflict tests for erasing, moving and editing the same content before automatic merging.

The first end-to-end demo should run from iPad ink and typed labels through a saved Markdown link to the correct location on Mac, then repeat after a page reorder, note rename and app restart.

## Phase 7 verification

The [vault tests](../tests/apple/InkVaultTests.swift) time move planning for eight linked drawings of about 1 MiB each and a checkpoint for a four-page drawing of about 4 MiB. In one debug run, planning went from 3.23 to 1.03 seconds on Mac and from 3.22 to 1.01 seconds on the iPad simulator. The planner uses indexed Markdown boxes and rewrites changed labels while retaining raw stroke data. Planning and preview preparation run off the main thread.

The checkpoint still took roughly one second to finish in the debug build. The inactive-scene path now awaits it without blocking the main thread. These measurements use synthetic drawings and do not establish physical-device performance. The [paired sync test](../tests/apple/SyncTests.swift) verifies exact bytes for a 16 MiB drawing with distinct chunks after transfer, snapshot restoration and cross-platform backup restore.

## Phase 1 results

**Decision.** Keep the portable stroke model for the reader prototype. Revisit the point encoding before using it for vault saves. The experiment demonstrates acceptable rendering for the tested pen and marker strokes. The verbose JSON is costly for dense pages, particularly when a change shifts later bytes. Benchmark compact per-stroke samples and stable chunk boundaries before committing to the disk format.

### Reproduce

Run `scripts/ink.sh` on an Apple Silicon Mac with Xcode. It builds a standalone Swift probe, compares two saves against PencilKit and writes examples and benchmark files under `build/ink/`. It leaves vaults untouched. The checked-in [sample](../tests/fixtures/Ink/Example.cairnink) was generated on macOS. The [codec](../apps/apple/Ink/InkDocument.swift) and [PencilKit conversion](../apps/apple/Ink/InkBridge.swift) are shared by the reader and the [test experiment](../tests/apple/Ink/InkExperiment.swift).

After `scripts/prepare.sh`, run the [InkTests](../tests/apple/InkTests.swift) suite in Xcode on CairnMac and CairnMobile. Both test bundles include the same Mac sample. The iOS 27 test also runs a stroke through PencilKit's eraser. The other tests use a two-part mask and check that the center is clear and both sides retain ink.

### Measurements

On macOS 26.7.1 and the iPad Pro 11-inch simulator running iOS 27.2, all four Mac and five mobile tests passed. For the fixture and both saves, zero of 256,000 pixels exceeded an 8-level difference in any 8-bit RGBA channel. The test allows up to 0.1% of pixels above that threshold and a mean absolute channel difference of 0.1. It separately checks document IDs and the positions of the text box and pin after translating the pen stroke 12 points. Text layout is outside the pixel comparison.

One optimized Mac run with 128 translated curves of 128 control points each gave these results. Timings include serialization and an atomic file write. The drawing and document were already in memory. Native data covers ink alone. JSON also holds page metadata, a pin and a text box.

| Measurement | Experimental JSON | Native PencilKit |
| --- | ---: | ---: |
| File bytes | 4,036,021 | 445,551 |
| Save time | 53 ms | 5.6 ms |
| New chunk bytes after moving the first stroke | 4,036,022 | 445,583 |

The [benchmark](../tests/InkProbe.swift) estimates new bytes by hashing 384 KiB chunks as SyncArchive does. It excludes transport, encryption and manifest overhead. The phase 4 rerun reproduced the byte counts above. Moving the first stroke changed all 11 JSON chunks and both native chunks, so even a small edit can require uploading the whole drawing. These synthetic measurements do not predict handwriting latency or typical notebook sizes.

### Remaining checks before accepting documents

- Repeat on a physical iPad with Apple Pencil and on the minimum supported OS versions. Measure input latency during sustained writing and checkpoints. Test partial erasure, overlapping markers, undo, lasso moves and text alignment at multiple zoom levels.
- The experimental codec accepts only pen and marker. It assigns IDs once on import and carries them through explicit edits. Mapping arbitrary canvas edits back to those IDs, especially stroke splits, remains unproven.
- The fixture uses the experimental tag `cairn-ink-experiment-1`. The Swift probe decodes trusted examples with basic validation. Unknown fields can be lost on re-encoding. Phase 2 inspects the original bytes without writing them. The phase 3 writer merges metadata by element ID before saving. Sample metadata can only follow a path with matching sample counts.

# Product roadmap

## Current status

The [Obsidian compatibility audit](obsidian-parity.md) compares all 29 core plugin workflows and separates preservation, display and editing. Phase 8E automated checks passed. [Physical devices, authenticated production sync, off-host recovery and the week of daily use](phase-8e.md#remaining-device-checks) remain open. [Phase 9A](phase-9a.md) adds find and replace, outline navigation, folding, comments and footnotes. [Phase 9B](phase-9b.md) adds Markdown table editing, block lists, template property merging and richer Reading view output. [Phase 9C](phase-9c.md) adds alias-aware navigation, link previews, mentions, tag browsing, grouped and embedded searches, location bookmarks and move warnings. [Phase 9D](phase-9d.md) adds migration checks and attachment capture. [Phase 9E](phase-9e.md) adds selection counts, configurable controls and copy-based note composition. [Phase 10A](phase-10a.md) covers Apple usability, visual changes and the remaining manual checks.

Phase 1 is complete for the local alpha on macOS and the iPhone and iPad simulators. The [user guide](../README.md) lists supported operations and limits. The local recovery probe kills a writer after checkpointing, recovers its draft, moves and restores a linked note, and verifies the pasted image hash. Obsidian 1.13.7 indexed the updated links and preserved all nine content files. The paired tests separately verify the sample sync experiment.

Phase 2 adds [manual private sync](private-sync.md) for whole vaults and selected folders. The alpha covers device credentials, encrypted snapshots, pending changes, conflict copies, interrupted transfers and restore. Physical-device validation, live cloud-provider checks, spoken dictation and VoiceOver testing remain open. Local search uses an in-memory index with foreground checks for external changes and a manual refresh fallback.

Phase 3 implements the daily-use workflows on Apple platforms. The [validation record](phase-3.md) covers the synthetic daily-note comparison in Obsidian 1.13.7 and remaining gaps. The week of real work on a backed-up vault is still pending.

Phase 4 adds [shared folders](shared-folders.md) with one-time invitations, viewer and editor roles, in-app membership management, multiple non-overlapping connections and opt-in foreground polling. Revocation rotates keys for future changes. The automated suite checks offline access changes, stale updates, revocation, key rotation and folder isolation. Physical-device and independent protocol reviews remain open.

Phase 5 adds [graph navigation, Canvas editing, read-only Bases tables, reading view and customizable workspaces](phase-5.md). The comparison record separates tested behaviors from remaining rendering and device checks.

[Phase 6](phase-6.md) adds agent access through the `cairn` CLI and local MCP: read-only vault tools, a Hermes skill, per-agent grants with Mac review and rollback for create and append proposals, [headless encrypted viewer replicas](headless.md) and local semantic retrieval. Each stage is a preview; agent replacement, move, delete, unattended approval and remote review remain outside it.

[Phase 7](phase-7.md) adds automatic whole-vault sync, background refresh, status and schedule settings, conflict choices, checkpoint retention, QR pairing, server administration and live Markdown collaboration. Versions 7.1–7.3 add WebSocket updates, persistent document history, remote selections, [device sessions](identity.md), [monitoring, quotas and recovery drills](operations.md). Physical-device validation remains open.

Later phases were built before the earlier phases' evidence gates closed. The gates in the delivery sequence below still apply: Phase 2 physical-device validation and live cloud-provider checks, the Phase 3 week of real work, the Phase 4 physical-device and independent protocol reviews, and the Phase 7 physical-device checks remain open. Automated coverage of these phases runs in `./scripts/check.sh`, `./scripts/private-sync.sh` and `./scripts/roundtrip.sh`.

## What counts as a replacement

A person can point Cairn at an existing vault, keep their folder structure and links, and switch back to Obsidian without exporting. Local use requires neither an account nor a server. Sync is a built-in option using a separate Cairn server. No particular community plugin is required for the first release.

Track three promises independently for every format. Can we **preserve** it untouched, **display** it correctly, and **edit** it safely? Opening a vault must never imply permission to reformat it. Show a compatibility report before the first edit, including unsupported file types, ambiguous paths, unavailable files and detected plugin dependencies. Never run vault-provided scripts.

[Obsidian’s storage model](https://help.obsidian.md/data-storage), [link syntax](https://help.obsidian.md/links) and [core plugin list](https://help.obsidian.md/plugins) are the starting inventory. Record the Obsidian version used for each comparison. These are targets, not claims of current support.

## Delivery sequence

| Milestone | What the user can do | Evidence required to advance |
| --- | --- | --- |
| 0 · Feasibility | Open a fixture vault from Finder or Files, edit one note, reopen it on all three Apple platforms | Pass the experiments below before committing to the editor and sync engine |
| 1 · Local alpha | Browse folders, create, edit, move, trash and restore notes, follow links, search and paste an image offline | Reopen in Obsidian, verify link targets and attachment hashes, recover after forced termination |
| 2 · Private sync alpha | Connect a Cairn server, pair a second device, sync an entire vault or a selected folder, inspect pending changes and restore a revision | Pass the [sync failure matrix](architecture.md#failure-matrix) on Mac and mobile, including a server restore |
| 3 · Daily use beta | Use Live Preview, properties, keyboard commands, daily notes, templates, multi-pane navigation and richer search | Complete a week of work on a backed-up vault, compare results in Obsidian and document remaining gaps |
| 4 · Shared vaults | Invite another person to a folder, choose viewer or editor, see live changes and revoke access | Verify membership changes offline and online, key rotation if encrypted, and isolation of unshared files |
| 5 · Broader parity | Work with graphs, Canvas, Bases and advanced workflows | Publish per-feature comparison results and unsupported cases before claiming parity |
| 6 · [Agent access](phase-6.md) | Find and cite [ranked passages](phase-6.md#phase-6e--semantic-retrieval) through the CLI and MCP, authorize and review agent edits, and [mirror a private share](headless.md) on a headless host | Verify Hermes discovery, folder isolation, unchanged fixtures and Apple-to-headless snapshot recovery. Confirm paraphrase retrieval and refresh after edits. Test conflicts, revocation and rollback before enabling writes |
| 7 · Seamless sync | Schedule vault updates, coedit shared Markdown with cursors, review conflicts, pair by QR and manage retention | Verify paired editing, fresh restores, physical-device background refresh and storage recovery |
| 8A · [Data integrity](phase-8a.md) | Edit and reopen notes without silent changes to content, links or attachments | Reproduce reports on current builds, verify fixes with regression tests and record remaining device checks |
| 8B · [Large vault performance](performance.md#phase-8b--incremental-index-updates) | Search and add notes or attachments without reprocessing unrelated links | Compare incremental results with a rebuild. Measure indexing, search, update latency and memory at 1k, 10k and 50k notes |
| 8C · [Sync performance](performance.md#phase-8c--automatic-sync) | Keep editing during automatic sync and avoid repeated work on idle polls | Measure idle and changed polls, memory, network traffic and device energy. Verify edits, recovery and revision changes against a fresh client |
| 8D · [Server reliability and storage limits](operations.md#storage-quotas) | Bound combined payload growth, monitor capacity and keep sync available during maintenance | Verify quota enforcement across shares, rollback, restore, backup under load and device access changes |
| 8E · [Production readiness](phase-8e.md) | Upgrade a paired server and keep using an existing vault across Apple devices | Rehearse rollback, compare restored data, verify background and offline sync on physical devices and complete a week of daily use |

## Phase 9 milestones

These are priorities from the [audit and acceptance plan](obsidian-parity.md#proposed-phase-9-delivery-plan). They do not close earlier release checks.

| Phase | Deliver first | Evidence required |
| --- | --- | --- |
| 9A · Long notes | Find and replace, heading outline, editable heading and list folds, comments and footnotes | Search unsaved text, undo batch replacements once, preserve caret and file bytes through folding, compare parser edge cases |
| 9B · Structured editing | Safe table cell edits, property lists, template merging and richer Markdown rendering | Compare changed ranges and rendered results in both apps. Reject clipped tables and preserve unknown YAML |
| 9C · Navigation | Aliases, mentions, link updates, tag browser, search operators and pane history | Compare destinations and search results on a shared vault. Keep links and navigation valid after moves |
| 9D · Migration | Vault report, selected preferences, attachment placement, PDFs, Canvas and Bases | Verify a zero-write opening, then round-trip targeted edits and reject unsafe rewrites |
| [9E · Advanced workflows](phase-9e.md) | Shortcut and mobile controls, selection counts, note composition, multi-cursor and Vim evaluation | Check keyboard, touch, assistive technology, undo, interruption, offline and live edits |

Run the shared core tests on Windows and Linux and build a Kotlin binding smoke test before selecting additional client shells. Measure editor portability separately. Keep community plugin execution, publishing, slides and embedded browsing as separate decisions. Preserve plugin files without running vault code.

## Phase 10A · Apple usability and visual review

Start with a disposable vault on Mac, iPhone and iPad. Follow the same tasks on each platform so the review can distinguish shared problems from layout issues specific to one device.

| Workflow | What to verify |
| --- | --- |
| Open a vault and find a note | First launch, an empty vault, search with no results and returning from a note all offer a clear next action. |
| Write and save | The keyboard leaves the caret visible. Formatting, switching modes and undo preserve the selection where appropriate. Save and sync states stay distinguishable on a narrow screen. |
| Navigate and change settings | The same actions use consistent names in menus, the command palette and settings. Keyboard focus returns to the editor after dismissing a sheet. |
| Recover from an interruption | Offline changes, conflicts and draft recovery explain what was saved locally and what still needs attention. |

Prioritize anything that hides unsaved work, blocks editing or makes the next action inaccessible. Record the platform, window size, input method and reproduction steps for each finding. Separate observations on running builds from code inspection. Recheck affected screens with large text, VoiceOver, keyboard navigation and touch. Use light and dark appearance and include iPad split view.

Keep the [production readiness checks](phase-8e.md#remaining-device-checks) open until there is physical-device and recovery evidence.

## Phase 10B · Editor experience

[Apple editor changes](phase-10b.md) add list continuation, indentation, slash commands and contextual previews for images, tables and callouts. Keep physical keyboard, input method, accessibility and compact screen checks open until verified on devices.

## Phase 10C · Workspace and navigation (in progress)

Start with [pinned tabs and reordering](phase-10c.md). Separate each document’s draft and sync state before adding a second editor. Then give panes independent navigation, route commands to the focused pane and restore adaptive layouts. Verify that switching panes, closing a window and syncing cannot displace unsaved work.

## Original engineering baseline

1. Create a synthetic vault with duplicate basenames, mixed link styles, relative URLs, nested tags, YAML comments, unknown plugin syntax, Unicode filenames, CRLF, a Canvas, a Base and binary attachments. Record hashes and expected link destinations in a test directory outside the vault.
2. Build a read-only Rust scanner and Swift file-access adapter. Open the same fixture on Mac, iPhone and iPad. Test permission loss, cloud placeholders and relaunch. A scan must change zero bytes.
3. Prototype native attributed-text editing on a long note. Verify composed input, emoji, dictation, selection, undo, VoiceOver and switching source/preview without moving the caret. Editing a single word must leave unrelated bytes intact. Benchmark a CodeMirror 6 web view only if native editing falls short.
4. Run two headless clients against a disposable Cairn server. Disconnect both, edit the same paragraph, rename the note, restart one client and reconnect in both orders. Compare text, file identity and disk contents. Repeat with an external file edit.
5. Connect the Apple prototype to that server. Demonstrate the README scenario in separate local vault copies. Record failures and architectural decisions before expanding the UI.

Use synthetic 1k and 10k note vaults for cold indexing, warm launch, search latency, peak memory, battery and reconnect traffic. Record device, OS and dataset with results. Set release thresholds from measured baselines. Test on physical mobile devices before beta.

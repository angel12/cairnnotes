# Product roadmap

## Current status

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

After the local alpha, run the core tests on Windows and Linux and build a Kotlin binding smoke test. Choose desktop shells after measuring editor portability. Avoid tying the other clients to Apple services.

## Compatibility backlog

| Area | First useful behavior | Further parity work |
| --- | --- | --- |
| Vault | Plain Markdown and attachments, external edits, multiple vaults, preserve hidden settings | Read selected Obsidian preferences with consent, configurable attachment locations, excluded paths, file recovery |
| Editor | Source and reading views, headings, lists, tasks, code, quotes, tables, undo, find and replace | Live Preview, folding, multi-cursor, Vim mode, callouts, comments, footnotes, math, diagrams and HTML with safe rendering |
| Connections | Wikilinks, Markdown links, aliases, heading and block targets, image embeds, backlinks, rename preview | Transclusion with cycle detection, outgoing and unlinked mentions, local and global graphs |
| Organization | Quick switcher, full-text search, tags, preserve YAML frontmatter | Typed property editor, nested tags, search operators and embedded queries, bookmarks, outline and history |
| Workspace | Command palette, shortcuts, tabs, Mac split panes, iPhone navigation stack, iPad sidebar and keyboard | Saved layouts, pop-out windows, personalized toolbars, themes, accessibility and shortcut customization |
| Capture | Create note from selection or share sheet, attach files and open PDFs | Daily notes, templates, unique note creator, audio, PDF annotations and deep links |
| Structured files | Preserve .canvas and .base byte-for-byte and warn on unsupported edits | [JSON Canvas](https://jsoncanvas.org/) viewer then editor, [Bases](https://help.obsidian.md/bases) views, filters and formulas with round-trip tests |
| Extensions | Retain plugin data, fenced blocks, snippets and theme files without execution | Prioritize actual workflow gaps. Evaluate an extension API separately from compatibility with third-party Obsidian JavaScript |
| Other services | Local history and Cairn sync | Evaluate publishing, slides, web viewer and import/export independently. No dependency on Obsidian hosted services |

## First engineering iteration

1. Create a synthetic vault with duplicate basenames, mixed link styles, relative URLs, nested tags, YAML comments, unknown plugin syntax, Unicode filenames, CRLF, a Canvas, a Base and binary attachments. Record hashes and expected link destinations in a test directory outside the vault.
2. Build a read-only Rust scanner and Swift file-access adapter. Open the same fixture on Mac, iPhone and iPad. Test permission loss, cloud placeholders and relaunch. A scan must change zero bytes.
3. Prototype native attributed-text editing on a long note. Verify composed input, emoji, dictation, selection, undo, VoiceOver and switching source/preview without moving the caret. Editing a single word must leave unrelated bytes intact. Benchmark a CodeMirror 6 web view only if native editing falls short.
4. Run two headless clients against a disposable Cairn server. Disconnect both, edit the same paragraph, rename the note, restart one client and reconnect in both orders. Compare text, file identity and disk contents. Repeat with an external file edit.
5. Connect the Apple prototype to that server. Demonstrate the README scenario in separate local vault copies. Record failures and architectural decisions before expanding the UI.

Use synthetic 1k and 10k note vaults for cold indexing, warm launch, search latency, peak memory, battery and reconnect traffic. Record device, OS and dataset with results. Set release thresholds from measured baselines. Test on physical mobile devices before beta.

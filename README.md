# Cairn Notes

Cairn is a local-first Markdown editor for Mac, iPhone and iPad. It opens an existing Obsidian vault as a folder and stores ordinary Markdown files and attachments. The shared Rust library handles parsing, link resolution and experimental sync. The Apple apps use SwiftUI and TextKit.

**Phase 2 · Private sync alpha.** Local editing still works without an account or server. Use **Private sync** in the vault or note menu to pair a device, review changes and sync a vault or folder. Start with a backed-up test vault. See the [setup and recovery guide](docs/private-sync.md).

## Build on Apple Silicon

Install Xcode with an iOS simulator runtime, XcodeGen, Git, Python 3 and stable Rust via rustup. Then run the following commands from the repository root.

```sh
rustup target add aarch64-apple-ios aarch64-apple-ios-sim
rustup component add clippy rustfmt
./scripts/prepare.sh
./scripts/build.sh
open build/mac/Build/Products/Debug/Cairn.app
```

Preparation generates the Swift bindings, Rust libraries and Xcode project. Repeat it after changing Rust or adding source files. Open the generated Cairn.xcodeproj and run CairnMobile on an arm64 simulator for iPhone or iPad.

## Local workflows

- **Vault options** in the sidebar opens a folder, switches back to the sample, refreshes the index, creates folders and opens Trash. Review the vault report for unavailable files, duplicate names and formats preserved without editing.
- **New note** or ⌘N accepts nested paths such as `Projects/Field trip`. Cairn creates missing directories. Search matches filenames and saved note text, including tags.
- **☰ Note options** switches between editable Source and Formatted modes. Formatted reveals Markdown on the active line. Both modes share the same text buffer. Use **Save** or ⌘S before navigating. Discard reloads the file from disk.
- **Links** and **Backlinks** navigate between notes. Tap an internal link or task marker in Formatted mode. Switch to Source to edit the syntax. Use **View tables** to inspect Markdown tables in a grid.
- **Paste image** or ordinary image paste stores a PNG beside the note and inserts an Obsidian embed. Formatted mode displays a thumbnail strip. Tap a thumbnail for a larger view. The attachment is written immediately and stays on disk if you discard the text.
- **Rename or move** previews which files need link updates. Use a vault-relative destination. Cairn keeps wikilinks that still resolve and uses the shortest unique suffix when rewriting them. Relative Markdown links to attachments move with the note. **Move to Trash** stores a note under a unique folder inside `.trash/Cairn`. Restore preserves its original path and refuses to overwrite a replacement.
- **Draft recovery** writes unsaved text to local Application Support after a 350 ms typing pause and flushes pending changes when the app becomes inactive. An abrupt exit before the checkpoint can lose recent edits. Reopen the same vault to recover after quitting. A conflicting external save produces a separate recovered copy. The vault report identifies unreadable drafts, skipped folders and interrupted moves. Cairn keeps conflicting move records as `.unresolved` files alongside the drafts so you can review missed link updates. These files contain plaintext. Maintain independent backups.

## Limits

Refresh after external edits. The search index is rebuilt in memory and ignores hidden folders. Link rewrites cover resolved inline Markdown links and wikilinks. Check ambiguous names, reference-style links, plugin expressions and links inside structured files manually. Tables are edited as Markdown. No plugin code runs. Physical-device, real cloud-provider and assistive-technology validation remain open.

**Sync sample** applies only to Welcome in the bundled sample. Interrupted updates are retried from a local journal when the sample opens. If Welcome changed externally, Cairn keeps both versions and reports the pending sync. Start `target/debug/relay` after running the checks below. The relay is loopback-only, in-memory, unencrypted and unauthenticated. It is unsuitable for personal data. Use **Private sync** for the separate encrypted service.

## Verification

Run `./scripts/check.sh` for Rust checks, two-client convergence, fixture hashes and a forced-exit local recovery test. Use the recovery directory printed at the end with `python3 scripts/obsidian.py build/recovery.<id>/Vault --local` to verify the renamed link and pasted PNG in an isolated installation profile. This optional check expects Obsidian in /Applications.

Run `./scripts/native.sh` for Mac tests or `./scripts/roundtrip.sh <simulator-UDID>` for paired Mac and mobile app-hosted tests. The latter starts the sample relay and a separate SQLite server, tests encrypted note and image exchange, and prints the output directory. Run `python3 scripts/obsidian.py build/roundtrip.<id>/Vault` to check the merged note.

See the [roadmap](docs/roadmap.md), [architecture proposal](docs/architecture.md) and [Phase 0 experiments](docs/phase-zero.md).

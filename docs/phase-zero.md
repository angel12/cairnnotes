# Phase 0 experiment log

This log records the original prototype. Phase 1 replaced the separate preview with two editable modes. See the [current editor guide](../README.md#editing-and-navigation).

## Run on an Apple Silicon Mac

Use Xcode with its iOS SDK, XcodeGen, Rust stable via rustup, Clippy and rustfmt. Install the mobile targets with `rustup target add aarch64-apple-ios aarch64-apple-ios-sim`. From the repository root run these commands in order.

```sh
./scripts/prepare.sh
./scripts/build.sh
./scripts/check.sh
open build/mac/Build/Products/Debug/Cairn.app
target/debug/relay
```

Preparation generates Swift bindings, three architecture-specific debug libraries and the Xcode project. Repeat after Rust changes. Open Cairn.xcodeproj and choose CairnMobile for an arm64 simulator. The relay runs in the foreground until Ctrl-C. It binds to localhost only. The simulator shares the Mac loopback address. A physical phone needs a different transport setup.

## Try the sample

Each installation starts with its own writable copy of Trail journal. In Welcome on Mac, change “sunrise” to “dawn” and save. On the simulator, before syncing, add a word after “lake” and save. Choose **☰ → Sync sample** on Mac, then the simulator, then Mac again. Both should show both edits. The final sync is needed because the prototype pulls only on demand.

Only the bundled Welcome note participates. Its checked-in Yrs seed gives independent installs the same document history. The relay forgets all state on exit. It has no accounts, encryption or durable acknowledgments. Use synthetic data only. The app keeps the latest sample replica separately from Markdown, without a crash-safe transaction between them.

Open vault scans a selected folder for Markdown files. Work on copies. Saves are explicit and use coordinated atomic replacement with a check against the original bytes. There is no recovery journal, autosave, file watcher or persistent permission bookmark yet. Reopen the folder to refresh its file list. Search filters filenames. Preview renders inline Markdown only. Link resolution is currently a library experiment.

## Decision record · 14 December 2026

Proceed with the local alpha using SwiftUI, native TextKit controls and the Rust library via UniFFI. Keep the native editor mounted in memory for each open note so preview can detach it without replacing its text. Keep Yrs for the next sync experiment. Its character-level updates merged concurrent edits within a line in the cases below. Use explicit recovery for ambiguous external edits. A convergent merge can still be wrong for the author.

The test server holds one document in memory. The room URL and shared seed identify it across renames. The rename experiment moves a file in the test client only. We have yet to implement identities for arbitrary files, multi-document sync, durable retry after an interrupted save, authentication or encryption.

## Reproduce the checks

From the project root, after the build steps above, run the following commands. Use the simulator identifier for each intended iPhone and iPad destination.

```sh
./scripts/check.sh
./scripts/native.sh
./scripts/roundtrip.sh <simulator-UDID>
python3 scripts/obsidian.py build/roundtrip.<run-id>/Vault
./scripts/scan.sh
```

The round-trip script starts an ephemeral relay and runs both app-hosted XCTest suites. It prints a fresh directory containing both logs and the output vault. A standalone native run skips the paired test. The Obsidian script reads the merged Welcome file, validates it against the expected fixture, and opens a temporary copy in an isolated profile with updates disabled. Its metadata check depends on Obsidian’s cache format and may need adjustment in future versions.

## Evidence

| Experiment | Observed result |
| --- | --- |
| Native clients | Mac, iPhone 18 Pro simulator and iPad Pro 11-inch simulator passed hosted tests on Apple M4, macOS 27.2.1, Xcode 27.1 and iOS 27.0 runtimes. |
| Editing | Each native text view edited a 220,000-byte CRLF note with marked Japanese input and emoji. Byte comparison, undo, accessibility label and caret checks passed. Mobile tests exercised a synthetic dictation transcript through UIKit’s plain-text fallback. |
| File access | Tested permission removal and restoration, stale contents, deleted files and symlink replacement. A failing test exposed cached file metadata. The adapter now checks fresh attributes before coordinated access. Placeholder handling passed with injected download states. All nine source fixture hashes matched. |
| Restart and rename | Each run used two separate folders. One client renamed Welcome to Dawn. The other persisted an offline edit, was killed with SIGKILL and restarted. Both reconnect orders passed with and without a subsequent external edit. Both files converged to Dawn with identical bytes and all other files unchanged. Git merge-file reported a same-line conflict in each case. |
| Mac and mobile | App-hosted native controls changed “sunrise” to “dawn” on Mac and added 🌲 after “lake” on mobile before exchanging updates. Both Mac/iPhone and Mac/iPad pairs wrote and reread the expected bytes and resolved the heading link. The test invokes the editor and file/sync APIs directly. |
| Obsidian 1.13.7 | Opened the merged note, verified the active workspace and indexed wikilink, Markdown link and nested tag. Eight content files remained byte-identical to the expected vault. Obsidian wrote its own configuration. |

One local scan run on fresh 2 KB synthetic files took 14 ms for 1,000 paths and 37 ms for 10,000 paths. Repeat scans took 23 ms and 22 ms. Filename filtering took 10 ms and 12 ms. Peak process RSS was 24.4 MB including fixture creation. These figures cover a debug Rust library and optimized Swift harness on warm filesystem caches. Full-text indexing, battery, launch and production sync costs are still unmeasured.

## Manual validation still needed

The automated checks use sandbox fixture copies. Exercise Finder and Files grants across relaunch, a real evicted cloud document, VoiceOver navigation and spoken dictation on hardware before relying on those workflows. The iPhone accessibility snapshot can verify exposed controls but cannot establish speech quality. Retest selection with actual keyboards and input methods. No physical mobile device, personal vault or live cloud account was used.

The final iPhone simulator check relaunched the app, switched to preview and returned to editing. The accessibility tree exposed the editable source only in editing mode. Both mobile runs produced identical Markdown. The Obsidian probe logged first-launch warnings about an absent window-state file and an image argument. Workspace, index and byte checks still passed.

# Linux desktop preview

Cairn on Linux is a desktop window for one local vault. The Mac, iPhone and iPad apps remain the supported editors. This shell calls the shared Rust core for scanning, links, task metadata and three-way Markdown merge. It does not reimplement that logic, and it does not link any Swift.

## What already runs on Linux

These parts of the repository already build without the Apple apps:

| Piece | Role on Linux |
| --- | --- |
| `cairn` (`src/`) | Vault scan, Markdown spans, link resolution, graph, Canvas, Bases, ink files, Yrs edits and `merge_markdown`. Linked into the Apple apps through UniFFI and also used here |
| `cairn` CLI (`agent/`) | Read-only vault tools, local MCP, semantic retrieval and a pull-only encrypted replica. See [headless replicas](headless.md) |
| `cairn-server` | Sync service, admin CLI and the account console at `/app/`. The server never sees plaintext notes |
| `apps/linux/` | This preview. A window that opens a folder and edits Markdown |

Apple-only: the SwiftUI app, TextKit editor, file coordination, Keychain, live drawing surface, camera pairing and the Xcode project. `project.yml` still compiles `apps/apple` and does not include this crate.

## Why this window

SwiftUI and TextKit cannot run on Linux. The core, the CLI and the server already can.

The window uses [egui](https://github.com/emilk/egui) through eframe and its OpenGL renderer. The session code is a library in the same crate, so file safety is tested without a display, and the workspace still has one lockfile. At run time the window needs a display and the usual X11 or Wayland libraries (`libGL`, `libxkbcommon`, and either X11 or Wayland). It does not need GTK headers to compile.

A GTK shell would sit closer to a typical Linux desktop (file portal, input methods, accessibility). The session API is the boundary for that later swap: replace the window, keep the reads and saves. This preview does not make that swap.

## Build and run

Install the toolchain named in `rust-toolchain.toml` (rustup does this on first use) and a C compiler, which the rest of the workspace already needs. The window loads OpenGL and the keyboard library when it starts. On Debian and Ubuntu those runtime packages are `libgl1`, `libxkbcommon0` and, for an X11 session, `libxkbcommon-x11-0`. Headers are not required to compile. Then, from the repository root, with a display available:

```sh
./scripts/linux.sh
target/debug/cairn-linux /path/to/vault
```

The script runs `cargo test --locked -p cairn-linux` and a debug build. The same commands by hand:

```sh
cargo test --locked -p cairn-linux
cargo build --locked -p cairn-linux
target/debug/cairn-linux /path/to/vault
```

Release:

```sh
cargo build --locked --release -p cairn-linux
target/release/cairn-linux /path/to/vault
```

`cairn-linux` with no path reopens the folder stored in `$XDG_CONFIG_HOME/cairn/last-vault`, or `~/.config/cairn/last-vault`. That file is mode `0600` and holds only the path. `cairn-linux --help` prints the usage line.

`apps/linux/cairn-notes.desktop` is a desktop entry for a `cairn-linux` binary on `PATH`. Icons already live under `assets/icons/Linux/hicolor`. Copying them into `~/.local/share/icons/hicolor` and the desktop file into `~/.local/share/applications` is optional; the build does not install them.

Open a copy of a vault. This preview has no crash drafts.

## What works

- Open a folder. A symbolic link is followed only when it is the folder you pass in. Links inside the vault are not followed.
- List Markdown notes with `cairn::scan_report`. Hidden folders such as `.obsidian` stay out of the list. Canvas files, Bases and images are preserved on disk and are not listed.
- Edit one UTF-8 note as source. CRLF bytes stay as they were when you have not changed the text. Saving an unchanged buffer does not replace the file.
- Save with the Save button or Ctrl+S. The shell re-reads the file under an advisory lock and replaces it with a same-directory rename only when the bytes still match the open. If they do not, the save is refused and the disk copy is kept.
- Discard puts the buffer back to the bytes last read.
- Reload compares the buffer with disk. When you and another writer changed different words, `cairn::merge_markdown` produces one text and you still have to save it. Overlapping edits are reported and nothing is written. Load disk version then replaces the buffer with the file.
- Create a note, including missing parent folders. An existing file is not replaced. A name with no extension gets `.md`.
- Resolve wikilinks and Markdown links with `cairn::note_links` and `cairn::resolve`. Ambiguous names stay unresolved. Attachment embeds are labeled and not opened.
- Filter note names with `cairn::link_key`, so `camp` matches `North/Camp.md`. This is a substring of the path, not the Apple quick switcher.
- Show when the core reports an open task in the buffer.

The editor uses egui's built-in font. Glyphs that font does not contain, including some emoji, draw as a placeholder. The file bytes are unchanged by that.

## What does not work yet

- Formatted editing, live preview and highlighting from `markdown_spans`
- Autosave, crash drafts and the Apple recovery journal
- Rename, move, trash and restore
- Images, paste and attachment folders
- Graph, Canvas, Bases and handwritten notes, including where the core already has functions for them
- Properties, daily notes, templates, the command palette, tabs and workspaces
- Private sync, shared folders and coediting. On Linux, a pull-only view of a private share is still the [headless replica](headless.md). This window does not open a replica or upload anything
- Refresh when another program writes the file. Use Reload
- A native file chooser, global menu bar and packaged install
- Input-method and screen-reader testing. AccessKit is not linked in this build

## Safety limits

- Notes larger than 16 MiB are not opened or written.
- Non-UTF-8 files are left untouched.
- A path has to stay inside the vault. `..`, absolute paths, backslashes, empty components, hidden components and surrounding spaces are refused.
- Symbolic links inside the vault are refused, so a save cannot write through a link to another directory.
- Hard-linked notes are listed by the scanner but not opened, so a save cannot change another name for the same inode.
- The lock taken during save is advisory. It coordinates other Cairn processes. It is not Apple file coordination.

## Tests

`cargo test --locked -p cairn-linux` covers scanning the fixture vault, link resolution, create, compare-before-replace, CRLF bytes, symbolic-link escape, hard links, non-UTF-8 and oversized files, disjoint merge, conflict, and the remembered path. Those tests do not open a window.

`cargo test --workspace --locked` on Linux includes this package together with the core, server and agent. `./scripts/check.sh` continues into Swift and is still an Apple-only script after the Rust steps. `./scripts/build.sh`, `./scripts/native.sh` and `./scripts/roundtrip.sh` need Xcode and are unchanged.

## Remaining work

1. A reading view on `markdown_spans` that does not rewrite the file.
2. Drafts and autosave that keep the compare-before-replace rule.
3. Rename, trash and restore. `scan_trash` already exists in the core. Link rewrites for a rename need the same planning the Apple app does, not a new parser.
4. Attachments, including paste.
5. Graph, Canvas and Bases by calling the existing core functions.
6. Sync. Either a Rust writer beside the Apple client, or opening a headless replica as a read-only vault. The replica must stay pull-only until that design is explicit.
7. A native file dialog, `.desktop` install and a package.
8. Whether this window stays on egui or moves to GTK once the session API has settled. Input methods and a screen reader belong in that pass.

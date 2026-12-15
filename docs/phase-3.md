# Phase 3 validation

The daily-use candidate targets macOS, iPhone and iPad. See the [user guide](../README.md) for commands, template variables and example searches.

## Automated comparison

The app-hosted test creates seven fixed dates in a temporary vault, expands a journal template, changes a checkbox property and a task, reopens each note and checks tag search and backlinks. The test also emits the synthetic Markdown from the Mac run. The comparison script accepts only the expected bytes for those dates and uses a disposable Obsidian profile.

1. Run `./scripts/prepare.sh` and `./scripts/check.sh`.
2. Run `./scripts/roundtrip.sh <simulator-UDID>` once for iPhone and once for iPad. Each run pairs the simulator with the Mac and checks encrypted exchange and a fresh restore.
3. Run `python3 scripts/obsidian.py build/roundtrip.<id>/Vault --daily` on one output directory with Obsidian installed in Applications.

Obsidian 1.13.7 opened Welcome. Its metadata cache contained all seven dates and the shared tag, and all 15 content files retained their exact bytes. This checks indexing and preservation. It does not establish visual parity or how Obsidian rewrites properties when editing.

## Real-use trial still open

Use a backed-up copy of a representative vault for seven days. Keep the baseline outside the vault. Record the app revision, device, OS, Obsidian version and any differences for each session. The generated dates above exercise the file operations in one run.

- Create a daily note each day and reopen it after saving on another device. Check dates, filenames, templates and duplicates.
- Edit properties and ordinary Markdown in both apps. Compare frontmatter, comments, task states, line endings, links and attachment hashes against the intended edits.
- Try a hardware keyboard, touch navigation, narrow and wide layouts, switching tabs with an unsaved draft and reopening after interruption.
- Search for known tags, phrases, open tasks and exclusions. Review results after moving notes and refreshing external changes.
- Test offline edits, preview sync, reconcile conflicts and restore a revision. Record any unexpected edits or inaccessible files before advancing the milestone.

## Known limits

- The property form supports simple single-line values. Edit complex YAML in Source. Lists in the form use comma-separated text.
- Highlights span a single plain text run. Nested Markdown across highlight boundaries, custom template expressions and plugins remain unsupported.
- The reference pane reads the saved index. Swap panes to edit that note. Tabs are per window, limited to eight and reset on reopening the app. Folder preferences are local to a vault path and device.
- Search covers saved notes and a subset of Obsidian operators. Refresh after external edits. The tag filter recognizes inline tags and common frontmatter tag lists.
- Physical keyboards, physical devices, real cloud providers and assistive technologies still need hands-on verification.

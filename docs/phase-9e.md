# Phase 9E · Advanced workflows

## Selection counts

Select text in a focused Markdown editor on Mac, iPhone or iPad. After a short pause the footer shows the selected word and character counts. Clear the selection to restore the whole-note word count and editor mode.

Source and formatted modes count the underlying Markdown, including punctuation and formatting markers. A word is a run of non-whitespace characters, matching the whole-note counter. Characters include spaces and line breaks. A combined emoji or an accented letter counts as one character. Remote selections do not contribute.

To check a live edit, select `red fox` and have a peer replace it with `red-fox` while preserving the selection. The count should change from two words to one and stay at seven characters. Verify that changing the selection alone does not dirty the note or add an undo step. Check the footer with VoiceOver and large text on a narrow phone.

## Keyboard and touch controls

Open **Vault options → Settings → Keyboard shortcuts**. Assign Control–Command letters to Graph, Workspaces, Canvas and Bases, To-dos, Highlight, Inline code and Outline. Pick None to release a key before assigning it elsewhere. The command palette shows current bindings. Existing Graph, Workspaces and Canvas choices carry over. Reset restores G, L, B and T and clears the three optional bindings. Standard shortcuts such as Save remain fixed.

On iPhone and iPad, **Mobile editing toolbar** in the same sheet lets you choose formatting, find, outline, properties and save actions. Turn actions on in display order. Turn one off and back on to move it to the end. Clear all to hide the bar. Reset restores bold, italic, highlight and code. Settings are local to this installation across vaults.

## Extract and merge copies

Save the active note. To extract, select text. Open **Note options → Manage note → Extract or merge a copy**. Choose the selection or append another saved Markdown note from the same folder. Enter a new name, check the preview (first 2,000 characters) and choose Create. A merge adds two line endings between sources, following the first note. The second note must have no leading YAML fence or byte order mark. An initial horizontal rule can trigger the same restriction.

The result is a new sibling file. The original files stay unchanged. Reusing an existing name can redirect links or make them ambiguous. For example, creating `Trips/Map.md` can make `[[Map]]` in `Trips/A.md` open the new copy instead of `Reference/Map.md`. Copied markup stays literal, including heading references, block IDs and relative links. Check self-links, duplicate headings and open fences. The operation does not insert a backlink, rewrite the vault or remove source content. Unsaved changes in other windows are excluded.

The app checks local share access, reserves the vault against sync and checks source bytes before publishing the staged file. Other editors can still change a source after that check. A moved or deleted parent folder is never recreated. A stale preview, existing name in that folder or draft at the destination prevents publication. An interruption can leave a hidden staging file for the usual cleanup or a complete new note. To roll back, move the copy to Trash. Normal sync and deletion settings apply. Undo in the source editor remains independent.

## Input evaluation

- **Multiple cursors** remain deferred. The native editing bridge, undo range tracking and live reconciliation currently track one local range. Replaying individual edits would shift later offsets and expose intermediate states to peers. A future prototype must group descending replacements as one undo item, remap every endpoint through concurrent edits and define which cursor owns marked input on both platforms.
- **Vim** remains deferred independently. The existing shortcut layer handles modified commands. Intercepting printable keys would also intercept input methods and accessibility input. A prototype needs a visible mode, an escape action on touch screens and tests for marked text, dictation, undo and remote edits during a pending operator. No key interception or external code runs here.

## Verification

Native tests exercise legacy keys, duplicate prevention, mobile ordering, Unicode selection, live replacement, undo, source changes, interrupted publication and Trash rollback. For device acceptance, use a disposable vault offline and paired. Check touch targets, VoiceOver reading order and large text, hardware keyboard delivery with a sheet open and closed, and composition during provider eviction. Compare source hashes before and after. Slash commands, unique notes and random navigation are separate follow-ups.

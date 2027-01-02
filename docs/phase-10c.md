# Phase 10C · Workspace and navigation

## Pinned tabs and reordering

Use **Bookmarks and workspaces** to pin the current note. The tab context menu and accessibility actions also offer Pin, Unpin, Move left and Move right. A pinned tab must be unpinned before closing it.

Pins are stored in local workspace settings for each vault. The first seven available pins occupy the leading slots. At eight tabs, opening another note replaces the leftmost unpinned tab. Moving an ordinary tab changes its position in this window. Saving a named layout records that order. Restoring a layout uses the vault’s current pins and keeps the selected note visible.

Local moves and sync renames use the same path mapping as bookmarks. Missing pins stay in settings so a temporarily unavailable file can return. Other windows pick up pins on reload. A stale window attempting to change pins reloads the current order and asks the user to retry.

## Editing two notes

In Commands, choose **Split side by side** or **Split stacked** and pick a second note. An open reference becomes the second editor. Choose **Focus other pane** (⌥⌘\) or click in the pane you want to use. Each pane keeps its own tabs and Back and Forward history. Opening the note already visible in the other pane focuses that editor.

Drag a tab to reorder it or drop it in the other pane. The tab menu and accessibility actions offer the same moves. Changes must save cleanly before moving an editor. A move between panes starts a fresh undo history. Dragging between windows is unsupported. Pins appear in both panes. **Close this pane** removes that pane’s unpinned tabs from the window and leaves the files in the vault.

Each note has its own draft and sync state. Navigation saves the note you leave. Changing vaults, restoring a layout or closing the window attempts to save both notes. Check recovery drafts if a save failed.

## Layouts

In **Bookmarks and workspaces**, use **Save panes, tabs and search** to remember the split, active pane, tab order, navigation history, search and sidebar visibility. Older layouts with a read-only reference still open. You can use a reference or a second editor at a time.

A narrow window can stack the panes. In compact layouts, use the pane picker to switch between editors. The hidden editor stays open. Widen the window to return to the saved arrangement.

## Manual verification

Use a disposable vault with three notes, a link between two of them and a checkbox. For sync checks, pair a second test device with the disposable vault. Keep a copy of the starting files.

- Type distinct text in each pane, switch focus with an external keyboard and invoke an editor command. Confirm that only the focused note changes. Follow a link and go Back. Check the other pane’s selection, scroll position and Back history.
- Open the other pane’s note from the sidebar. Check for a single editable copy. Toggle its checkbox from To-dos and confirm that the editor agrees with disk or that Cairn explains why the action is unavailable.
- Drag a tab, cancel, then repeat using VoiceOver actions. Check tab order and focus after each step. Pin a tab, close the window and reopen the vault.
- Save a layout, narrow the window or enter iPad Split View, then widen it. Check both notes and restore the saved layout. Repeat with one file moved and with an older layout containing a reference.
- While both editors have changes, interrupt a save by making one destination unavailable. Try switching vaults and closing the split. Restore access and verify that both edits are available in their original notes or in recovery. Repeat after terminating the test app.
- Edit a note on the paired device while the local pane has unsaved changes. Reconnect, review any conflicts and verify that neither version disappears. Check the other pane for unintended changes.

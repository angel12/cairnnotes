# Phase 10C · Workspace and navigation

## Pinned tabs and reordering

Use **Bookmarks and workspaces** to pin the current note. The tab context menu and accessibility actions also offer Pin, Unpin, Move left and Move right. A pinned tab must be unpinned before closing it.

Pins are stored in local workspace settings for each vault. The first seven available pins occupy the leading slots. At eight tabs, opening another note replaces the leftmost unpinned tab. Moving an ordinary tab changes its position in this window. Saving a named layout records that order. Restoring a layout uses the vault’s current pins and keeps the selected note visible.

Local moves and sync renames use the same path mapping as bookmarks. Missing pins stay in settings so a temporarily unavailable file can return. Other windows pick up pins on reload. A stale window attempting to change pins reloads the current order and asks the user to retry.

## Next implementation steps

1. **Document state.** Move pending edits, original bytes, draft recovery, rename handling and live sessions out of the window’s single editor slot. Keep one editable owner per document. Test interrupted saves and reopening a draft before adding another editor.
2. **Pane navigation.** Give each pane a stable identity, tab list, selection, history and scroll target. Route commands and keyboard shortcuts through the focused pane. Verify that Back in one pane leaves the other unchanged.
3. **Editable splits.** Add side-by-side and stacked editors. Opening an already editable note should focus its owner. Flush the affected document before navigation and all documents before vault changes. Verify two dirty notes, offline edits, incoming sync and recovery after closing a window.
4. **Adaptive layouts.** Restore splits and sidebar visibility from named layouts. Preserve the existing reference pane when loading older layouts. On compact screens keep both panes’ state while showing one at a time.
5. **Drag and drop.** Move tabs within and between panes with equivalent menu and accessibility actions. A cancelled move or failed save must leave both panes unchanged.

The current reference pane remains read-only. Physical keyboard, VoiceOver, touch and iPad split-view checks remain open.

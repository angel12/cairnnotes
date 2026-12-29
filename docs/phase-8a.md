# Phase 8A · Data integrity

Start with changes that can silently alter a note, redirect a link, remove a connection or strand an attachment. Use disposable vaults. Compare saved bytes and resolved targets after reopening.

## First four reports

The baseline at `ab29e8a` already contains these safeguards. Keep the tests when changing related code.

| Issue | Expected behavior | Existing regression |
| --- | --- | --- |
| #173 | Removing a newline while another writer appends a line cannot turn 3 into 30. Check both edit orders. | [Word boundaries](../tests/edits.rs) |
| #174 | Removing one visible wire preserves hidden edges, even with duplicate IDs. | [Wire deletion](../tests/canvas.rs) |
| #175 | Renaming to A#B.md keeps the link on the renamed file even when A.md exists. | [Rename and backlinks](../tests/apple/VaultIndexRegressionTests.swift) |
| #73 | Quitting inside the autosave delay flushes edits from all windows. | [Pending saves](../tests/apple/DraftSafetyTests.swift) exercises the flush directly. Verify actual ⌘Q separately. |

## Editing and recovery checks

| Reports | Evidence and limits |
| --- | --- |
| #163 | A delayed image embed uses the original selection only when the vault, note, editor revision and text still match. [Native tests](../tests/apple/NativeTests.swift) exercise completion after a tab round trip. If text changed or the editor is locked, read-only or composing, the paste leaves the text alone. The attachment remains on disk. |
| #165 | [Creation tests](../tests/apple/IndexUpdateTests.swift) create `notes/x.md` under an existing `Notes` folder on a case-insensitive volume and check the selection requested for the rescan. On a case-sensitive volume they check for a spelling hint and no duplicate folder. The original file-exists error was not reproduced. |
| #162 | [Reading tests](../tests/apple/ReadingFenceTests.swift) check that linked image labels navigate to the enclosing vault note and fragment. Reading view uses alt text or the destination name. It does not open external URLs. |
| #82, #154 | [Link tests](../tests/links.rs) cover escaped and entity-encoded inline destinations. Reference-style links remain a manual check after renames. [Vault tests](../tests/apple/VaultTests.swift) cover foreground refresh with unsaved edits. |
| #176, #179 | [Ink tests](../src/ink.rs) check opposite page expansions and escaped extension keys. |
| #177, #184 | [Bases tests](../src/bases.rs) check missing values and large integer ordering. [Markdown tests](../tests/markdown.rs) check inline labels and clipping. |
| #178, #182 | [Index regressions](../tests/apple/VaultIndexRegressionTests.swift) cover draft archival after refresh and backlinks after asset creation. |
| #180, #181 | Mac hit tests check masked gaps. [Collaboration tests](../tests/apple/InkTogetherTests.swift) check redo previews and truncated participant names. |
| #183, #185 | [Template tests](../tests/apple/TemplateSyncTests.swift) cover refresh and rename. [Mac paste tests](../tests/apple/MacPasteTests.swift) cover image-only menu validation. |

## Device checks still to run

For #163, paste a large image into note A, switch to B, then reopen A before conversion completes. Verify that the reopened A gets exactly one embed and B stays unchanged. Save, reopen and check that the embed resolves to the saved image. Repeat while staying in B. In that case only the attachment should be saved.

## Triage snapshot

The 58 issues open at the baseline are grouped by the next check they need. The groups are a routing list. Open status alone does not establish that a bug still reproduces. Compare the audit fixes in [#212](https://github.com/angel12/cairnnotes/pull/212) and recovery changes in [#213](https://github.com/angel12/cairnnotes/pull/213) before making further edits.

- **Priority regression checks** — [#73](https://github.com/angel12/cairnnotes/issues/73), [#173](https://github.com/angel12/cairnnotes/issues/173), [#174](https://github.com/angel12/cairnnotes/issues/174), [#175](https://github.com/angel12/cairnnotes/issues/175)
- **Image paste after tab changes** — [#163](https://github.com/angel12/cairnnotes/issues/163)
- **Editing, links, drawing, file access and refresh** — [#82](https://github.com/angel12/cairnnotes/issues/82), [#154](https://github.com/angel12/cairnnotes/issues/154), [#162](https://github.com/angel12/cairnnotes/issues/162), [#165](https://github.com/angel12/cairnnotes/issues/165), [#176](https://github.com/angel12/cairnnotes/issues/176), [#177](https://github.com/angel12/cairnnotes/issues/177), [#178](https://github.com/angel12/cairnnotes/issues/178), [#179](https://github.com/angel12/cairnnotes/issues/179), [#180](https://github.com/angel12/cairnnotes/issues/180), [#181](https://github.com/angel12/cairnnotes/issues/181), [#182](https://github.com/angel12/cairnnotes/issues/182), [#183](https://github.com/angel12/cairnnotes/issues/183), [#184](https://github.com/angel12/cairnnotes/issues/184), [#185](https://github.com/angel12/cairnnotes/issues/185)
- **Device access, server behavior and agent results** — [#69](https://github.com/angel12/cairnnotes/issues/69), [#93](https://github.com/angel12/cairnnotes/issues/93), [#104](https://github.com/angel12/cairnnotes/issues/104), [#149](https://github.com/angel12/cairnnotes/issues/149), [#150](https://github.com/angel12/cairnnotes/issues/150), [#164](https://github.com/angel12/cairnnotes/issues/164), [#186](https://github.com/angel12/cairnnotes/issues/186), [#187](https://github.com/angel12/cairnnotes/issues/187), [#188](https://github.com/angel12/cairnnotes/issues/188), [#189](https://github.com/angel12/cairnnotes/issues/189), [#190](https://github.com/angel12/cairnnotes/issues/190), [#191](https://github.com/angel12/cairnnotes/issues/191)
- **Performance and capacity** — [#81](https://github.com/angel12/cairnnotes/issues/81), [#91](https://github.com/angel12/cairnnotes/issues/91), [#92](https://github.com/angel12/cairnnotes/issues/92), [#115](https://github.com/angel12/cairnnotes/issues/115), [#121](https://github.com/angel12/cairnnotes/issues/121), [#125](https://github.com/angel12/cairnnotes/issues/125), [#197](https://github.com/angel12/cairnnotes/issues/197)
- **Release checks, coverage and documentation** — [#77](https://github.com/angel12/cairnnotes/issues/77), [#131](https://github.com/angel12/cairnnotes/issues/131), [#132](https://github.com/angel12/cairnnotes/issues/132), [#134](https://github.com/angel12/cairnnotes/issues/134), [#135](https://github.com/angel12/cairnnotes/issues/135), [#192](https://github.com/angel12/cairnnotes/issues/192), [#193](https://github.com/angel12/cairnnotes/issues/193), [#194](https://github.com/angel12/cairnnotes/issues/194), [#195](https://github.com/angel12/cairnnotes/issues/195), [#196](https://github.com/angel12/cairnnotes/issues/196), [#198](https://github.com/angel12/cairnnotes/issues/198)
- **Code and fixture cleanup** — [#199](https://github.com/angel12/cairnnotes/issues/199), [#200](https://github.com/angel12/cairnnotes/issues/200), [#201](https://github.com/angel12/cairnnotes/issues/201), [#202](https://github.com/angel12/cairnnotes/issues/202), [#203](https://github.com/angel12/cairnnotes/issues/203), [#204](https://github.com/angel12/cairnnotes/issues/204), [#205](https://github.com/angel12/cairnnotes/issues/205), [#206](https://github.com/angel12/cairnnotes/issues/206), [#207](https://github.com/angel12/cairnnotes/issues/207)

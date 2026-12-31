# Phase 10A · Apple usability and visual review

This review covers the main Apple screens. The tables distinguish the original observations from the changes made in response. See [coverage](#coverage) for what has not been checked.

## How evidence is labelled

| Label | Meaning |
| --- | --- |
| **Observed** | Seen or measured in a running build on the iPhone 18 Pro or iPad (834 × 1210 points, portrait) simulator, iOS 27.0 |
| **Rendered** | A Mac view drawn off screen inside the test host. Shows layout and color, not window behavior |
| **Code** | Read from source and not reproduced |

No physical device was used. The final automated run used Mac and iPhone. The iPad and interactive checks were not repeated after the follow-up changes. The simulators ran a separate copy of the app (`com.cairnnotes.phase10a`) with only the bundled sample vault.

## Initial changes

| # | Finding | Evidence | Change |
| --- | --- | --- | --- |
| 1 | The mobile editing toolbar used long text buttons. Two and a half of the four defaults fit on iPhone, and Inline code was off screen on both devices. | Observed | Icons with the same spoken names and a long-press large-content label. All four defaults fit. Settings shows each icon beside its name. |
| 2 | Tab controls were far below the 44-point touch minimum: Back 12.7 × 17.3, Close 10 × 10. | Observed, measured | Back, Forward, tab, Close and toolbar targets now measure at least 44 × 44 on iPhone. Mac keeps its compact size. |
| 3 | System teal text on white is roughly 2:1. It was used for links, buttons and menu icons. | Observed, calculated | A deeper teal in light appearance, above 4.5:1 on white and grouped backgrounds. Dark appearance is unchanged. A test checks both. |
| 4 | Theme, keyboard shortcuts and toolbar choices were inside a sheet titled Workspaces. | Observed | A separate Settings sheet on iPhone and iPad, opened from Vault options or the command palette. Mac uses the standard Settings window (⌘,). Saved preferences keep their keys. |
| 5 | The note menu was one flat list of about 25 actions, most of them below the fold. | Observed | Editing and reading actions stay at the top level. The rest are under Insert, Go to and Manage note. |
| 6 | Reading view printed `[[North/Camp#Map\|North camp]]` as source, and Markdown links to notes did nothing when tapped. | Observed, code | Resolved note links show their label and open the note. Missing links and code keep their source. Ambiguous note links offer a choice. |
| 7 | A new user landed in the sample vault with no visible way to open their own folder. | Observed | The sidebar offers **Open your notes folder…** until the first vault is opened. |
| 8 | At accessibility text sizes the footer wrapped to “Format-ted” and squeezed the save state. | Observed | The save state and word count stay on one line. The mode label is hidden at those sizes and remains in the note menu. |
| 9 | One sheet had two names (“Daily notes and templates” and “Capture and attachments…”) and its title was cut off on iPhone. Another opened as “Workspaces” from “Bookmarks and workspaces…”. | Observed | Each sheet has the same name in the menu, palette and title. Titles fit on iPhone. |
| 10 | In the Capture and Bookmarks sheets, help text looked like editable rows, and an empty Bookmarks section said nothing. | Observed | Help text moved to section footers. Bookmarks explains how to add one when no note is open. |

### Design decisions

- **The menu ignores background refreshes.** Sync polls and vault checks publish every few seconds. The first version of the grouped menu was rebuilt each time, which closed an open submenu after about three seconds. The menu now rebuilds only when something it displays changes. When adding a conditional item, add its condition to `NoteMenuState` in [Cairn.swift](../apps/apple/Cairn.swift), or the item can go stale.
- **Actions still check live state** when chosen. Grouping did not change any guard on saving, moving, syncing or deleting.
- **Toolbar icons stop growing at the first accessibility size** so the bar does not crowd out the note. Long press shows the large label.

## Follow-up changes

The evidence column describes how the original problem was found. The device observations below predate these changes.

| Area | Evidence | What to check in the updated build |
| --- | --- | --- |
| Local images | Observed | Put `![[Flag.png]]` on its own line. Reading view uses the bounded local photo loader. Missing images keep their source. Inline images and remote downloads are outside this change. |
| Ambiguous notes | Observed | Link to `[[Camp#Map]]` from outside two folders containing Camp.md. Reading view offers the matching paths and carries the heading to the chosen note. |
| Dynamic Type | Observed | Change text size while editing. Formatted mode refreshes the whole note, including unchanged paragraphs, without reloading the buffer. Check selection, folds and undo on device. |
| Private sync | Observed unpaired on iPad, paired flow inspected in code | Status, errors and preview come first. Review changes jumps to conflicts and the plan. Schedule and revision history open separately. Done uses the confirmation position. |
| Vault options | Observed | Switching and Settings come before Go to and Maintenance. On mobile the menu ignores unrelated updates. Vault options flags sync problems. Check progress in the note footer or Private sync → Status. |
| Welcome | Observed | A first launch still opens Welcome. The folder button opens the picker directly. |
| Sidebar | Observed on iPad | Open a nested note through the quick switcher. Returning to the sidebar reveals its parent folders and scrolls to the selection. |
| Tables | Observed | An aliased wikilink alone no longer shows Tables. Detection waits for a pause in typing. |
| Trash | Code | Rows separate the filename and folder. The date comes from the enclosing trash directory when available and can change if that directory is copied. |
| Find and reference controls | Observed in Find, code for reference | Mobile buttons have a 44-point minimum. Check the controls on a narrow phone. |
| Help | Observed and code | Account and sync instructions appear in section footers. |
| Canvas and Bases | Observed | Existing files precede the expandable creation form. |
| Button contrast | Code | Apply reviewed changes uses white text on a dark teal fill in both appearances. |

## Coverage

| Area | iPhone | iPad | Mac |
| --- | --- | --- | --- |
| First launch and sidebar | Observed | Observed | Code |
| Editor, toolbar, footer | Observed, light, dark and large text | Observed, light | Rendered |
| Note menu and submenus | Observed | Observed | Code |
| Settings | Observed | Code | Rendered |
| Bookmarks and workspaces | Observed | Observed | Rendered |
| Reading view | Observed | Observed, link followed | Rendered |
| Quick switcher, new note, capture, to-dos, graph, Canvas and Bases list | Observed before the changes. Capture also after | Code | Code |
| Private sync | Code | Observed unpaired | Code |
| Search results, tags, outline, tables, properties, history, trash, report, account, Canvas editor, drawing editor, AI Agents | Code or not reviewed | Code or not reviewed | Code or not reviewed |

Not checked:

- Physical devices, touch feel, and anything needing the camera, microphone or Apple Pencil.
- VoiceOver speech and order. Labels were read from the accessibility tree only.
- Hardware keyboard focus, including whether focus returns to the editor after closing a sheet.
- Settings opened from the iPad command palette. The simulator tool timed out twice.
- iPad split view, landscape and narrow windows. iPhone landscape.
- The software keyboard covering the caret or toolbar.
- The Mac app as a live window: menus, ⌘, and focus. Screen capture was not permitted for the process running this review.
- Offline, conflict and draft recovery messages on screen. Large vaults and long names.
- Accessibility text sizes outside the vault list and editor.

## Verification

The repository check (`scripts/check.sh`) passed after removing three existing force unwraps in editor settings and sidebar insertion. It covered 272 passing Rust tests with two ignored, agent and private sync checks, fixture hashes and local recovery.

The paired check (`scripts/roundtrip.sh`) runs the Mac and iPhone simulator suites with a disposable loopback relay and test credentials.

| Run | Source | Mac | iPhone simulator |
| --- | --- | --- | --- |
| 1 | Before the note menu was made steady during background refreshes | Passed | Passed |
| 2 | After submenu fix | Passed, 277 tests | Failed. `SyncTests.testVaultSync` missed its polling limit. The other tests passed, with `testDictationResult` skipped |
| 3 | After submenu fix | Failed. Two tests had no iPhone peer | Stopped by the system keyboard watchdog |
| 4 | After submenu fix | Failed. Five sync and peer tests timed out | Started after the Mac tests had finished and was interrupted at 37 passes |
| 5 | After the footnote menu and safety fixes | 277 passed, restore passed | 278 passed, dictation skipped, restore passed |
| 6 | After the follow-up changes | 278 passed, restore passed | 279 passed, dictation skipped, restore passed |
| 7 | First council fixes | New nested emphasis check failed | Same failure |
| 8 | Parse link labels separately and preserve outer emphasis | 278 passed, restore passed | 279 passed, dictation skipped, restore passed |
| 9 | Styled image labels and sync attention indicator | 279 passed, restore passed | 280 passed, dictation skipped, restore passed |
| 10 | Literal code in link labels and disconnect warning reset | 279 passed, restore passed | 280 passed, dictation skipped, restore passed |
| 11 | Highlights after code and per-folder sync warnings | 280 passed, restore passed | 281 passed, dictation skipped, restore passed |
| 12 | Highlights wrapping code and following escaped markers | 281 passed, restore passed | 282 passed, dictation skipped, restore passed |
| 13 | Escaped text and inline code in indented labels | 281 passed, restore passed | 282 passed, dictation skipped, restore passed |

Load averages were 50 to 160 on a 10-core Mac, and swap was nearly full when checked after run 4. The cause of those timeouts is unconfirmed. `testVaultSync` also failed on Mac in run 4 with the source that passed in run 2.

- New tests cover accent and button contrast in both appearances, distinct toolbar icons, note links, ambiguous targets and image embeds.
- On the iPhone simulator, Bold and Highlight from the new toolbar edited a sample note and it autosaved.
- Insert on iPhone and Go to on iPad stayed open for 14 seconds with background refreshes running.

To repeat the checks, open the sample vault, choose **Note options → Go to** and wait ten seconds. The submenu should stay open. Open **Welcome** in Reading view and choose **North camp**. The note should open at its Map heading.

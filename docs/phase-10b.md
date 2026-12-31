# Phase 10B · Editing Markdown on Apple devices

In **Formatted** mode the native text view keeps the Markdown editable. The controls below it follow the caret and use unsaved text. Switching to **Source** turns off smart Return, Tab handling, slash suggestions and block previews.

## Writing

- Press Return after a list item to continue it, or inside the text to split it. Numbered lists advance one number and tasks start unchecked. Later items keep their numbers. Press Return on an empty item to remove the marker and indentation. A quote prefix stays in place.
- Use Tab or Shift-Tab on a list item or selection to shift whole lines. **Indent** adds two spaces. **Outdent** removes up to two spaces or one leading tab. These explicit commands also work in Source mode from Commands or the customizable iPhone and iPad toolbar.
- Type `/` at the beginning of an otherwise empty line, then type part of a command name. Tap a suggestion or press Tab to accept the first visible match. Dismissing the suggestions leaves the text alone. Try `/task`, `/callout`, `/code` and `/table`. The other choices are heading, bullet, numbered, quote and divider.

## Previewing a block

Move the caret onto a local image embed, table or callout. A preview appears below the editor after a short pause. On a blank line, the preceding line takes priority over the next. The preview does not replace any text or change undo history.

- Image previews use the nearest resolvable local image on the line. Remote images are never fetched. An image may also appear in the attachment strip.
- Tables highlight the active row and show up to 12 body rows and 12 columns. Open Tables to edit supported tables in the note. Existing restrictions on nested tables still apply.
- Callouts appear expanded with a shortened body for long quotes. Nested quotes stay literal. Use Reading view for navigation.
- Block previews are disabled above two million UTF-16 code units. This is a contextual preview, not full page layout.

## Verification

The Apple suites exercise native edits, list continuation and undo, slash and indentation ranges, local images, tables and callouts. For a manual check, edit a task in a shared note, undo, insert a table with Tab, then reopen the saved note on another device. Compare Source and Reading with the preview. Check physical keyboards, composition, VoiceOver and caret visibility above the software keyboard on compact screens separately.

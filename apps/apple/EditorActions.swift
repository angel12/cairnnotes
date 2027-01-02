import SwiftUI
import UniformTypeIdentifiers

private let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

#if os(macOS)
  final class CairnTextView: NSTextView {
    var pasteImage: ((Data) -> Void)?
    var activate: ((Int) -> Bool)?
    /// The pane holding this editor takes the window's commands once it has the keyboard.
    var onFocus: (() -> Void)?
    var focusRevision = 0
    @discardableResult override func becomeFirstResponder() -> Bool {
      let accepted = super.becomeFirstResponder()
      // Wait for the responder change, and any view update it is part of, to finish.
      if accepted { reportFocusAfterUpdate() }
      return accepted
    }
    /// Keep lines at a comfortable reading length on wide windows.
    static let readableWidth: CGFloat = 720
    var hasKeyboard: Bool { window?.firstResponder === self }
    func takeKeyboard() { window?.makeFirstResponder(self) }
    func releaseKeyboard() { if hasKeyboard { window?.makeFirstResponder(nil) } }
    override func setFrameSize(_ newSize: NSSize) {
      super.setFrameSize(newSize)
      let side = max(28, (newSize.width - Self.readableWidth) / 2)
      if abs(textContainerInset.width - side) > 0.5 {
        textContainerInset = NSSize(width: side, height: 28)
      }
    }
    var imagePasteboard: NSPasteboard = .general

    var canPasteImage: Bool {
      isEditable && pasteImage != nil && imagePasteboard.availableType(from: [.png, .tiff]) != nil
    }

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
      (menuItem.action == #selector(paste(_:)) && canPasteImage) || super.validateMenuItem(menuItem)
    }
    override func paste(_ sender: Any?) {
      guard isEditable else { return }
      if let pasteImage, let bytes = Self.clipboardImage(from: imagePasteboard) {
        pasteImage(bytes)
        return
      }
      super.paste(sender)
    }
    /// PNG or TIFF bytes. `pngData` converts them off the main actor (#121).
    static func clipboardImage(from board: NSPasteboard = .general) -> Data? {
      return board.data(forType: .png) ?? board.data(forType: .tiff)
    }
    nonisolated static func pngData(_ bytes: Data) -> Data? {
      if bytes.starts(with: pngSignature) { return bytes }
      return NSBitmapImageRep(data: bytes)?.representation(using: .png, properties: [:])
    }
    override func mouseDown(with event: NSEvent) {
      onFocus?()
      let point = convert(event.locationInWindow, from: nil)
      if event.clickCount == 1 && !event.modifierFlags.contains(.option)
        && activate?(characterIndexForInsertion(at: point)) == true
      {
        return
      }
      super.mouseDown(with: event)
    }
  }
#else
  final class CairnTextView: UITextView {
    var insertingLiteral = false

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
      if presses.count == 1, let key = presses.first?.key, key.keyCode == .keyboardTab,
        key.modifierFlags.intersection([.command, .control, .alternate]).isEmpty,
        let coordinator = delegate as? SourceEditor.Delegate,
        coordinator.session.indentLines(outdent: key.modifierFlags.contains(.shift), keyboard: true)
      {
        return
      }
      super.pressesBegan(presses, with: event)
    }

    // UIKit can send keyboard input directly through UIKeyInput without
    // asking the delegate first. Both paths use the same checked edit.
    override func insertText(_ text: String) {
      if text == "\n", !insertingLiteral,
        let coordinator = delegate as? SourceEditor.Delegate,
        coordinator.session.continueList(at: selectedRange)
      {
        return
      }
      super.insertText(text)
    }

    var pasteImage: ((Data) -> Void)?
    var activate: ((Int) -> Bool)?
    /// The pane holding this editor takes the window's commands once it has the keyboard.
    var onFocus: (() -> Void)?
    var focusRevision = 0
    @discardableResult override func becomeFirstResponder() -> Bool {
      let accepted = super.becomeFirstResponder()
      // Wait for the responder change, and any view update it is part of, to finish.
      if accepted { reportFocusAfterUpdate() }
      return accepted
    }
    static let readableWidth: CGFloat = 700
    var hasKeyboard: Bool { isFirstResponder }
    func takeKeyboard() { becomeFirstResponder() }
    func releaseKeyboard() { if hasKeyboard { resignFirstResponder() } }
    override func layoutSubviews() {
      super.layoutSubviews()
      let side = max(16, (bounds.width - Self.readableWidth) / 2)
      if abs(textContainerInset.left - side) > 0.5 {
        textContainerInset = UIEdgeInsets(top: 20, left: side, bottom: 32, right: side)
      }
    }
    /// PNG bytes, or another image format that `pngData` converts off the main
    /// actor (#121).
    static func clipboardImage() -> Data? {
      let board = UIPasteboard.general
      if let png = board.data(forPasteboardType: "public.png") { return png }
      for type in board.types where UTType(type)?.conforms(to: .image) == true {
        if let bytes = board.data(forPasteboardType: type), UIImage(data: bytes) != nil {
          return bytes
        }
      }
      return board.image?.pngData()
    }
    nonisolated static func pngData(_ bytes: Data) -> Data? {
      if bytes.starts(with: pngSignature) { return bytes }
      return UIImage(data: bytes)?.pngData()
    }
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
      if action == #selector(paste(_:)), isEditable, UIPasteboard.general.hasImages { return true }
      return super.canPerformAction(action, withSender: sender)
    }
    override func paste(_ sender: Any?) {
      if let pasteImage, UIPasteboard.general.hasImages, let bytes = Self.clipboardImage() {
        pasteImage(bytes)
        return
      }
      insertingLiteral = true
      defer { insertingLiteral = false }
      super.paste(sender)
    }
    @objc func hitNote(_ tap: UITapGestureRecognizer) {
      handleNoteTap(at: tap.location(in: self))
    }

    func handleNoteTap(at point: CGPoint) {
      onFocus?()
      let position = closestPosition(to: point)
      if let position, activate?(offset(from: beginningOfDocument, to: position)) == true {
        return
      }
      // Our tap recognizer can win over UIKit's selection gesture. An empty
      // document still needs keyboard focus even when hit testing finds no text.
      guard isEditable, !isFirstResponder else { return }
      if let position {
        selectedTextRange = textRange(from: position, to: position)
      }
      becomeFirstResponder()
    }
  }
#endif

extension CairnTextView {
  fileprivate func reportFocusAfterUpdate() {
    let revision = focusRevision
    DispatchQueue.main.async { [weak self] in
      guard let self, focusRevision == revision, hasKeyboard else { return }
      onFocus?()
    }
  }
}

extension EditorSession {
  func insert(_ text: String, at range: NSRange? = nil) {
    #if os(macOS)
      view.insertText(text, replacementRange: range ?? view.selectedRange())
    #else
      let previous = view.insertingLiteral
      view.insertingLiteral = true
      defer { view.insertingLiteral = previous }
      if let range { view.selectedRange = range }
      view.insertText(text)
    #endif
  }
  func reveal(_ fragment: String, in text: String) {
    let name = fragment.removingPercentEncoding ?? fragment
    if !name.hasPrefix("^") {
      if let heading = noteStructure(source: text).first(where: {
        $0.kind == .heading && $0.label.caseInsensitiveCompare(name) == .orderedSame
      }) {
        reveal(NSRange(location: Int(heading.start), length: Int(heading.body - heading.start)))
      }
      return
    }
    let ns = text as NSString
    var result: NSRange?
    ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: .byLines) {
      line, range, _, stop in
      guard let line else { return }
      if line.hasSuffix(name) {
        result = range
        stop.pointee = true
      }
    }
    if let result { reveal(result) }
  }
  func reveal(_ target: NSRange) {
    let result = Self.clamp(target, to: liveLength)
    expandFolds(at: result)
    #if os(macOS)
      view.setSelectedRange(result)
    #else
      view.selectedRange = result
    #endif
    view.scrollRangeToVisible(result)
  }
}

struct LocalImage: View {
  let disk: VaultDisk
  let path: String
  @State private var image: Image?
  var body: some View {
    Group {
      if let image {
        image.resizable().scaledToFit().accessibilityLabel(path)
      } else {
        Label(path, systemImage: "photo")
      }
    }.task(id: path) {
      let data = await Task.detached { [disk, path] in try? disk.file(path).read() }.value
      guard let data else { return }
      #if os(macOS)
        image = NSImage(data: data).map { Image(nsImage: $0) }
      #else
        image = UIImage(data: data).map { Image(uiImage: $0) }
      #endif
    }
  }
}

struct TableSheet: Identifiable {
  let id = UUID()
  let source: String
  let result: MarkdownTables
}

struct TableEdit {
  let source: String
  let range: NSRange
  let value: String

  init(source: String, patch: TableCellSource) {
    self.source = source
    range = NSRange(location: Int(patch.start), length: Int(patch.length))
    value = patch.text
  }

  init?(source: String, cell: TableCellSource, value: String, table: Int, row: Int, column: Int) {
    let range = NSRange(location: Int(cell.start), length: Int(cell.length))
    guard validTableCell(text: value), Range(range, in: source) != nil,
      !cell.text.utf8.elementsEqual(value.utf8)
    else { return nil }
    let updated = (source as NSString).replacingCharacters(in: range, with: value)
    // Reject changes that make this cell disappear or change the grid.
    guard
      let next = markdownTableCell(
        source: updated, table: UInt32(table),
        row: UInt32(row), column: UInt32(column)), next.text.utf8.elementsEqual(value.utf8)
    else { return nil }
    self.source = source
    self.range = range
    self.value = value
  }

  @MainActor func apply(to editor: EditorSession) -> Bool {
    guard editor.view.isEditable, !editor.liveComposing,
      source.utf8.elementsEqual(editor.liveText.utf8)
    else { return false }
    #if os(macOS)
      guard editor.view.window?.makeFirstResponder(editor.view) == true else { return false }
      editor.view.breakUndoCoalescing()
    #else
      guard editor.view.becomeFirstResponder() else { return false }
    #endif
    editor.expandFolds(at: range)
    editor.insert(value, at: range)
    #if os(macOS)
      editor.view.breakUndoCoalescing()
    #endif
    return true
  }
}

struct TableViewer: View {
  let sheet: TableSheet
  let apply: (TableEdit) -> Bool
  @Environment(\.dismiss) private var dismiss
  @State private var selected: (table: Int, row: Int, column: Int, cell: TableCellSource)?
  @State private var value = ""
  @State private var message: String?
  @State private var removingColumn: Bool?
  private var tables: [[[String]]] { sheet.result.tables }

  var body: some View {
    NavigationStack {
      VStack(alignment: .leading) {
        if let selected {
          Form {
            Section(
              "Table \(selected.table + 1) · Row \(selected.row + 1) · Column \(selected.column + 1)"
            ) {
              TextField("Cell Markdown", text: $value, axis: .vertical)
                .font(.body.monospaced()).lineLimit(2...8)
                .autocorrectionDisabled()
                #if os(iOS)
                  .textInputAutocapitalization(.never)
                #endif
              Text(
                verbatim:
                  "Escape pipes as \\|, including in link labels. Clear the field to empty the cell."
              )
              .font(.caption).foregroundStyle(.secondary)
            }
            Section("Structure") {
              Menu("Row", systemImage: "rectangle.split.1x2") {
                if selected.row > 0 {
                  Button("Insert above") { change(false, .insertBefore) }
                  Button("Move up") { change(false, .moveEarlier) }.disabled(selected.row == 1)
                  Button("Move down") { change(false, .moveLater) }
                    .disabled(selected.row + 1 == tables[selected.table].count)
                  Button("Remove row", role: .destructive) { removingColumn = false }
                    .disabled(tables[selected.table].count <= 2)
                }
                Button("Insert below") { change(false, .insertAfter) }
              }
              Menu("Column", systemImage: "rectangle.split.2x1") {
                Button("Insert left") { change(true, .insertBefore) }
                Button("Insert right") { change(true, .insertAfter) }
                Button("Move left") { change(true, .moveEarlier) }.disabled(selected.column == 0)
                Button("Move right") { change(true, .moveLater) }
                  .disabled(selected.column + 1 == tables[selected.table][0].count)
                Button("Remove column", role: .destructive) { removingColumn = true }
                  .disabled(tables[selected.table][0].count == 1)
              }
            }.disabled(!value.utf8.elementsEqual(selected.cell.text.utf8))
              .confirmationDialog(
                "Remove the entire " + (removingColumn == true ? "column?" : "row?"),
                isPresented: Binding(
                  get: { removingColumn != nil }, set: { if !$0 { removingColumn = nil } }),
                titleVisibility: .visible, presenting: removingColumn
              ) { column in
                Button("Remove", role: .destructive) { change(column, .remove) }
              }
            if let message { Text(message).foregroundStyle(.red) }
          }.formStyle(.grouped)
        } else {
          Text(message ?? sheet.result.notices.first ?? "Select a cell to edit its Markdown.")
            .font(.callout).foregroundStyle(.secondary).padding(.horizontal)
          grid
        }
      }
      .navigationTitle(selected == nil ? "Tables" : "Edit cell")
      .toolbar {
        if let target = selected {
          ToolbarItem(placement: .cancellationAction) {
            Button("Cancel") {
              selected = nil
              message = nil
            }
          }
          ToolbarItem(placement: .confirmationAction) {
            Button("Apply") {
              guard
                let edit = TableEdit(
                  source: sheet.source, cell: target.cell, value: value,
                  table: target.table, row: target.row, column: target.column)
              else {
                message =
                  "Use one line without outer spaces, unescaped pipes or comment markers. For other changes, edit the note in Source."
                return
              }
              guard apply(edit) else {
                message = "The note changed. Copy your edit, then reopen Tables to try again."
                return
              }
              dismiss()
            }.disabled(value.utf8.elementsEqual(target.cell.text.utf8))
          }
        } else {
          ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
        }
      }
    }.frame(minWidth: 300, minHeight: 300)
      .interactiveDismissDisabled(selected != nil)
  }

  private func change(_ column: Bool, _ action: TableAction) {
    guard let target = selected,
      let patch = markdownTableChange(
        source: sheet.source, table: UInt32(target.table),
        byColumn: column, index: UInt32(column ? target.column : target.row), action: action)
    else {
      message = "This change would leave the table unchanged or exceed the editable limits."
      return
    }
    guard apply(TableEdit(source: sheet.source, patch: patch)) else {
      message = "The note changed. Reopen Tables to try again."
      return
    }
    dismiss()
  }

  private var grid: some View {
    ScrollView([.horizontal, .vertical]) {
      VStack(alignment: .leading, spacing: 22) {
        ForEach(tables.indices, id: \.self) { table in
          let rows = tables[table]
          Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
            ForEach(rows.indices, id: \.self) { row in
              GridRow {
                ForEach(rows[row].indices, id: \.self) { column in
                  Button {
                    guard sheet.result.notices.isEmpty else {
                      message = "The preview is incomplete. Edit this table in Source."
                      return
                    }
                    guard
                      let cell = markdownTableCell(
                        source: sheet.source, table: UInt32(table),
                        row: UInt32(row), column: UInt32(column))
                    else {
                      message = "This table is read-only. Edit it in Source."
                      return
                    }
                    message = nil
                    value = cell.text
                    selected = (table, row, column, cell)
                  } label: {
                    Text(verbatim: rows[row][column]).fontWeight(row == 0 ? .semibold : .regular)
                      .padding(10).frame(
                        minWidth: 44, maxWidth: .infinity, minHeight: 44, alignment: .leading
                      )
                      .contentShape(Rectangle())
                  }.buttonStyle(.plain)
                    .accessibilityLabel(
                      "Row \(row + 1), column \(column + 1), \(rows[row][column])"
                    )
                    .contextMenu {
                      Button("Copy cell") {
                        #if os(macOS)
                          NSPasteboard.general.clearContents()
                          NSPasteboard.general.setString(rows[row][column], forType: .string)
                        #else
                          UIPasteboard.general.string = rows[row][column]
                        #endif
                      }
                    }
                }
              }.background(
                row == 0
                  ? Color.teal.opacity(0.15)
                  : row.isMultiple(of: 2) ? Color.secondary.opacity(0.06) : Color.clear)
            }
          }.overlay(RoundedRectangle(cornerRadius: 6).stroke(.secondary.opacity(0.25)))
        }
      }.padding()
    }
  }
}

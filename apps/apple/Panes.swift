import SwiftUI

extension Library {
  func trackTab(_ path: String?) {
    guard let path, !tabs.contains(path) else { return }
    if tabs.count >= 8 { tabs.removeFirst() }
    tabs.append(path)
  }

  func closeTab(_ path: String) {
    guard !locked, let i = tabs.firstIndex(of: path) else { return }
    if selection == path {
      let next = tabs.indices.contains(i + 1) ? tabs[i + 1] : tabs.prefix(i).last
      guard select(next) else { return }
      search = ""
      anchor = nil
    }
    tabs.remove(at: i)
  }

  func cycleTab(_ delta: Int) {
    guard !locked, let selection, let i = tabs.firstIndex(of: selection) else { return }
    navigate(tabs[(i + tabs.count + delta) % tabs.count])
  }

  func swapPanes() {
    guard !locked, let path = reference, let selection else { return }
    navigate(path)
    if self.selection == path { reference = selection }
  }
}

struct NoteTabs: View {
  @ObservedObject var library: Library
  #if os(macOS)
    private static let spacing: CGFloat = 6
  #else
    // Adjacent touch targets must not overlap, and their frames already add space.
    private static let spacing: CGFloat = 4
  #endif
  var body: some View {
    ScrollViewReader { proxy in
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: Self.spacing) {
          Button {
            library.travel(forward: false)
          } label: {
            Label("Back", systemImage: "chevron.backward").touchTarget()
          }
            .labelStyle(.iconOnly).disabled(library.trail.back.isEmpty || library.locked)
          Button {
            library.travel(forward: true)
          } label: {
            Label("Forward", systemImage: "chevron.forward").touchTarget()
          }
            .labelStyle(.iconOnly).disabled(library.trail.forward.isEmpty || library.locked)
          ForEach(library.tabs, id: \.self) { path in
            let selected = path == library.selection
            let title = (path as NSString).deletingPathExtension
            HStack(spacing: 6) {
              Button {
                library.navigate(path)
              } label: {
                if VaultIndex.isInk(path) { Image(systemName: VaultIndex.icon(path)) }
                Text(title).lineLimit(1).truncationMode(.middle).frame(maxWidth: 210).touchTarget()
              }.help(path)
              Button {
                library.closeTab(path)
              } label: {
                Image(systemName: "xmark").imageScale(.small).padding(4).touchTarget()
              }.accessibilityLabel("Close " + title)
            }
            .buttonStyle(.plain).font(.callout).padding(.leading, 10)
            #if os(macOS)
              .padding(.trailing, 4).padding(.vertical, 4)
            #endif
            .background(
              selected ? Color.teal.opacity(0.16) : Color.secondary.opacity(0.07),
              in: RoundedRectangle(cornerRadius: 9)
            )
            .accessibilityAddTraits(selected ? .isSelected : [])
            .id(path)
          }
        }
        #if os(macOS)
          .padding(8)
        #else
          .padding(.horizontal, 8).padding(.vertical, 4)
        #endif
      }
      .onChange(of: library.selection, initial: true) { _, value in
        if let value { proxy.scrollTo(value) }
      }
    }.disabled(library.locked)
  }
}

// Sidebar and tab updates must not invalidate the read-only editor.
private struct ReferenceText: View, Equatable {
  let text: String
  @StateObject private var editor = EditorSession()
  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.text.utf8.elementsEqual(rhs.text.utf8)
  }
  var body: some View {
    SourceEditor(
      text: .constant(text), loadRevision: nil, editable: false, session: editor, mode: .formatted)
  }
}

struct ReferencePane: View {
  @ObservedObject var library: Library
  let path: String
  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Image(systemName: "book")
        Text(path).lineLimit(1).truncationMode(.middle)
        Spacer()
        Button {
          library.action = .reference
        } label: {
          Label("Choose reference", systemImage: "magnifyingglass").touchTarget()
        }
        Button {
          library.swapPanes()
        } label: {
          Label("Swap panes", systemImage: "arrow.left.arrow.right").touchTarget()
        }
        .disabled(library.locked || path == library.selection)
        Button {
          library.reference = nil
        } label: {
          Label("Close reference", systemImage: "xmark").touchTarget()
        }
      }.labelStyle(.iconOnly).font(.callout).buttonStyle(.borderless).padding(12)
      Divider()
      if VaultIndex.isInk(path), let root = library.root {
        InkReader(library: library, root: root, path: path, reference: true)
          .id(library.revision.uuidString + path)
      } else if let text = library.index.text[path] {
        ReferenceText(text: text).equatable()
      } else {
        ContentUnavailableView("Note unavailable", systemImage: "doc.badge.ellipsis")
      }
    }
  }
}

struct NotePanes: View {
  @ObservedObject var library: Library
  let root: URL
  let path: String

  var body: some View {
    VStack(spacing: 0) {
      if library.tabs.count > 1 || !library.trail.back.isEmpty || !library.trail.forward.isEmpty {
        NoteTabs(library: library)
        Divider()
      }
      GeometryReader { geo in
        let sideBySide = geo.size.width >= 700
        let layout =
          sideBySide
          ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
        layout {
          Group {
            if VaultIndex.isInk(path) {
              InkReader(library: library, root: root, path: path, reference: false)
            } else {
              NoteView(
                root: root, url: root.appending(path: path), path: path, library: library,
                sample: root == library.demo && path == "Welcome.md", dirty: $library.dirty,
                atWindowBottom: sideBySide || library.reference == nil
              )
            }
          }
          .id(library.editorRevision.uuidString + path)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          if let reference = library.reference {
            Divider()
            // A Unicode-only rename can change the file URL while String equality stays true.
            ReferencePane(library: library, path: reference).id(Data(reference.utf8))
              .frame(maxWidth: .infinity, maxHeight: .infinity)
          }
        }
      }
    }
  }
}

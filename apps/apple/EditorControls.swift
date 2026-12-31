import SwiftUI

/// Stable positions in the saved key string. A dash means unassigned.
struct EditorKeys: RawRepresentable, Equatable {
  static let commands: [NoteCommand] = [
    .graph, .layouts, .collections, .todos, .highlight, .code, .outline,
  ]
  static let choices = Array("glbtkjuyerm")
  static let standard = EditorKeys()
  private init() { rawValue = "glbt---" }
  let rawValue: String

  init?(rawValue: String) {
    let assigned = rawValue.filter { $0 != "-" }
    guard rawValue.count == Self.commands.count, assigned.allSatisfy(Self.choices.contains),
      Set(assigned).count == assigned.count
    else { return nil }
    self.rawValue = rawValue
  }

  static func initial(_ defaults: UserDefaults = .standard) -> Self {
    let old = [("graphKey", "g"), ("layoutKey", "l"), ("boardKey", "b")]
      .map { defaults.string(forKey: "cairn." + $0.0) ?? $0.1 }.joined()
    return Self(rawValue: old + "t---") ?? standard
  }

  subscript(_ command: NoteCommand) -> Character? {
    guard let index = Self.commands.firstIndex(of: command) else { return nil }
    let key = Array(rawValue)[index]
    return key == "-" ? nil : key
  }

  func assigning(_ command: NoteCommand, key: Character) -> Self {
    guard let index = Self.commands.firstIndex(of: command) else { return self }
    var next = Array(rawValue)
    next[index] = key
    return Self(rawValue: String(next)) ?? self
  }
}

extension View {
  @ViewBuilder func editorShortcut(_ key: Character?) -> some View {
    if let key {
      keyboardShortcut(KeyEquivalent(key), modifiers: [.control, .command])
    } else {
      self
    }
  }
}

#if os(iOS)
  struct MobileTools: RawRepresentable, Equatable {
    static let choices: [NoteCommand] = [
      .bold, .italic, .highlight, .code, .find, .outline, .properties, .save, .indent, .outdent,
    ]
    static let standard = MobileTools()
    private init() { rawValue = "0123" }
    let rawValue: String
    init?(rawValue: String) {
      guard Set(rawValue).count == rawValue.count,
        rawValue.allSatisfy({ "0123456789".contains($0) })
      else { return nil }
      self.rawValue = rawValue
    }
    var actions: [NoteCommand] {
      rawValue.compactMap { $0.wholeNumberValue.map { Self.choices[$0] } }
    }
    func toggling(_ index: Int) -> Self {
      let key = String(index)
      return Self(
        rawValue: rawValue.contains(key)
          ? rawValue.replacingOccurrences(of: key, with: "") : rawValue + key) ?? self
    }
  }
#endif

struct EditorControlSettings: View {
  @AppStorage("cairn.editorKeys") private var keys = EditorKeys.initial()
  #if os(iOS)
    @AppStorage("cairn.mobileTools") private var tools = MobileTools.standard
  #endif

  var body: some View {
    Section("Keyboard shortcuts") {
      ForEach(EditorKeys.commands, id: \.self) { command in
        Picker(
          command.rawValue,
          selection: Binding(
            get: { String(keys[command] ?? "-") },
            set: { if let key = $0.first { keys = keys.assigning(command, key: key) } }
          )
        ) {
          Text("None").tag("-")
          ForEach(EditorKeys.choices, id: \.self) { key in
            if keys[command] == key || !keys.rawValue.contains(key) {
              Text("⌃⌘" + key.uppercased()).tag(String(key))
            }
          }
        }
      }
      Button("Reset shortcuts") { keys = .standard }
    }
    #if os(iOS)
      Section {
        ForEach(MobileTools.choices.indices, id: \.self) { index in
          Toggle(
            isOn: Binding(
              get: { tools.rawValue.contains(String(index)) },
              set: {
                if $0 != tools.rawValue.contains(String(index)) { tools = tools.toggling(index) }
              })
          ) {
            Label(
              MobileTools.choices[index].rawValue, systemImage: MobileTools.choices[index].symbol)
          }
        }
        Button("Reset toolbar") { tools = .standard }
      } header: {
        Text("Mobile editing toolbar")
      } footer: {
        Text("Turn on actions in the order you want them to appear. Turn all off to hide the bar.")
      }
    #endif
  }
}

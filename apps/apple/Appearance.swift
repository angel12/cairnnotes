import SwiftUI

extension EditorColor {
  /// Teal that stays readable as text. System teal is about 2:1 on a white
  /// background; light appearance uses a deeper shade of the same hue.
  static let cairnFill = EditorColor(red: 0, green: 0.42, blue: 0.46, alpha: 1)
  static let cairn: EditorColor = {
    let light = cairnFill
    #if os(macOS)
      return EditorColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .systemTeal : light
      }
    #else
      return EditorColor { $0.userInterfaceStyle == .dark ? .systemTeal : light }
    #endif
  }()
}

extension Color {
  static let cairn = Color(EditorColor.cairn)
}

enum Theme {
  static func scheme(_ name: String) -> ColorScheme? {
    name == "Light" ? .light : name == "Dark" ? .dark : nil
  }
}

extension View {
  /// Long sheet titles truncate at the large size on iPhone.
  @ViewBuilder func inlineTitleOnMobile() -> some View {
    #if os(iOS)
      navigationBarTitleDisplayMode(.inline)
    #else
      self
    #endif
  }

  /// The 44-point minimum for touch. Pointer layouts keep their compact size.
  @ViewBuilder func touchTarget() -> some View {
    #if os(iOS)
      frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
    #else
      self
    #endif
  }
}

/// Preferences that apply to every vault on this device.
struct AppSettings: View {
  @AppStorage("cairn.theme") private var theme = "System"

  var body: some View {
    Form {
      Section("Appearance") {
        Picker("Theme", selection: $theme) {
          ForEach(["System", "Light", "Dark"], id: \.self) { Text($0) }
        }
      }
      EditorControlSettings()
    }
    .formStyle(.grouped).buttonStyle(.borderless)
  }
}

#if os(iOS)
  struct AppSettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
      NavigationStack {
        AppSettings()
          .navigationTitle("Settings")
          .inlineTitleOnMobile()
          .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
          }
      }
    }
  }
#endif

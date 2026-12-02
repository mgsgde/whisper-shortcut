import Foundation

/// The block appended to the chat system instruction when the chat was opened from a Settings section.
enum SettingSectionContext {
  static func block(section: SettingSectionID, title: String?, catalog: [MCPSetting]) -> String {
    let named = title.map { " (\($0))" } ?? ""
    let lead = "The user opened this chat from Settings, section \"\(section.rawValue)\"\(named)."
    var lines: [String] = []
    for id in section.settingIDs {
      guard let setting = catalog.first(where: { $0.id == id }), setting.unavailableReason() == nil else { continue }
      let uiTitle = setting.text.map { String(localized: $0.title) } ?? setting.title
      let value = valueText(setting)
      if let text = setting.text {
        lines.append("- \(uiTitle) [\(setting.id)]: \(value) — \(text.englishCaption)")
      } else {
        lines.append("- \(uiTitle) [\(setting.id)]: \(value)")
      }
    }
    if lines.isEmpty {
      return lead + " This section has no readable settings. Use the app docs."
    }
    return lead + " Answer about these settings. Current values:\n" + lines.joined(separator: "\n")
  }

  /// Bool and enumeration only. Everything else (strings, shortcuts, lists, paths) stays off the prompt.
  private static func valueText(_ setting: MCPSetting) -> String {
    switch setting.kind {
    case .bool:
      return (setting.read() as? Bool) == true ? "on" : "off"
    case .enumeration(let options):
      let value = setting.read()
      if value is NSNull { return "null" }
      let raw = (value as? String) ?? String(describing: value)
      return options().first { $0.value == raw }?.label ?? raw
    case .string, .shortcut, .stringList:
      return "(not shared)"
    }
  }
}

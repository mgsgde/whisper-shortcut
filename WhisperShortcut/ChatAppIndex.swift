//
//  ChatAppIndex.swift
//  WhisperShortcut
//
//  Always-on app knowledge for cloud Chat.
//

import Foundation

/// Always-on app knowledge for cloud Chat. Built from the same sources as the offline section
/// (bundled guide `## Features` via OfflineChatAppContext.featureDigest) plus the settings
/// catalog, so nothing here is a hand-kept list.
enum ChatAppIndex {
  /// Kill switch: `defaults write <domain> chatAppIndexDisabled -bool true` drops both blocks.
  static var isEnabled: Bool { !UserDefaults.standard.bool(forKey: UserDefaultsKeys.chatAppIndexDisabled) }

  /// Stable part, built once per launch from the bundled guide and the live settings catalog.
  private static let cachedLiveHead: String = head(
    features: OfflineChatAppContext.featureDigest(
      fromReadme: OfflineChatAppContext.bundledFeatureDoc() ?? ""),
    catalog: AppSettingsChatTool.liveCatalog)

  /// Stable part, goes right after the chat system prompt.
  static func head(features: [String], catalog: [MCPSetting]) -> String {
    var lines = [
      "ABOUT THIS APP — you are the Chat inside WhisperShortcut, a macOS menu bar app. Below is the index of its features and settings. Answer app questions from it; for details or step-by-step help call read_whisper_shortcut_doc; to read or change a setting use app_settings. The Settings UI may be in German; match the user's language. You cannot see the app's code. State a default, a number or a reason for the app's behaviour only if this index, a doc or a tool result says it. Otherwise say in one sentence that you don't know, and offer `/feedback` when it looks like a bug. Never say you looked in the code, and never guess a value.",
      "Features:",
    ]
    lines.append(contentsOf: features.map { "- \($0)" })
    lines.append("Settings (category: title [id] — caption):")
    lines.append(contentsOf: settingLines(catalog))
    return lines.joined(separator: "\n")
  }

  /// Volatile part: current values, goes at the end before the clock line.
  /// Empty when the catalog has no available bool or enumeration setting.
  static func tail(catalog: [MCPSetting]) -> String {
    var parts: [String] = []
    for setting in catalog {
      guard setting.unavailableReason() == nil else { continue }
      switch setting.kind {
      case .bool:
        let on = (setting.read() as? Bool) == true
        parts.append("\(setting.id)=\(on ? "on" : "off")")
      case .enumeration:
        parts.append("\(setting.id)=\(enumerationRaw(setting.read()))")
      case .string, .shortcut, .stringList:
        break
      }
    }
    guard !parts.isEmpty else { return "" }
    return "Current settings of this user (on/off and choices only): " + parts.joined(separator: "; ")
  }

  static func liveHead() -> String { cachedLiveHead }

  static func liveTail() -> String {
    tail(catalog: AppSettingsChatTool.liveCatalog)
  }

  /// One line per category, in first-seen catalog order. Settings inside a category stay in
  /// catalog order. Unavailable entries are left out.
  private static func settingLines(_ catalog: [MCPSetting]) -> [String] {
    var order: [String] = []
    var entriesByCategory: [String: [String]] = [:]
    for setting in catalog {
      guard setting.unavailableReason() == nil else { continue }
      let title = setting.text.map { $0.englishTitle } ?? setting.title
      var entry = "\(title) [\(setting.id)]"
      if let text = setting.text, text.inIndex {
        entry += " — \(text.englishCaption)"
      }
      if entriesByCategory[setting.category] == nil {
        order.append(setting.category)
        entriesByCategory[setting.category] = []
      }
      entriesByCategory[setting.category]?.append(entry)
    }
    return order.map { category in
      let entries = entriesByCategory[category] ?? []
      return "\(category): " + entries.joined(separator: "; ")
    }
  }

  private static func enumerationRaw(_ value: Any) -> String {
    if value is NSNull { return "null" }
    if let raw = value as? String { return raw }
    return String(describing: value)
  }
}

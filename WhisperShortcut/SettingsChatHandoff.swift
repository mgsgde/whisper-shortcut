import Foundation

/// Opens Chat from a Settings section with an unsent question. The icon calls `ask`; Chat takes
/// `pending` once, either from the notification or from `onAppear` when the window was just created.
@MainActor
enum SettingsChatHandoff {
  static var pending: (section: SettingSectionID, question: String)?

  /// Ask in Chat is hidden while Dictation-only mode is on: that mode has no Chat.
  static var isOffered: Bool { !DictationOnlyMode.isEnabled }

  static func ask(section: SettingSectionID, localizedTitle: String) {
    let question = String(
      localized: "Explain the settings under \u{201C}\(localizedTitle)\u{201D}: what they do, how they are set for me, and whether I should change anything.")
    pending = (section, question)
    ChatWindowManager.shared.show()
    NotificationCenter.default.post(name: .chatAskAboutSettingsSection, object: nil)
    DebugLogger.log("SETTINGS-ASK: section=\(section.rawValue) title=\(localizedTitle)")
  }

  static func takePending() -> (section: SettingSectionID, question: String)? {
    let value = pending
    pending = nil
    return value
  }
}

import SwiftUI

/// Whether Dictate Prompt may look things up with read-only tools. Shown in Settings → Dictate
/// Prompt. Read by `DictatePromptAgent.isEnabledInSettings`.
struct DictatePromptToolsSection: View {
  @AppStorage(UserDefaultsKeys.dictatePromptToolsEnabled) private var enabled = false

  var body: some View {
    VStack(alignment: .leading, spacing: SettingsConstants.internalSectionSpacing) {
      SectionHeader(
        title: "Look Things Up",
        systemImage: "magnifyingglass",
        subtitle: "Dictate Prompt can read your calendar, tasks, email, Trello and shared folders when an instruction needs a fact.",
        section: .dictatePromptTools
      )

      Toggle(isOn: $enabled) {
        VStack(alignment: .leading, spacing: 2) {
          Text(SettingTexts.dictatePromptTools.title)
            .font(.callout)
          Text(SettingTexts.dictatePromptTools.caption)
            .font(.caption)
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      .toggleStyle(.switch)
    }
  }
}

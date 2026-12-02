import SwiftUI

/// Whether Claude models may use Anthropic's server-side web search. Shown in Settings → Chat.
/// Unlike the other providers' search it is billed per search on the user's own key, so it gets
/// an off switch. Read by `AnthropicChatProvider.isWebSearchEnabledInSettings`.
struct ClaudeWebSearchSection: View {
  @AppStorage(UserDefaultsKeys.claudeWebSearchEnabled) private var enabled = true

  var body: some View {
    VStack(alignment: .leading, spacing: SettingsConstants.internalSectionSpacing) {
      SectionHeader(
        title: "Web Search for Claude",
        systemImage: "globe",
        subtitle: "Claude models can search the web for current information and show their sources under each paragraph.",
        section: .chatWebSearch
      )

      Toggle(isOn: $enabled) {
        VStack(alignment: .leading, spacing: 2) {
          Text(SettingTexts.claudeWebSearch.title)
            .font(.callout)
          Text(SettingTexts.claudeWebSearch.caption)
            .font(.caption)
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      .toggleStyle(.switch)
    }
  }
}

import SwiftUI

/// Reusable component for section headers. Pass `systemImage` for a native SF Symbol icon
/// next to the title (preferred over emoji in the title string).
struct SectionHeader: View {
  let title: LocalizedStringResource
  let subtitle: LocalizedStringResource?
  let systemImage: String?
  /// Which Settings section this header is. Ask in Chat reads it.
  let section: SettingSectionID

  init(
    title: LocalizedStringResource, systemImage: String? = nil, subtitle: LocalizedStringResource? = nil,
    section: SettingSectionID
  ) {
    self.title = title
    self.subtitle = subtitle
    self.systemImage = systemImage
    self.section = section
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {  // Increased spacing between title and subtitle
      HStack(spacing: 8) {  // Add spacing between icon and text
        if let systemImage = systemImage {
          Image(systemName: systemImage)
            .font(.title2)
            .foregroundColor(.accentColor)
        }
        Text(title)
          .font(.title)  // Increased from .title2 to .title for more prominent section headers
          .fontWeight(.semibold)
          .textSelection(.enabled)
        if section.kind == .setting, SettingsChatHandoff.isOffered {
          AskInChatButton(section: section, title: title)
        }
      }

      if let subtitle = subtitle {
        Text(subtitle)
          .font(.callout)
          .foregroundColor(.secondary)
          .textSelection(.enabled)
      }
    }
    // Stable id so a test profile can scroll this header to the top (`--settings-section`).
    .id(section)
  }
}

/// Small speech-bubble button after a section title: opens Chat with an unsent question about
/// this section, and the chat sees the section's settings and their current values. Quiet until
/// hovered, so 40-odd of them do not make the Settings tab louder.
private struct AskInChatButton: View {
  let section: SettingSectionID
  let title: LocalizedStringResource
  @State private var isHovered = false

  var body: some View {
    Button {
      SettingsChatHandoff.ask(section: section, localizedTitle: String(localized: title))
    } label: {
      Image(systemName: "questionmark.bubble")
        .font(.title3)
        .foregroundStyle(isHovered ? Color.accentColor : Color.secondary.opacity(0.7))
        .padding(4)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { isHovered = $0 }
    .help(Text("Ask in Chat"))
    .accessibilityLabel(Text("Ask in Chat about this section"))
  }
}

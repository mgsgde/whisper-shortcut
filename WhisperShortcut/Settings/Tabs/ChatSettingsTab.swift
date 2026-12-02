import SwiftUI

/// Chat Settings Tab — model, prompt, commands, memory and folders. Meetings and the
/// connected services (Google, Trello, mail) have their own tabs.
struct ChatSettingsTab: View {
  @ObservedObject var viewModel: SettingsViewModel
  @FocusState.Binding var focusedField: SettingsFocusField?

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      modelSection

      SpacedSectionDivider()

      appearanceSection

      // Provider-specific setup appears under the picker only for the provider in use, the way
      // Settings → Dictate does it — neither is needed by anyone on a built-in model.
      switch viewModel.data.selectedChatModel.provider {
      case .openRouter:
        SpacedSectionDivider()
        OpenRouterChatModelSection()
      case .customOpenAI:
        SpacedSectionDivider()
        OwnServerEndpointSection(route: .chat)
      case .chatGPTPlan:
        SpacedSectionDivider()
        ChatGPTPlanChatModelSection()
      default:
        EmptyView()
      }

      SpacedSectionDivider()

      ClaudeWebSearchSection()

      SpacedSectionDivider()

      // Chat system prompt editor
      SystemPromptSectionEditor(
        title: "System Prompt",
        systemImage: "text.alignleft",
        subtitle: "Instructions sent to the model in Chat mode. Edit to customize chat behavior.",
        section: .chat,
        defaultContent: AppConstants.defaultChatSystemPrompt,
        settingsSection: .chatSystemPrompt
      )

      SpacedSectionDivider()

      UserCommandsSection()

      SpacedSectionDivider()

      ChatMemoryEditor()

      SpacedSectionDivider()

      WorkspaceFoldersSection()

      SpacedSectionDivider()

      usageSection

      SpacedSectionDivider()

      // Knobs most people never touch: the defaults are the tuned choice, and every visible row is
      // one more thing a new user has to read past. Values are unchanged — only where they live.
      AdvancedSettingsGroup {
        windowBehaviorSection
      }
    }
  }

  // MARK: - Model Section
  @ViewBuilder
  private var modelSection: some View {
    PromptModelSelectionView(
      title: "Chat Model",
      subtitle: "Which model answers in the chat. Keys and accounts live under Accounts.",
      selectedModel: $viewModel.data.selectedChatModel,
      availableModels: PromptModel.chatModels,
      recommendedModel: SettingsDefaults.selectedChatModel,
      subscriptionMode: false,
      onModelChanged: {
        Task {
          await viewModel.saveSettings()
        }
      },
      section: .chatModel
    )
  }

  // MARK: - Appearance Section
  @ViewBuilder
  private var appearanceSection: some View {
    VStack(alignment: .leading, spacing: SettingsConstants.internalSectionSpacing) {
      SectionHeader(
        title: "Appearance",
        systemImage: "textformat",
        subtitle: "The typeface the chat writes in. Sans is the macOS system font; Serif and Rounded are Apple's other system designs.",
        section: .chatAppearance
      )

      Picker("Chat Font", selection: $viewModel.data.chatFontDesign) {
        ForEach(ChatFontDesign.allCases, id: \.self) { design in
          Text(design.displayName)
            .tag(design)
        }
      }
      .pickerStyle(.menu)
      .frame(maxWidth: .infinity, alignment: .leading)
      .onChange(of: viewModel.data.chatFontDesign) {
        Task {
          await viewModel.saveSettings()
        }
      }

      Toggle(isOn: $viewModel.data.chatFollowNewContent) {
        VStack(alignment: .leading, spacing: 2) {
          Text("Scroll along with new text")
            .font(.callout)
          Text("Keeps the newest text in view while a reply or live meeting notes are being written. Scrolling up stops it.")
            .font(.caption)
            .foregroundColor(.secondary)
        }
      }
      .toggleStyle(.switch)
      .onChange(of: viewModel.data.chatFollowNewContent) { _ in
        Task { await viewModel.saveSettings() }
      }
    }
  }

  // MARK: - Window Behavior Section
  @ViewBuilder
  private var windowBehaviorSection: some View {
    VStack(alignment: .leading, spacing: SettingsConstants.internalSectionSpacing) {
      SectionHeader(
        title: "Window Behavior",
        systemImage: "macwindow",
        subtitle: nil,
        section: .chatWindow
      )

      Toggle(isOn: $viewModel.data.chatCloseOnFocusLoss) {
        VStack(alignment: .leading, spacing: 2) {
          Text(SettingTexts.chatCloseOnFocusLoss.title)
            .font(.callout)
          Text(SettingTexts.chatCloseOnFocusLoss.caption)
            .font(.caption)
            .foregroundColor(.secondary)
        }
      }
      .toggleStyle(.switch)
      .onChange(of: viewModel.data.chatCloseOnFocusLoss) { _ in
        Task { await viewModel.saveSettings() }
      }
    }
  }

  // MARK: - Usage Section
  @ViewBuilder
  private var usageSection: some View {
    VStack(alignment: .leading, spacing: SettingsConstants.internalSectionSpacing) {
      SectionHeader(
        title: "How to Use",
        systemImage: "questionmark.circle",
        subtitle: nil,
        section: .howtoChat
      )

      ShortcutHintRow(label: "Shortcut:", shortcut: viewModel.data.openChat)

      VStack(alignment: .leading, spacing: 8) {
        Text("Use the shortcut or the menu bar item \"Chat\" to open the chat window.")
          .textSelection(.enabled)
        Text("Type / in the chat to see its commands. Meetings are set up in Settings → Meetings.")
          .textSelection(.enabled)
      }
      .font(.callout)
      .foregroundColor(.secondary)
    }
  }
}

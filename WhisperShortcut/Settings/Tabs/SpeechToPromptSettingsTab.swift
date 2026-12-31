#if !APP_STORE
import ScreenCaptureKit
#endif
import AppKit
import SwiftUI

/// Dictate Prompt Settings Tab — model, screen context and prompt. The shortcut is set in General.
struct SpeechToPromptSettingsTab: View {
  @ObservedObject var viewModel: SettingsViewModel
  @FocusState.Binding var focusedField: SettingsFocusField?
  /// Live Screen Recording status for the caption under Front window picture.
  @State private var screenRecordingStatus = PermissionStatusChecker.status(for: .screenRecording)
  /// Screen context was switched on before it covered selected text, and the user has not agreed yet.
  @State private var selectionConsentPending = false

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      // Model Selection Section
      modelSection

      // Local server configuration (only when the Local model is selected)
      if viewModel.data.selectedPromptModel.provider == .local {
        SpacedSectionDivider()
        LocalLLMEndpointSection()
      }

      // The same server as Dictate and Chat; shown already set up when either configured it.
      if viewModel.data.selectedPromptModel.provider == .customOpenAI {
        SpacedSectionDivider()
        OwnServerEndpointSection(route: .dictatePrompt)
      }

      SpacedSectionDivider()

      // Screen context for voice Dictate Prompt (same UserDefaults key as before)
      screenshotContextSection

      SpacedSectionDivider()

      QuickPromptsSection()

      SpacedSectionDivider()

      // Dictate Prompt: the user's additions on top of the fixed built-in instructions.
      SystemPromptSectionEditor(
        title: "Additional Instructions",
        systemImage: "text.alignleft",
        subtitle: "Added to the built-in Dictate Prompt instructions, which always apply. Describe yourself and how your texts should sound, not the task. A different output format for one job, such as a clinical note, belongs in a Template.",
        section: .promptModeAdditions,
        defaultContent: "",
        builtInCore: AppConstants.defaultPromptModeSystemPrompt,
        placeholder: "e.g. I work in hospital IT. Teams messages short and informal. Lists with dashes.",
        settingsSection: .dictatePromptInstructions
      )

      SpacedSectionDivider()

      // Moved here from the removed Smart Improvement tab: the profile only shapes Dictate Prompt.
      WritingStyleSettingsSection()

      writingStyleModelSection
        .padding(.top, 16)

      SpacedSectionDivider()

      // Usage Instructions Section
      usageInstructionsSection
    }
  }

  
  // MARK: - Model Selection Section
  @ViewBuilder
  private var modelSection: some View {
    VStack(alignment: .leading, spacing: SettingsConstants.internalSectionSpacing) {
      promptModelPicker
      speechRecognitionNote
    }
  }

  @ViewBuilder
  private var promptModelPicker: some View {
    PromptModelSelectionView(
      title: SettingTexts.dictatePromptModel.title,
      systemImage: "cpu",
      subtitle: SettingTexts.dictatePromptModel.caption,
      selectedModel: $viewModel.data.selectedPromptModel,
      recommendedModel: SettingsDefaults.selectedPromptModel,
      subscriptionMode: false,
      onModelChanged: {
        Task {
          await viewModel.saveSettings()
        }
      },
      section: .dictatePromptModel
    )
  }

  // MARK: - Writing Style model
  /// The model that drafts the Writing Style profile. Stored under `selectedImprovementModel`, the
  /// key Smart Improvement used before it was removed, so existing choices carry over.
  @ViewBuilder
  private var writingStyleModelSection: some View {
    PromptModelSelectionView(
      title: SettingTexts.improvementModel.title,
      subtitle: SettingTexts.improvementModel.caption,
      showSectionHeader: false,
      selectedModel: $viewModel.data.selectedImprovementModel,
      // A text task: every text-producing chat model, no image-generation models.
      availableModels: PromptModel.textChatModels,
      recommendedModel: SettingsDefaults.selectedImprovementModel,
      subscriptionMode: false,
      onModelChanged: {
        Task {
          await viewModel.saveSettings()
        }
      },
      section: .writingStyle
    )
  }

  // MARK: - Speech recognition note
  /// Dictate Prompt has no transcription picker of its own, and the Glossary lives on the Dictate
  /// tab, so users read the Glossary as Dictate-only (the pilot practice did). Text-only prompt
  /// models transcribe the spoken instruction first (`executePromptWithLocal`): local, MLX and
  /// Anthropic with the Dictate model, the own server with its speech model, all with the
  /// Glossary. Gemini and GPT take the audio directly and never see the Glossary.
  @ViewBuilder
  private var speechRecognitionNote: some View {
    let provider = viewModel.data.selectedPromptModel.provider
    let transcribesFirst = [.local, .localMLX, .customOpenAI, .anthropic].contains(provider)
    HStack(alignment: .firstTextBaseline, spacing: 6) {
      Image(systemName: "character.book.closed")
      Group {
        switch provider {
        case .local, .localMLX, .anthropic:
          Text("Speech recognition: \(viewModel.data.selectedTranscriptionModel.displayName) with your Glossary, both set in Dictate.")
        case .customOpenAI:
          Text("Speech recognition uses your server's speech model and your Glossary.")
        default:
          Text("This model hears your voice directly, so the Glossary isn't applied.")
        }
      }
      .fixedSize(horizontal: false, vertical: true)
      if transcribesFirst {
        Button("Edit Glossary") {
          NotificationCenter.default.post(
            name: .openSettingsTab, object: SettingsTab.speechToText.rawValue,
            userInfo: [SettingsAnchor.userInfoKey: SettingsAnchor.glossary])
        }
        .buttonStyle(.link)
        .pointerCursorOnHover()
      }
    }
    .font(.callout)
    .foregroundColor(.secondary)
  }

  // MARK: - Screen context (voice Dictate Prompt)
  @ViewBuilder
  private var screenshotContextSection: some View {
    VStack(alignment: .leading, spacing: SettingsConstants.internalSectionSpacing) {
      #if APP_STORE
      SectionHeader(
        title: "Screen Context",
        systemImage: "menubar.dock.rectangle",
        subtitle: "Dictate Prompt reads your selection from a picture of the front window, never the whole screen.",
        section: .dictatePromptScreenContext
      )
      screenRecordingStatusRow
      #else
      SectionHeader(
        title: "Screen Context",
        systemImage: "menubar.dock.rectangle",
        subtitle: "Your voice and any text you select are always sent to the model. Nothing else from your screen is, unless you switch it on here.",
        section: .dictatePromptScreenContext
      )

      // Opt-in, off by default: text read through Accessibility leaves the Mac only with consent.
      ConsentToggleRow(
        label: SettingTexts.fieldTextContext.title,
        accessibilityLabel: "Send text around the cursor",
        defaultsKey: UserDefaultsKeys.promptSendsFocusedFieldText,
        isOn: $viewModel.data.promptSendsFocusedFieldText,
        alertTitle: "Send the text around the cursor?",
        alertMessage: MCPSettingsCatalog.consentText(for: "dictate_prompt.field_text_context") ?? "",
        onAllow: { PromptSelectionContextConsent.grant(.fieldText) },
        save: { Task { await viewModel.saveSettings() } }
      )

      Text(SettingTexts.fieldTextContext.caption)
        .font(.callout)
        .foregroundColor(.secondary)
        .fixedSize(horizontal: false, vertical: true)

      // The permission prompt lives behind the user's Allow, not `onChange`: `onChange` also
      // fires when `data` is reloaded programmatically, which must never trigger a system
      // prompt. Only flipping this toggle on and agreeing in the alert gets there.
      ConsentToggleRow(
        label: SettingTexts.screenshotContext.title,
        accessibilityLabel: "Send picture of front window",
        defaultsKey: UserDefaultsKeys.screenshotInPromptMode,
        isOn: $viewModel.data.screenshotInPromptMode,
        alertTitle: "Send a picture of the front window?",
        alertMessage: MCPSettingsCatalog.consentText(for: "dictate_prompt.screenshot_context") ?? "",
        onAllow: {
          PromptSelectionContextConsent.grant(.windowImage)
          Task {
            do {
              _ = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
              UserDefaults.standard.set(true, forKey: UserDefaultsKeys.hasRequestedScreenRecording)
            } catch {
              // The call itself is the request, including when macOS refuses it.
              UserDefaults.standard.set(true, forKey: UserDefaultsKeys.hasRequestedScreenRecording)
              DebugLogger.logWarning("SCREENSHOT SETTINGS: Screen recording permission not granted")
            }
          }
        },
        save: { Task { await viewModel.saveSettings() } }
      )

      Text(SettingTexts.screenshotContext.caption)
        .font(.callout)
        .foregroundColor(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      if viewModel.data.screenshotInPromptMode {
        screenRecordingStatusRow
      }

      if selectionConsentPending,
        viewModel.data.promptSendsFocusedFieldText || viewModel.data.screenshotInPromptMode
      {
        HStack(spacing: 8) {
          Text("Used only when nothing is selected.")
            .font(.callout)
            .foregroundColor(.secondary)
          Button("Also Use With Selected Text…") {
            PromptSelectionContextPrompt.present(onFinish: refreshSelectionConsent)
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
          .pointerCursorOnHover()
        }
      }
      #endif
    }
    .onAppear {
      refreshScreenRecordingStatus()
      refreshSelectionConsent()
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      refreshScreenRecordingStatus()
      refreshSelectionConsent()
    }
    .onChange(of: viewModel.data.promptSendsFocusedFieldText) { refreshSelectionConsent() }
    .onChange(of: viewModel.data.screenshotInPromptMode) { refreshSelectionConsent() }
  }

  /// Live Screen Recording status, plus Allow… while it is not granted.
  @ViewBuilder
  private var screenRecordingStatusRow: some View {
    HStack(spacing: 8) {
      PermissionStatusBadge(status: screenRecordingStatus)
      if screenRecordingStatus != .granted {
        Button("Allow…") {
          PermissionStatusChecker.requestThenOpenSystemSettings(for: .screenRecording)
          refreshScreenRecordingStatus()
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            refreshScreenRecordingStatus()
          }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .pointerCursorOnHover()
      }
    }
  }

  private func refreshScreenRecordingStatus() {
    screenRecordingStatus = PermissionStatusChecker.status(for: .screenRecording)
  }

  private func refreshSelectionConsent() {
    selectionConsentPending = !PromptSelectionContextConsent.pendingKinds().isEmpty
  }

  // MARK: - Usage Instructions
  @ViewBuilder
  private var usageInstructionsSection: some View {
    VStack(alignment: .leading, spacing: SettingsConstants.internalSectionSpacing) {
      SectionHeader(
        title: "How to Use",
        systemImage: "questionmark.circle",
        subtitle: nil,
        section: .howtoDictatePrompt
      )

      ShortcutHintRow(label: "Shortcut:", shortcut: viewModel.data.togglePrompting)

      VStack(alignment: .leading, spacing: 8) {
        Text("1. Select text")
          .textSelection(.enabled)
        Text("2. Press your configured shortcut")
          .textSelection(.enabled)
        Text("3. Speak your prompt instruction")
          .textSelection(.enabled)
        Text("4. Press the shortcut again to stop")
          .textSelection(.enabled)
        Text("5. Modified text is automatically copied to clipboard")
          .textSelection(.enabled)
      }
      .font(.callout)
      .foregroundColor(.secondary)
    }
  }

}

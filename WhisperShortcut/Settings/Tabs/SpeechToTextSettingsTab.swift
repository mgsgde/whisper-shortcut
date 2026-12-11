import SwiftUI

/// Dictate Settings Tab — transcription model, prompt and glossary. The shortcut is set in General.
struct SpeechToTextSettingsTab: View {
  @ObservedObject var viewModel: SettingsViewModel
  @FocusState.Binding var focusedField: SettingsFocusField?
  @ObservedObject var modelManager = ModelManager.shared
  /// Collapsed by default when the selected model ignores the system prompt — it is still there
  /// for the user who switches back to a cloud model, just not in the way of the field that works.
  @State private var showIgnoredSystemPrompt = false
  /// "Dictation only" shows the four things a dictating user changes (`dictationOnlyBody`).
  @AppStorage(UserDefaultsKeys.dictationOnlyMode) private var dictationOnly = false
  @State private var starterListStatus: String?
  /// The model Dictate Live replaced with Parakeet Ultra, restored when the mode goes back.
  @AppStorage(UserDefaultsKeys.modelBeforeDictateLive) private var modelBeforeLive = ""

  var body: some View {
    if dictationOnly {
      dictationOnlyBody
    } else {
      fullBody
    }
  }

  // MARK: - Dictation only

  /// Mode, language, punctuation and Glossary. No model picker, cloud rows or prompt editor:
  /// the onboarding card already chose the on-device model. If that model is missing (deleted, or
  /// the download never finished) the download card stands first, since nothing works without it.
  @ViewBuilder
  private var dictationOnlyBody: some View {
    VStack(alignment: .leading, spacing: 0) {
      if let missing = missingOfflineModel {
        // The card has no title in plain copy; without this line a lone Download button said
        // nothing about what it fetches or why.
        VStack(alignment: .leading, spacing: 10) {
          Text("Dictation needs a one-time download first (about \(missing.estimatedSizeMB) MB). After that no internet is needed.")
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
          OfflineModelDownloadCard(modelType: missing, plainCopy: true)
        }
        SpacedSectionDivider()
      }

      #if !APP_STORE
      dictateModeSection
      SpacedSectionDivider()
      #endif

      // Only shown with a second microphone attached (or a choice stored); brings its own divider.
      MicrophoneSection()

      dictationOnlyLanguageSection
      SpacedSectionDivider()

      if viewModel.data.selectedTranscriptionModel.isOffline {
        punctuationSection
        SpacedSectionDivider()
      }

      glossaryEditor(subtitle: "Names and terms that come out wrong. Write each one the way it should be spelled, separated by commas.")
    }
  }

  /// The selected on-device model when its files are not on this Mac.
  private var missingOfflineModel: OfflineModelType? {
    let model = viewModel.data.selectedTranscriptionModel
    guard let type = model.offlineModelType, !model.isOfflineModelAvailable() else { return nil }
    return type
  }

  /// Only languages the selected model writes, and no Auto-detect unless it is already stored:
  /// a dictating user speaks one language, and Auto-detect on a short sentence guesses wrong.
  private var dictationOnlyLanguageSection: some View {
    VStack(alignment: .leading, spacing: SettingsConstants.internalSectionSpacing) {
      SectionHeader(
        title: "Language",
        systemImage: "globe",
        subtitle: "The language you dictate in.",
        section: .dictationLanguage
      )

      Picker("Language", selection: $viewModel.data.whisperLanguage) {
        ForEach(dictationOnlyLanguages, id: \.self) { language in
          Text(language.displayName).tag(language)
        }
      }
      .pickerStyle(.menu)
      .labelsHidden()
      .fixedSize()
      .onChange(of: viewModel.data.whisperLanguage) {
        Task { await viewModel.saveSettings() }
      }
    }
  }

  private var dictationOnlyLanguages: [WhisperLanguage] {
    let current = viewModel.data.whisperLanguage
    let model = viewModel.data.selectedTranscriptionModel.offlineModelType
    return WhisperLanguage.allCases.filter { language in
      language == current || (language != .auto && (model?.supports(language) ?? true))
    }
  }

  // MARK: - Full app

  private var fullBody: some View {
    VStack(alignment: .leading, spacing: 0) {
      #if !APP_STORE
      // First, and next to the model picker: Live depends on the model, so the requirement and
      // its one-click fix sit where the cause is.
      dictateModeSection

      SpacedSectionDivider()
      #endif

      // Only shown with a second microphone attached (or a choice stored); brings its own divider.
      MicrophoneSection()

      // Transcription Model Section
      modelSection

      SpacedSectionDivider()

      // Available Models Section
      offlineModelsSection

      SpacedSectionDivider()

      // Language Section (only for Whisper)
      if !viewModel.data.selectedTranscriptionModel.isGemini {
        languageSection
        SpacedSectionDivider()
      }

      // Punctuation (offline models only: they are the ones that add marks on their own and
      // write spoken marks out as words)
      if viewModel.data.selectedTranscriptionModel.isOffline {
        punctuationSection
        SpacedSectionDivider()
      }

      // The two text editors, ordered by what the *selected* model actually reads.
      //
      // For offline Whisper and GPT Transcribe the system prompt is inert — the model's API takes
      // no instructions — while the Glossary is the only lever there is. Showing the dead editor
      // first, full size, taught users to tune a field that does nothing; a banner saying so was
      // not enough, because the layout said the opposite. So when the prompt is ignored, the
      // Glossary moves up and the prompt collapses behind a disclosure, still editable for
      // whenever a cloud model is selected again.
      if let ignoredReason = viewModel.data.selectedTranscriptionModel.systemPromptIgnoredReason {
        glossaryEditor

        SpacedSectionDivider()

        DisclosureGroup(isExpanded: $showIgnoredSystemPrompt) {
          systemPromptEditor
            .padding(.top, SettingsConstants.internalSectionSpacing)
        } label: {
          Label(
            "Additional instructions — not used by \(viewModel.data.selectedTranscriptionModel.displayName)",
            systemImage: "text.alignleft"
          )
          .font(.headline)
        }

        systemPromptIgnoredBanner(ignoredReason)
      } else {
        systemPromptEditor

        SpacedSectionDivider()

        glossaryEditor
      }

      SpacedSectionDivider()

      // Usage Instructions Section
      usageInstructionsSection

      // Advanced: cloud accuracy tuning and the silence-hallucination filter. Each section
      // self-gates on the selected model, so the group only appears when one of them has content.
      // The filter is offline Whisper only — cloud models and Parakeet do not emit its subtitle
      // filler — so the switch is hidden unless a WhisperKit model is selected.
      if viewModel.data.selectedTranscriptionModel.isGemini
        || viewModel.data.selectedTranscriptionModel == .openRouterTranscription
        || viewModel.data.selectedTranscriptionModel.offlineModelType?.engine == .whisperKit
        || showsFieldHintSection
        || showsCleanupSection {
        SpacedSectionDivider()
        AdvancedSettingsGroup {
          cleanupSection
          tuningSection
          hallucinationFilterSection
          fieldHintSection
        }
      }
    }
  }
  
  // MARK: - Prompt and Glossary Editors

  @ViewBuilder
  private var systemPromptEditor: some View {
    SystemPromptSectionEditor(
      title: "Additional Instructions",
      systemImage: "text.alignleft",
      subtitle: "Added to the built-in transcription instructions, which always apply. Describe yourself and your preferences, not the task. Used by Gemini, GPT-4o Mini Transcribe, xAI Grok and OpenRouter; GPT Transcribe, your own server and offline models ignore it. Single terms go in the Glossary.",
      section: .dictationAdditions,
      defaultContent: "",
      builtInCore: AppConstants.defaultTranscriptionSystemPrompt,
      placeholder: "e.g. I work in hospital IT. Write numbers as digits. No em dashes.",
      settingsSection: .dictationInstructions
    )
  }

  private var glossaryEditor: some View {
    glossaryEditor(subtitle: "Comma-separated vocabulary of hard-to-spell terms (names, jargon, product names). Sent to every provider, by whatever route that provider supports: listened for in the audio by offline Parakeet, conditioning text for offline Whisper, dedicated keyword hints for GPT Transcribe, appended to the instructions for Gemini, GPT-4o Mini Transcribe and xAI Grok. Offline Whisper caps its conditioning at 224 tokens — roughly 150 short terms, far fewer long ones such as German medical terms — and drops the rest, so keep it to the words that actually get misspelled. Leave empty for no conditioning.")
  }

  @ViewBuilder
  private func glossaryEditor(subtitle: LocalizedStringResource) -> some View {
    SystemPromptSectionEditor(
      title: "Glossary",
      systemImage: "character.book.closed",
      subtitle: subtitle,
      section: .whisperGlossary,
      defaultContent: AppConstants.defaultWhisperGlossary,
      settingsSection: .dictationGlossary
    )
    .id(SettingsAnchor.glossary)

    // The starter lists are German medical terms: only offered to people who dictate German.
    if GlossaryStarterLists.isOffered(for: viewModel.data.whisperLanguage) {
      HStack(spacing: 8) {
        Menu("Add Specialist Terms") {
          ForEach(GlossaryStarterLists.all) { list in
            Button(list.name) {
              let r = SystemPromptsStore.shared.appendStarterList(list)
              starterListStatus = Self.starterListStatusText(r)
            }
          }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        if let status = starterListStatus {
          Text(status).font(.caption).foregroundColor(.secondary)
        }
      }
      .padding(.top, SettingsConstants.internalSectionSpacing)
      Text("Starter lists of medical terms. Remove what you never say.")
        .font(.caption)
        .foregroundColor(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    #if !APP_STORE
    VStack(alignment: .leading, spacing: 8) {
      ShortcutHintRow(label: "Add Selection to Glossary:", shortcut: viewModel.data.addToGlossary)
      Text(dictationOnly
        ? ("Select a correctly spelled word anywhere, in an app, a document or an email, and press the shortcut. The word is added here." as LocalizedStringKey)
        : "Select a correctly spelled term anywhere — in an app, a document, an email — and press the shortcut to append it here. No model is involved, so this is also the way to grow the Glossary while Offline Mode is on.")
        .font(.caption)
        .foregroundColor(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
    .padding(.top, SettingsConstants.internalSectionSpacing)
    #else
    VStack(alignment: .leading, spacing: 8) {
      Text("Add a term from anywhere: select it, then right-click → Services → Add to WhisperShortcut Glossary. No model is involved, so this also works while Offline Mode is on. To give it a keyboard shortcut, open System Settings → Keyboard → Keyboard Shortcuts → Services → Text.")
        .font(.caption)
        .foregroundColor(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
    .padding(.top, SettingsConstants.internalSectionSpacing)
    #endif
  }

  private static func starterListStatusText(_ r: (added: Int, alreadyThere: Int, didNotFit: Int)) -> String {
    if r.added == 0 && r.didNotFit == 0 { return String(localized: "All terms are already in the Glossary.") }
    var parts: [String] = []
    if r.added > 0 { parts.append(String(localized: "Added \(r.added) terms.")) }
    if r.alreadyThere > 0 { parts.append(String(localized: "\(r.alreadyThere) already there.")) }
    if r.didNotFit > 0 { parts.append(String(localized: "\(r.didNotFit) did not fit: the Glossary is full.")) }
    return parts.joined(separator: " ")
  }

  // MARK: - Language Section
  @ViewBuilder
  private var languageSection: some View {
    VStack(alignment: .leading, spacing: SettingsConstants.internalSectionSpacing) {
      SectionHeader(
        title: "Language",
        systemImage: "globe",
        subtitle: "Specify the language for Whisper transcription. Auto-detect lets Whisper determine the language automatically.",
        section: .dictationLanguage
      )

      Picker("Language", selection: $viewModel.data.whisperLanguage) {
        ForEach(WhisperLanguage.allCases, id: \.self) { language in
          Text(language.displayName)
            .tag(language)
        }
      }
      .pickerStyle(.menu)
      .frame(maxWidth: .infinity, alignment: .leading)
      .onChange(of: viewModel.data.whisperLanguage) {
        Task {
          await viewModel.saveSettings()
        }
      }

      if viewModel.data.whisperLanguage.isRecommended {
        HStack {
          Image(systemName: "star.fill")
            .foregroundColor(.yellow)
            .font(.caption)
          Text("Recommended")
            .font(.callout)
            .fontWeight(.medium)
            .foregroundColor(.secondary)
        }
      }
    }
  }

  // MARK: - Punctuation Section
  @ViewBuilder
  private var punctuationSection: some View {
    VStack(alignment: .leading, spacing: SettingsConstants.internalSectionSpacing) {
      SectionHeader(
        title: "Punctuation",
        systemImage: "text.quote",
        subtitle: dictationOnly
          ? LocalizedStringResource("Periods and commas are set automatically. Choose “Only when spoken” to say every mark yourself.")
          : LocalizedStringResource("Offline models set periods and commas on their own. Choose Only when spoken to set every mark yourself."),
        section: .dictationPunctuation
      )

      Picker("Punctuation", selection: $viewModel.data.punctuationMode) {
        ForEach(PunctuationMode.allCases, id: \.self) { mode in
          Text(mode.displayName)
            .tag(mode)
        }
      }
      .pickerStyle(.menu)
      .frame(maxWidth: .infinity, alignment: .leading)
      .onChange(of: viewModel.data.punctuationMode) {
        Task {
          await viewModel.saveSettings()
        }
      }

      if viewModel.data.punctuationMode == .spokenOnly {
        Text("Only when spoken: no punctuation is added by itself. Say „Punkt“, „Komma“, „Fragezeichen“, „Ausrufezeichen“, „Doppelpunkt“ or „Schrägstrich“. This works for German only.")
          .font(.callout)
          .foregroundColor(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  // MARK: - Model Section
  @ViewBuilder
  private var modelSection: some View {
    VStack(alignment: .leading, spacing: SettingsConstants.internalSectionSpacing) {
      ModelSelectionView(
        title: "Transcription Model",
        systemImage: "waveform",
        selectedTranscriptionModel: $viewModel.data.selectedTranscriptionModel,
        onModelChanged: {
          Task {
            await viewModel.saveSettings()
          }
        },
        section: .dictationModel
      )
      if viewModel.data.selectedTranscriptionModel.isGemini && !GeminiCredentialProvider.shared.hasCredential() {
        Text("Sign in with Google or add your API key in Settings → Accounts for Gemini models. You can also select an offline model to dictate without a key.")
          .font(.callout)
          .foregroundColor(.secondary)
          .textSelection(.enabled)
      }

      if viewModel.data.selectedTranscriptionModel.isOpenAI
        && !viewModel.data.selectedTranscriptionModel.hasRequiredCredential
      {
        Text("Add your OpenAI API key in Settings → Accounts to use the OpenAI transcription models.")
          .font(.callout)
          .foregroundColor(.secondary)
          .textSelection(.enabled)
      }

      if viewModel.data.selectedTranscriptionModel == .selfHostedTranscription {
        OwnServerEndpointSection(route: .dictate)
      }

      if viewModel.data.selectedTranscriptionModel == .openRouterTranscription {
        OpenRouterTranscriptionSection(viewModel: viewModel)
      }
    }
  }

  #if !APP_STORE
  // MARK: - Dictate Mode Section

  /// Recomputed on every render, so switching the model below updates the warning at once.
  private var liveUnavailable: LiveDictation.Unavailable? {
    let model = viewModel.data.selectedTranscriptionModel
    return LiveDictation.unavailableReason(
      model: model, downloaded: model.isOfflineModelAvailable(),
      hasCredential: model.hasRequiredCredential,
      appleSilicon: LiveDictation.isAppleSilicon, duringMeeting: false)
  }

  private var dictateModeSection: some View {
    VStack(alignment: .leading, spacing: SettingsConstants.internalSectionSpacing) {
      SectionHeader(
        title: "Mode",
        systemImage: "text.cursor",
        subtitle: "With Dictate the text comes when you stop, with Dictate Live after every short pause. Sets what the Dictate shortcut and 🌐 Fn start.",
        section: .dictationMode
      )

      Picker("Mode", selection: Binding(
        get: { viewModel.data.dictateMode },
        set: { newValue in
          DebugLogger.log("SETTINGS: Dictate mode set to \(newValue.rawValue)")
          viewModel.data.dictateMode = newValue
          switchModel(for: newValue)
          Task { await viewModel.saveSettings() }
        }
      )) {
        ForEach(DictateMode.allCases, id: \.self) { mode in
          Text(mode.displayName).tag(mode)
        }
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .fixedSize()

      switch viewModel.data.dictateMode {
      case .dictate:
        modeCaption("The text is inserted when you stop.")
      case .live:
        if let liveUnavailable, !(dictationOnly && liveUnavailable == .notDownloaded) {
          // Selectable anyway: refusing the click silently looked like a broken control.
          // "Dictation only" with the download missing: the download card above already says it.
          liveUnavailableWarning(liveUnavailable)
        } else if dictationOnly {
          modeCaption("Text appears at the cursor after each pause. Everything stays on this Mac.")
        } else if viewModel.data.selectedTranscriptionModel.isOffline {
          modeCaption("Text appears at the cursor after each pause, transcribed offline by Parakeet Ultra.")
          if let previous = TranscriptionModel(rawValue: modelBeforeLive), previous != .parakeetUltra {
            modeCaption("Switching back to Dictate selects \(previous.displayName) again.")
          }
        } else {
          modeCaption("Text appears at the cursor after each pause, transcribed by the selected cloud model.")
        }
      }
    }
    // A Live choice made before Parakeet Ultra was on disk takes effect when its download ends.
    .onChange(of: modelManager.downloadingModels) { downloading in
      guard viewModel.data.dictateMode == .live, !downloading.contains(.parakeetUltra) else { return }
      if switchModel(for: .live) { Task { await viewModel.saveSettings() } }
    }
  }

  /// Choosing Dictate Live switches an offline model Live cannot use (Whisper, Qwen) to Parakeet Ultra
  /// when it is on disk and remembers the model it replaced; a cloud model stays, Live runs on it.
  /// Choosing Dictate again restores the replaced model. Until
  /// 2026-11 Live only showed a warning and left the switch to the user, which left both keys
  /// dead in between. Returns true when the model changed; the caller saves.
  @discardableResult
  private func switchModel(for mode: DictateMode) -> Bool {
    let current = viewModel.data.selectedTranscriptionModel
    switch mode {
    case .live:
      guard current.isOffline, current != .parakeetUltra,
        TranscriptionModel.parakeetUltra.isOfflineModelAvailable()
      else {
        return false
      }
      modelBeforeLive = current.rawValue
      viewModel.data.selectedTranscriptionModel = .parakeetUltra
      DebugLogger.log("SETTINGS: Dictate Live — model \(current.rawValue) → parakeet-ultra")
      return true
    case .dictate:
      defer { modelBeforeLive = "" }
      // Only undo our own switch: a model the user picked by hand since then stays.
      guard current == .parakeetUltra, let previous = TranscriptionModel(rawValue: modelBeforeLive),
        previous != .parakeetUltra
      else { return false }
      viewModel.data.selectedTranscriptionModel = previous
      DebugLogger.log("SETTINGS: Dictate — model restored to \(previous.rawValue)")
      return true
    }
  }

  private func modeCaption(_ text: LocalizedStringKey) -> some View {
    Text(text)
      .font(.callout)
      .foregroundColor(.secondary)
      .fixedSize(horizontal: false, vertical: true)
  }

  private func liveUnavailableWarning(_ reason: LiveDictation.Unavailable) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 8) {
      Image(systemName: "exclamationmark.triangle.fill")
        .foregroundStyle(.orange)
      VStack(alignment: .leading, spacing: 2) {
        // `message` points to Settings → Dictate, which is this tab.
        Group {
          if reason == .unsupportedOfflineModel {
            Text("Dictate Live works with Parakeet Ultra or a cloud model. Select one below.")
          } else {
            Text(verbatim: reason.message)
          }
        }
          .font(.callout)
          .fixedSize(horizontal: false, vertical: true)
        Text("Until then, the Dictate shortcut and Fn start nothing.")
          .font(.caption)
          .foregroundColor(.secondary)
      }
      Spacer(minLength: 8)
      if reason == .unsupportedOfflineModel || reason == .notDownloaded {
        if TranscriptionModel.parakeetUltra.isOfflineModelAvailable() {
          // Reached when the user picked another model by hand while Live was on.
          Button("Use Parakeet Ultra") {
            if switchModel(for: .live) { Task { await viewModel.saveSettings() } }
          }
          .controlSize(.small)
          .pointerCursorOnHover()
        } else if let fraction = modelManager.downloadProgress[.parakeetUltra],
          modelManager.downloadingModels.contains(.parakeetUltra)
        {
          ProgressView(value: fraction)
            .frame(width: 90)
            .controlSize(.small)
        } else {
          Button("Download Parakeet Ultra") {
            DebugLogger.log("SETTINGS: Dictate Live warning — downloading Parakeet Ultra")
            Task {
              do {
                try await modelManager.downloadModel(.parakeetUltra)
              } catch {
                DebugLogger.logError("SETTINGS: Parakeet Ultra download failed: \(error.localizedDescription)")
              }
            }
          }
          .controlSize(.small)
          .pointerCursorOnHover()
        }
      }
    }
    .padding(10)
    .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
  }
  #endif

  // MARK: - Transcription Tuning Section

  /// Temperature and thinking effort for cloud transcription.
  ///
  /// Both are hidden for offline Whisper and for the OpenAI/xAI/self-hosted endpoints, which take
  /// neither: `gpt-4o-transcribe` rejects `temperature` outright, and the multipart transcription
  /// APIs have no notion of thinking.
  @ViewBuilder
  private var tuningSection: some View {
    let model = viewModel.data.selectedTranscriptionModel
    if model.isGemini || model == .openRouterTranscription {
      VStack(alignment: .leading, spacing: SettingsConstants.internalSectionSpacing) {
        SectionHeader(
          title: "Accuracy Tuning",
          systemImage: "dial.medium",
          subtitle: "How freely the model may deviate from what it heard, and how long it may think first.",
          section: .dictationTuning
        )

        Picker(selection: $viewModel.data.transcriptionTemperature) {
          ForEach(TranscriptionTemperature.allCases, id: \.self) { value in
            Text(value.displayName).tag(value)
          }
        } label: {
          Text(SettingTexts.temperature.title)
        }
        .pickerStyle(.segmented)
        .onChange(of: viewModel.data.transcriptionTemperature) { _, _ in
          Task { await viewModel.saveSettings() }
        }

        Text(SettingTexts.temperature.caption)
          .font(.caption)
          .foregroundColor(.secondary)
          .fixedSize(horizontal: false, vertical: true)

        if model.isGemini {
          Picker(selection: $viewModel.data.transcriptionThinkingEffort) {
            ForEach(TranscriptionThinkingEffort.allCases, id: \.self) { value in
              Text(value.displayName).tag(value)
            }
          } label: {
            Text(SettingTexts.thinkingEffort.title)
          }
          .pickerStyle(.segmented)
          .onChange(of: viewModel.data.transcriptionThinkingEffort) { _, _ in
            Task { await viewModel.saveSettings() }
          }

          Text(SettingTexts.thinkingEffort.caption)
            .font(.caption)
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
    }
  }

  // MARK: - Hallucination Filter Section

  /// The phrase filter that drops a transcript consisting of nothing but a known silence
  /// hallucination. Offline Whisper only — the VAD gate in `LocalSpeechService` catches most of
  /// these before the decode, and this list catches what still gets through. Shown only when an
  /// offline Whisper model is selected. The VAD gate itself is not switchable (a correctness fix,
  /// not a taste), but this list contains phrases a user could legitimately dictate on their own
  /// ("You", "Bye"), so it is theirs to turn off.
  @ViewBuilder
  private var hallucinationFilterSection: some View {
    if viewModel.data.selectedTranscriptionModel.offlineModelType?.engine == .whisperKit {
      VStack(alignment: .leading, spacing: SettingsConstants.internalSectionSpacing) {
        SectionHeader(
          title: "Silence Hallucinations",
          systemImage: "waveform.slash",
          subtitle: "Offline Whisper was trained on subtitled video, so on breath or room noise it sometimes writes subtitle filler — usually \"Thank you.\" Applies to offline Whisper only.",
          section: .dictationHallucinations
        )

        Toggle(isOn: $viewModel.data.filterKnownWhisperHallucinations) {
          VStack(alignment: .leading, spacing: 2) {
            Text("Filter known silence hallucinations")
              .font(.callout)
            Text("Drops a short clip (under 2 seconds) whose transcript is nothing but one of those phrases. Longer clips and real sentences that merely contain one are kept.")
              .font(.caption)
              .foregroundColor(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
        .toggleStyle(.switch)
        .onChange(of: viewModel.data.filterKnownWhisperHallucinations) { _ in
          Task { await viewModel.saveSettings() }
        }
      }
    }
  }

  // MARK: - Field Hint Section

  /// Gemini, OpenAI and xAI transcription models have a same-provider cleanup model.
  private var showsCleanupSection: Bool {
    DictationCleanup.cleanupModel(for: viewModel.data.selectedTranscriptionModel) != nil
  }

  /// Second text-model step for Dictate. See `plans/active/clean-dictation.md`.
  @ViewBuilder
  private var cleanupSection: some View {
    if let cleanupModel = DictationCleanup.cleanupModel(for: viewModel.data.selectedTranscriptionModel) {
      VStack(alignment: .leading, spacing: SettingsConstants.internalSectionSpacing) {
        SectionHeader(
          title: "Clean Up Dictation",
          systemImage: "wand.and.stars",
          subtitle: "Off by default.",
          section: .dictationCleanup
        )

        Toggle(isOn: $viewModel.data.dictateCleanupEnabled) {
          VStack(alignment: .leading, spacing: 2) {
            Text(SettingTexts.cleanup.title)
              .font(.callout)
            Text(SettingTexts.cleanup.caption)
              .font(.caption)
              .foregroundColor(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
        .toggleStyle(.switch)
        .onChange(of: viewModel.data.dictateCleanupEnabled) { _ in
          Task { await viewModel.saveSettings() }
        }

        if viewModel.data.dictateCleanupEnabled {
          Text("Text model: \(cleanupModel.displayName)")
            .font(.caption)
            .foregroundColor(.secondary)
        }
      }
    }
  }

  /// Direct build with GPT Transcribe only: the App Store build cannot read other apps' fields.
  private var showsFieldHintSection: Bool {
    #if APP_STORE
    return false
    #else
    return viewModel.data.selectedTranscriptionModel == .openAIGPTTranscribe
    #endif
  }

  /// Names from the focused field as `keywords` for GPT Transcribe. See
  /// `plans/active/dictate-field-hint.md`.
  @ViewBuilder
  private var fieldHintSection: some View {
    #if !APP_STORE
    if viewModel.data.selectedTranscriptionModel == .openAIGPTTranscribe {
      VStack(alignment: .leading, spacing: SettingsConstants.internalSectionSpacing) {
        SectionHeader(
          title: "Names from the Text Field",
          systemImage: "text.cursor",
          subtitle: "GPT Transcribe only. Off by default.",
          section: .dictationFieldHint
        )

        Toggle(isOn: $viewModel.data.dictateFieldHintEnabled) {
          VStack(alignment: .leading, spacing: 2) {
            Text(SettingTexts.fieldHint.title)
              .font(.callout)
            Text(SettingTexts.fieldHint.caption)
              .font(.caption)
              .foregroundColor(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
        .toggleStyle(.switch)
        .onChange(of: viewModel.data.dictateFieldHintEnabled) { _ in
          Task { await viewModel.saveSettings() }
        }
      }
    }
    #endif
  }

  // MARK: - Offline Models Section

  @ViewBuilder
  private var offlineModelsSection: some View {
    VStack(alignment: .leading, spacing: SettingsConstants.internalSectionSpacing) {
      SectionHeader(
        title: "Offline Models",
        systemImage: "arrow.down.circle",
        subtitle: "Runs on this Mac, nothing to install. Each model downloads once and stays on disk.",
        section: .dictationOfflineModels
      )

      // Available Models List
      VStack(spacing: 12) {
        ForEach(OfflineModelType.offerable, id: \.self) { modelType in
          offlineModelRow(for: modelType)
        }
        qwen3ASRRow
        cohereTranscribeRows
      }

      ModelImportSection(group: .speechToText, onError: { viewModel.showError($0) })
    }
  }

  /// Qwen3-ASR is on-device but not a WhisperKit/Parakeet engine, so it is not an
  /// `OfflineModelType` and cannot come from `OfflineModelType.offerable`. Same row, own store.
  @ViewBuilder
  private var qwen3ASRRow: some View {
    if Qwen3ModelType.asr.isOfferable {
      ModelDownloadRow(
        store: Qwen3ModelManager.shared,
        model: Qwen3ModelType.asr,
        downloadedMessage: String(
          localized: "Qwen3 ASR 1.7B was successfully downloaded. The first transcription may take a moment to initialize the model; subsequent ones will be faster."),
        onError: { viewModel.showError($0) }
      ) {
        Text("11 languages")
          .font(.caption)
          .foregroundColor(.secondary)
      }
    }
  }

  /// Cohere Transcribe 2 is on-device but not a WhisperKit/Parakeet engine, so it is not an
  /// `OfflineModelType`. Two rows, one store, hidden below 16 GB or on Intel.
  @ViewBuilder
  private var cohereTranscribeRows: some View {
    if CohereModelType.transcribe2.isOfferable {
      ModelDownloadRow(
        store: CohereModelManager.shared,
        model: CohereModelType.transcribe2,
        downloadedMessage: String(
          localized: "Cohere Transcribe 2 was successfully downloaded. The first transcription may take a moment to initialize the model; subsequent ones will be faster."),
        onError: { viewModel.showError($0) }
      ) {
        Text("14 languages")
          .font(.caption)
          .foregroundColor(.secondary)
      }
    }
    if CohereModelType.nano.isOfferable {
      ModelDownloadRow(
        store: CohereModelManager.shared,
        model: CohereModelType.nano,
        downloadedMessage: String(
          localized: "Cohere Transcribe 2 Nano was successfully downloaded. The first transcription may take a moment to initialize the model; subsequent ones will be faster."),
        onError: { viewModel.showError($0) }
      ) {
        Text("14 languages")
          .font(.caption)
          .foregroundColor(.secondary)
      }
    }
  }

  // MARK: - Offline Model Row
  private func offlineModelRow(for modelType: OfflineModelType) -> some View {
    ModelDownloadRow(
      store: modelManager,
      model: modelType,
      downloadedMessage: String(
        localized: "\(modelType.displayName) was successfully downloaded. The first transcription may take a moment to initialize the model; subsequent ones will be faster."),
      onError: { viewModel.showError($0) }
    ) {
      if modelType.isRecommended {
        HStack(spacing: 4) {
          Image(systemName: "star.fill")
            .foregroundColor(.yellow)
            .font(.caption)
          Text("Recommended")
            .font(.caption)
            .foregroundColor(.secondary)
        }
      } else if modelType.isSuperseded {
        Text("Superseded by Large v3 Turbo")
          .font(.caption)
          .foregroundColor(.secondary)
      }
    }
  }

  // MARK: - Usage Instructions
  @ViewBuilder
  private var usageInstructionsSection: some View {
    VStack(alignment: .leading, spacing: SettingsConstants.internalSectionSpacing) {
      SectionHeader(
        title: "How to Use",
        systemImage: "questionmark.circle",
        subtitle: nil,
        section: .howtoDictation
      )

      ShortcutHintRow(label: "Shortcut:", shortcut: viewModel.data.toggleDictation)

      VStack(alignment: .leading, spacing: 8) {
        Text("1. Press your configured shortcut")
          .textSelection(.enabled)
        Text("2. Speak your text")
          .textSelection(.enabled)
        Text("3. Press the shortcut again to stop")
          .textSelection(.enabled)
        Text("4. Transcription is automatically copied to clipboard")
          .textSelection(.enabled)
      }
      .font(.callout)
      .foregroundColor(.secondary)
    }
  }

  // MARK: - System prompt applicability

  /// Stated where the prompt is edited, not in the model picker: the picker is where you choose a
  /// model, this is where you would otherwise sit and wonder why the rule you just typed does
  /// nothing.
  @ViewBuilder
  private func systemPromptIgnoredBanner(_ reason: String) -> some View {
    HStack(alignment: .top, spacing: 6) {
      Image(systemName: "exclamationmark.triangle.fill")
        .foregroundColor(.orange)
        .font(.caption)
      Text(reason)
        .font(.caption)
        .foregroundColor(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
    .padding(.bottom, 4)
  }

}

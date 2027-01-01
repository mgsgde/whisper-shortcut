import SwiftUI

/// Meetings Settings Tab — live meeting recording: which models transcribe and summarize, the
/// flag-a-moment shortcut, and the rarely touched timing knobs. Access for Claude and other AI
/// apps lives in its own tab (`AIAppsSettingsTab`); this tab only points there.
///
/// Split out of Chat, where these sat under "Advanced" between the chat's own settings and were
/// hard to find for anyone who records meetings and never opens the chat otherwise.
struct MeetingsSettingsTab: View {
  @ObservedObject var viewModel: SettingsViewModel
  @FocusState.Binding var focusedField: SettingsFocusField?
  @ObservedObject private var offlineModels = ModelManager.shared
  /// Stays set after a download starts in this section, so the row can show "Downloaded"
  /// instead of disappearing the moment the files land.
  @State private var startedParakeetDownload = false

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      howItWorksSection

      SpacedSectionDivider()

      meetingTranscriptionModelSection

      SpacedSectionDivider()

      meetingSummaryModelSection

      SpacedSectionDivider()

      aiAppsPointer

      SpacedSectionDivider()

      AdvancedSettingsGroup {
        meetingChunkIntervalSection
        meetingSpeakersSection
        meetingSafeguardSection
      }
    }
  }

  // MARK: - How It Works Section
  @ViewBuilder
  private var howItWorksSection: some View {
    VStack(alignment: .leading, spacing: SettingsConstants.internalSectionSpacing) {
      SectionHeader(
        title: "Meetings",
        systemImage: "record.circle",
        subtitle: "Record a meeting from the chat window: type /meeting, or click the record button next to Meetings in the sidebar. The transcript is written as you talk, summarized when you stop, and you can ask the chat about it at any point.",
        section: .meetingsOverview
      )

      Button(action: { viewModel.openTranscriptsFolder() }) {
        Label("Open transcripts folder", systemImage: "folder")
          .font(.callout)
      }
      .buttonStyle(.bordered)
      .help("Open transcripts folder in Finder")
      .pointerCursorOnHover()

      Toggle(isOn: $viewModel.data.meetingCallDetectionEnabled) {
        VStack(alignment: .leading, spacing: 2) {
          Text("Offer to transcribe when a call starts")
            .font(.callout)
          Text("When Zoom, Teams, Webex, FaceTime, Slack, Discord or a browser starts using the microphone, a small hint offers to start Live Meeting.")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }
      .toggleStyle(.switch)
      .onChange(of: viewModel.data.meetingCallDetectionEnabled) { _ in
        Task { await viewModel.saveSettings() }
      }
    }
  }

  // MARK: - Claude & AI Apps Pointer
  /// Kept here because "can Claude read my meetings?" is still asked from this tab.
  private var aiAppsPointer: some View {
    VStack(alignment: .leading, spacing: SettingsConstants.internalSectionSpacing) {
      SectionHeader(
        title: "Meetings in Claude",
        systemImage: "point.3.connected.trianglepath.dotted",
        subtitle: "Claude and other AI apps on this Mac can read your meetings, including the one recording right now. Connect them in Claude & AI Apps.",
        section: .meetingsClaude
      )

      Button(action: { SettingsManager.shared.showSettings(tab: .aiApps) }) {
        Label("Open Claude & AI Apps", systemImage: "arrow.right.circle")
          .font(.callout)
      }
      .buttonStyle(.bordered)
      .pointerCursorOnHover()
    }
  }

  // MARK: - Meeting Chunk Interval Section
  @ViewBuilder
  private var meetingChunkIntervalSection: some View {
    VStack(alignment: .leading, spacing: SettingsConstants.internalSectionSpacing) {
      SectionHeader(
        title: "Chunk Interval",
        systemImage: "timer",
        subtitle: "How often the audio is transcribed and added to the file",
        section: .meetingsChunkInterval
      )

      Picker(selection: $viewModel.data.liveMeetingChunkInterval) {
        ForEach(LiveMeetingChunkInterval.allCases, id: \.self) { interval in
          Text(interval.displayName).tag(interval)
        }
      } label: {
        Text(SettingTexts.chunkInterval.title)
      }
      .pickerStyle(.segmented)
      .onChange(of: viewModel.data.liveMeetingChunkInterval) { _, _ in
        Task { await viewModel.saveSettings() }
      }

      Text(SettingTexts.chunkInterval.caption)
        .font(.callout)
        .foregroundColor(.secondary)
    }
  }

  // MARK: - Speakers
  @ViewBuilder
  private var meetingSpeakersSection: some View {
    VStack(alignment: .leading, spacing: SettingsConstants.internalSectionSpacing) {
      SectionHeader(
        title: "Speakers",
        systemImage: "person.2.wave.2",
        subtitle: "Who said what, recognized on this Mac",
        section: .meetingsSpeakers
      )

      Toggle(isOn: $viewModel.data.liveMeetingRecognizeSpeakers) {
        Text(SettingTexts.recognizeSpeakers.title)
      }
      .onChange(of: viewModel.data.liveMeetingRecognizeSpeakers) { _, _ in
        Task { await viewModel.saveSettings() }
      }

      Text(SettingTexts.recognizeSpeakers.caption)
        .font(.callout)
        .foregroundColor(.secondary)

      if showsParakeetSpeakerDownload {
        Text("Speaker labels need Parakeet Ultra on this Mac. Until it is downloaded, meetings are transcribed as usual, without labels.")
          .font(.callout)
          .foregroundColor(.secondary)
          .fixedSize(horizontal: false, vertical: true)

        ModelDownloadRow(
          store: ModelManager.shared,
          model: OfflineModelType.parakeetUltra,
          downloadedMessage: String(localized: "Parakeet Ultra was successfully downloaded. The next meeting gets speaker labels."),
          onError: { viewModel.showError($0) }
        ) {
          Text("Needed for speaker labels")
            .font(.caption)
            .foregroundColor(.secondary)
        }
        .onChange(of: offlineModels.downloadingModels) { _, downloading in
          if downloading.contains(.parakeetUltra) {
            startedParakeetDownload = true
          }
        }
      }
    }
  }

  /// Speaker labels need Parakeet Ultra. Offer the download here while it is missing or in
  /// flight, and keep the row after a download that started in this section so "Downloaded" is visible.
  private var showsParakeetSpeakerDownload: Bool {
    viewModel.data.liveMeetingRecognizeSpeakers
      && (
        !offlineModels.isModelAvailable(.parakeetUltra)
          || offlineModels.downloadingModels.contains(.parakeetUltra)
          || startedParakeetDownload
      )
  }

  // MARK: - Meeting Transcription Model Section
  @ViewBuilder
  private var meetingTranscriptionModelSection: some View {
    VStack(alignment: .leading, spacing: SettingsConstants.internalSectionSpacing) {
      ModelSelectionView(
        title: "Meeting Transcription Model",
        selectedTranscriptionModel: $viewModel.data.selectedTranscriptionModelForMeetings,
        onModelChanged: {
          Task { await viewModel.saveSettings() }
        },
        section: .meetingsTranscriptionModel
      )
      if viewModel.data.selectedTranscriptionModelForMeetings.isGemini && !GeminiCredentialProvider.shared.hasCredential() {
        Text("Sign in with Google or add your API key in Settings → Accounts for Gemini models. You can also select an offline model.")
          .font(.callout)
          .foregroundColor(.secondary)
          .textSelection(.enabled)
      }
      if !viewModel.data.selectedTranscriptionModelForMeetings.honorsSystemPrompt {
        Text("\(viewModel.data.selectedTranscriptionModelForMeetings.displayName) transcribes without speaker labels — it takes no instructions. Pick a Gemini model other than Gemini Transcribe 1 if you want “Speaker A / Speaker B” in the transcript.")
          .font(.callout)
          .foregroundColor(.secondary)
          .textSelection(.enabled)
      }
    }
  }

  // MARK: - Meeting Summary Model Section
  @ViewBuilder
  private var meetingSummaryModelSection: some View {
    PromptModelSelectionView(
      title: SettingTexts.meetingSummaryModel.title,
      subtitle: SettingTexts.meetingSummaryModel.caption,
      selectedModel: $viewModel.data.selectedMeetingSummaryModel,
      // Summary generation is a text task routed through any provider — exclude the audio-only
      // GPT-Audio model (400s on text) and image-generation models that the default list would include.
      availableModels: PromptModel.textChatModels,
      recommendedModel: SettingsDefaults.selectedMeetingSummaryModel,
      onModelChanged: {
        Task { await viewModel.saveSettings() }
      },
      section: .meetingsSummaryModel
    )
  }

  // MARK: - Meeting Safeguard Section
  @ViewBuilder
  private var meetingSafeguardSection: some View {
    VStack(alignment: .leading, spacing: SettingsConstants.internalSectionSpacing) {
      SectionHeader(
        title: "Meeting Safeguard",
        systemImage: "shield",
        subtitle: "Ask after this duration to optionally stop the meeting or continue transcribing",
        section: .meetingsSafeguard
      )

      HStack(alignment: .center, spacing: 16) {
        Text(SettingTexts.meetingSafeguard.title)
          .font(.body)
          .fontWeight(.medium)
          .frame(width: SettingsConstants.labelWidth, alignment: .leading)

        Picker("", selection: $viewModel.data.liveMeetingSafeguardDuration) {
          ForEach(MeetingSafeguardDuration.allCases, id: \.rawValue) { duration in
            Text(duration.displayName).tag(duration)
          }
        }
        .pickerStyle(MenuPickerStyle())
        .frame(width: 200)
        .accessibilityLabel("Ask when meeting longer than")
        .onChange(of: viewModel.data.liveMeetingSafeguardDuration) { _, _ in
          Task { await viewModel.saveSettings() }
        }

        Spacer()
      }

      Text(SettingTexts.meetingSafeguard.caption)
        .font(.callout)
        .foregroundColor(.secondary)
    }
  }

}

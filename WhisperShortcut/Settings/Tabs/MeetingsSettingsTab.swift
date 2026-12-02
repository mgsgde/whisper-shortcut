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

      Picker("Interval:", selection: $viewModel.data.liveMeetingChunkInterval) {
        ForEach(LiveMeetingChunkInterval.allCases, id: \.self) { interval in
          Text(interval.displayName).tag(interval)
        }
      }
      .pickerStyle(.segmented)
      .onChange(of: viewModel.data.liveMeetingChunkInterval) { _, _ in
        Task { await viewModel.saveSettings() }
      }

      Text("Shorter intervals provide more responsive updates but use more API calls.")
        .font(.callout)
        .foregroundColor(.secondary)
    }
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
    }
  }

  // MARK: - Meeting Summary Model Section
  @ViewBuilder
  private var meetingSummaryModelSection: some View {
    PromptModelSelectionView(
      title: "Meeting Summary Model",
      subtitle: "Model used for the rolling summary during the meeting and the final summary when it ends",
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
        Text("Ask when meeting longer than:")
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

      Text("Choose \"Never\" to disable.")
        .font(.callout)
        .foregroundColor(.secondary)
    }
  }

}

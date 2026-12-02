import SwiftUI

/// Configuration for the local OpenAI-compatible server (Ollama / LM Studio) used by the
/// "Local" Dictate Prompt model. Shown only when that model is selected. No API key — local
/// servers don't require auth; reachability surfaces as an actionable error at request time.
struct LocalLLMEndpointSection: View {
  @State private var endpointURL: String = ""
  @State private var modelID: String = ""

  var body: some View {
    VStack(alignment: .leading, spacing: SettingsConstants.internalSectionSpacing) {
      SectionHeader(
        title: "Local Server",
        systemImage: "desktopcomputer",
        subtitle: "Fully offline recipe: (1) Dictate → Offline Whisper, (2) Dictate Prompt → Local (this page), (3) keep Ollama or LM Studio running. Audio is transcribed on-device first, then rewritten by your local model — no cloud, no API key.",
        section: .dictatePromptLocalServer
      )

      // Every other Dictate Prompt model in this build reads the selection off a screenshot. A
      // local text model can't see one, so it uses the clipboard — and copying for the user needs
      // the Accessibility permission this build does without. Say so here, or the first run looks
      // like the feature ignoring the selection.
      if AppConstants.dictatePromptUsesScreenshotSelection {
        Text("Copy the text you want edited (⌘C) before you start dictating — the local model reads your clipboard, not the screen.")
          .font(.caption)
          .foregroundColor(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }

      HStack(alignment: .center, spacing: 16) {
        Text("Endpoint:")
          .font(.body)
          .fontWeight(.medium)
          .frame(width: SettingsConstants.labelWidth, alignment: .leading)

        VStack(alignment: .leading, spacing: 4) {
          TextField(SettingsDefaults.localEndpointURL, text: $endpointURL)
            .textFieldStyle(.roundedBorder)
            .font(.system(.body, design: .monospaced))
            .frame(height: SettingsConstants.textFieldHeight)
            .frame(maxWidth: SettingsConstants.apiKeyMaxWidth)
            .onAppear {
              endpointURL = UserDefaults.standard.string(forKey: UserDefaultsKeys.localPromptEndpointURL) ?? ""
            }
            .onChange(of: endpointURL) { _, newValue in
              UserDefaults.standard.set(newValue, forKey: UserDefaultsKeys.localPromptEndpointURL)
            }

          Text("Base URL up to /v1 (the app appends /chat/completions). Default: \(SettingsDefaults.localEndpointURL)")
            .font(.caption)
            .foregroundColor(.secondary)
        }

        Spacer()
      }

      HStack(alignment: .center, spacing: 16) {
        Text("Model:")
          .font(.body)
          .fontWeight(.medium)
          .frame(width: SettingsConstants.labelWidth, alignment: .leading)

        VStack(alignment: .leading, spacing: 4) {
          TextField(SettingsDefaults.localModelID, text: $modelID)
            .textFieldStyle(.roundedBorder)
            .font(.system(.body, design: .monospaced))
            .frame(height: SettingsConstants.textFieldHeight)
            .frame(maxWidth: SettingsConstants.apiKeyMaxWidth)
            .onAppear {
              modelID = UserDefaults.standard.string(forKey: UserDefaultsKeys.localPromptModelID) ?? ""
            }
            // An AI app may have changed this through MCP while the window was open.
            .onReceive(NotificationCenter.default.publisher(for: .settingsChangedExternally)) { _ in
              modelID = UserDefaults.standard.string(forKey: UserDefaultsKeys.localPromptModelID) ?? ""
            }
            .onChange(of: modelID) { _, newValue in
              UserDefaults.standard.set(newValue, forKey: UserDefaultsKeys.localPromptModelID)
            }

          Text("Model tag served locally (e.g. an Ollama tag). Pull it first: `ollama pull <model>`. Prefer a plain instruct model — reasoning models spend their first seconds thinking before any text appears. Default: \(SettingsDefaults.localModelID)")
            .font(.caption)
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)

          // The app warms the model when you press the shortcut, which hides the load behind the
          // recording. Ollama still evicts it after five idle minutes, and that eviction is the
          // difference between a reply that starts instantly and one that waits out a reload —
          // so the setting that removes it entirely belongs where people configure this.
          Text("Speed tip: Ollama unloads an idle model after 5 minutes, and the next dictation pays to reload it. Start the server with `OLLAMA_KEEP_ALIVE=-1` to keep it resident.")
            .font(.caption)
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }

        Spacer()
      }
    }
  }
}

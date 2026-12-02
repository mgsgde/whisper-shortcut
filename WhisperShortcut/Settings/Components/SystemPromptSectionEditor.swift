import AppKit
import SwiftUI

/// Per-mode system prompt editor backed by a single section of system-prompts.md.
///
/// Edits save themselves: shortly after typing pauses, and immediately when the view goes away,
/// a window closes or the app quits. An explicit Save button used to be the only path to disk, so
/// closing Settings after editing silently threw the prompt away and the runtime used the default.
/// Revert restores the text as it was when this page was opened.
struct SystemPromptSectionEditor: View {
  let title: LocalizedStringResource
  let systemImage: String?
  let subtitle: LocalizedStringResource
  let section: SystemPromptSection
  let defaultContent: String
  /// Set for the additions sections (Dictation, Dictate Prompt): the fixed instructions the text
  /// is appended to. Turns on the additions UI — placeholder, warnings, the read-only core and
  /// the legacy full prompt row. Nil for sections the user edits as a whole.
  let builtInCore: String?
  let placeholder: LocalizedStringResource?
  /// Settings section id for Ask in Chat. Named apart from `section`, which is the prompt file section.
  let settingsSection: SettingSectionID

  init(
    title: LocalizedStringResource,
    systemImage: String? = nil,
    subtitle: LocalizedStringResource,
    section: SystemPromptSection,
    defaultContent: String,
    builtInCore: String? = nil,
    placeholder: LocalizedStringResource? = nil,
    settingsSection: SettingSectionID
  ) {
    self.title = title
    self.systemImage = systemImage
    self.subtitle = subtitle
    self.section = section
    self.defaultContent = defaultContent
    self.builtInCore = builtInCore
    self.placeholder = placeholder
    self.settingsSection = settingsSection
  }

  private var isAdditions: Bool { builtInCore != nil }

  /// Long enough not to rewrite the file on every keystroke, short enough that closing Settings
  /// right after typing is already covered before the window-close flush runs.
  private static let autosaveDelay: Duration = .milliseconds(700)

  @State private var text: String = ""
  @State private var lastSavedText: String = ""
  /// The text when the page was opened — what Revert goes back to.
  @State private var openedText: String = ""
  @State private var autosaveTask: Task<Void, Never>?
  @State private var saveFailed = false
  @State private var unreadableReason: String?
  /// A full prompt from before additions existed, still replacing the built-in instructions.
  @State private var legacyPrompt: String?
  @State private var showsLegacyPrompt = false
  @State private var showsBuiltInCore = false
  @State private var convertFailed = false

  var body: some View {
    VStack(alignment: .leading, spacing: SettingsConstants.internalSectionSpacing) {
      SectionHeader(title: title, systemImage: systemImage, subtitle: subtitle, section: settingsSection)

      if let unreadableReason {
        unreadableBanner(reason: unreadableReason)
      }

      if isAdditions, let legacyPrompt, unreadableReason == nil {
        legacyPromptRow(legacyPrompt)
      }

      TextEditor(text: $text)
        .font(.system(.body, design: .monospaced))
        .frame(minHeight: isAdditions ? 110 : 200, maxHeight: 400)
        .padding(8)
        .background(Color(nsColor: .textBackgroundColor))
        .overlay(alignment: .topLeading) {
          if let placeholder, text.isEmpty {
            Text(placeholder)
              .font(.system(.body, design: .monospaced))
              .foregroundStyle(.tertiary)
              .padding(.horizontal, 13)
              .padding(.vertical, 8)
              .allowsHitTesting(false)
          }
        }
        .cornerRadius(SettingsConstants.cornerRadius)
        // Edits could not be saved while the file is unreadable, so typing would only look like it worked.
        .disabled(unreadableReason != nil)
        .onChange(of: text) { _, _ in scheduleAutosave() }

      if isAdditions {
        warningsList
      }

      HStack(alignment: .center, spacing: 12) {
        Button(action: revert) {
          Label("Revert", systemImage: "arrow.uturn.backward")
            .font(.callout)
        }
        .buttonStyle(.bordered)
        .disabled(text == openedText || unreadableReason != nil)
        .help("Undo your edits since you opened this page")
        .pointerCursorOnHover()

        Button(action: openFile) {
          Label("Open file", systemImage: "doc.badge.arrow.up")
            .font(.callout)
        }
        .buttonStyle(.bordered)
        .help("Open system-prompts.md in the default app")
        .pointerCursorOnHover()

        if isAdditions {
          Button("Clear") {
            text = defaultContent
          }
          .buttonStyle(.bordered)
          .font(.callout)
          .disabled(text == defaultContent || unreadableReason != nil)
          .help("Remove your additional instructions. The previous version is kept in system-prompts.md.bak.")
          .pointerCursorOnHover()
        } else {
          Button("Reset to default") {
            text = defaultContent
          }
          .buttonStyle(.bordered)
          .font(.callout)
          .disabled(text == defaultContent || unreadableReason != nil)
          .help("Replace with the app default prompt. The previous version is kept in system-prompts.md.bak.")
          .pointerCursorOnHover()
        }

        Spacer(minLength: 0)

        saveStatus
      }
      .frame(maxWidth: .infinity, alignment: .leading)

      // Surfaced here rather than in onboarding: someone editing a system prompt by hand already
      // has exactly the intent this shortcut serves, so it teaches the feature at the moment it
      // is wanted instead of announcing it when the need is still abstract.
      if let hint = chatEditingHint {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
          Image(systemName: "bubble.left.and.text.bubble.right")
            .foregroundStyle(.secondary)
          Text(hint)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
          Button("Open Chat") { ChatWindowManager.shared.show() }
            .buttonStyle(.link)
            .font(.footnote)
            .pointerCursorOnHover()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }

      if let builtInCore {
        DisclosureGroup(isExpanded: $showsBuiltInCore) {
          readOnlyText(builtInCore)
            .padding(.top, 6)
        } label: {
          Text("Built-in instructions (always applied)")
            .font(.callout)
            .foregroundStyle(.secondary)
        }
      }
    }
    .onAppear { load(resetBaseline: true) }
    .onDisappear { flush() }
    .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { _ in flush() }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in flush() }
    .onReceive(NotificationCenter.default.publisher(for: .contextFileDidUpdate)) { _ in
      load(resetBaseline: false)
    }
  }

  @ViewBuilder
  private var saveStatus: some View {
    if unreadableReason != nil {
      EmptyView()
    } else if saveFailed {
      Label("Not saved", systemImage: "exclamationmark.triangle.fill")
        .font(.footnote)
        .foregroundStyle(.red)
        .help("Writing system-prompts.md failed. Your text is still here; it will be retried on the next edit. Details are in the log.")
    } else if text != lastSavedText {
      Text("Saving…")
        .font(.footnote)
        .foregroundStyle(.secondary)
    } else {
      Label("Saved", systemImage: "checkmark")
        .font(.footnote)
        .foregroundStyle(.secondary)
        .help("Changes are saved automatically")
    }
  }

  /// A full prompt written before additions existed still replaces the built-in instructions.
  /// It keeps working, so this is a quiet row, not an error: one click converts it.
  @ViewBuilder
  private func legacyPromptRow(_ prompt: String) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      SettingsCallout(
        symbol: "arrow.triangle.2.circlepath",
        title: "Your own full prompt replaces the built-in instructions",
        detail: "Improvements to the built-in instructions don’t reach it, and the additions below take effect only after you convert it."
      ) {
        Button(showsLegacyPrompt ? "Hide" : "Show") { showsLegacyPrompt.toggle() }
          .buttonStyle(.bordered)
          .pointerCursorOnHover()
        Button("Convert") { convertLegacyPrompt() }
          .buttonStyle(.borderedProminent)
          .help("Keeps only what goes beyond the built-in instructions, as additions. The previous version is kept in system-prompts.md.bak.")
          .pointerCursorOnHover()
      }
      if showsLegacyPrompt {
        readOnlyText(prompt)
      }
      if convertFailed {
        Label("Could not convert. Your prompt is unchanged; details are in the log.", systemImage: "exclamationmark.triangle.fill")
          .font(.footnote)
          .foregroundStyle(.red)
      }
    }
  }

  /// Hints from `SystemPromptSectionGuide` for the text being typed. The guide's sentences are
  /// English (AI apps read them too); the catalog carries their translations.
  @ViewBuilder
  private var warningsList: some View {
    let warnings = SystemPromptSectionGuide.warnings(for: section, text: text, legacyActive: false)
    if !warnings.isEmpty {
      VStack(alignment: .leading, spacing: 4) {
        ForEach(warnings, id: \.self) { warning in
          Label {
            Text(Bundle.main.localizedString(forKey: warning, value: warning, table: nil))
              .fixedSize(horizontal: false, vertical: true)
          } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
              .foregroundStyle(.orange)
          }
          .font(.footnote)
          .foregroundStyle(.secondary)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  private func readOnlyText(_ content: String) -> some View {
    ScrollView {
      Text(content)
        .font(.system(.footnote, design: .monospaced))
        .foregroundStyle(.secondary)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
    }
    .frame(maxHeight: 220)
    .background(Color(nsColor: .textBackgroundColor).opacity(0.5))
    .cornerRadius(SettingsConstants.cornerRadius)
  }

  private func convertLegacyPrompt() {
    flush()
    convertFailed = !SystemPromptsStore.shared.convertLegacyToAdditions(section)
    showsLegacyPrompt = false
    load(resetBaseline: true)
  }

  private func unreadableBanner(reason: String) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Label("Your saved prompts can’t be read", systemImage: "exclamationmark.triangle.fill")
        .font(.callout.weight(.semibold))
        .foregroundStyle(.orange)
      Text(
        "macOS blocked WhisperShortcut from reading system-prompts.md (\(reason)). Until that is fixed, the app uses its default prompts. Your file has not been changed. This happens when a different build of WhisperShortcut created the file. Quit and reopen WhisperShortcut, and click Allow when macOS asks about data from other apps. If macOS doesn't ask, install WhisperShortcut again from where you got it (App Store or website)."
      )
      .font(.footnote)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
      .textSelection(.enabled)
      HStack(spacing: 12) {
        Button("Try again") { load(resetBaseline: true) }
          .buttonStyle(.bordered)
          .font(.callout)
          .pointerCursorOnHover()
      }
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Color.orange.opacity(0.1))
    .cornerRadius(SettingsConstants.cornerRadius)
  }

  /// Shown for the sections Chat can write (`ChatToolRegistry.editableInstructionSections`).
  /// A section Chat cannot change stays silent: advertising a shortcut that does nothing is
  /// worse than not advertising it. Dictation Only hides Chat, so every hint stays off.
  private var chatEditingHint: String? {
    Self.chatEditingHint(for: section, dictationOnly: DictationOnlyMode.isEnabled)
  }

  static func chatEditingHint(for section: SystemPromptSection, dictationOnly: Bool) -> String? {
    guard !dictationOnly else { return nil }
    guard ChatToolRegistry.editableInstructionSections.values.contains(section) else { return nil }
    if section == .whisperGlossary {
      return String(localized: "You can also add terms by asking in Chat — e.g. “Kimi is spelled with one m”.")
    }
    return String(localized: "You can also change this by asking in Chat. Chat can edit dictation, Dictate Prompt, Chat and the glossary, for example “when I say correct, never translate”. Edits made there land in this text.")
  }

  /// Our own save comes back trimmed, and an emptied field comes back as an empty body,
  /// so neither is an outside change.
  static func isOwnSave(onDisk: String?, lastSaved: String) -> Bool {
    let onDiskBody = (onDisk ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    return onDiskBody == lastSaved.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Save rule. Only the glossary is a line list Chat appends to while the user is typing
  /// (`remember_dictation_term`): there the user's deletions win and lines added on disk since
  /// the last load or save are kept (same merge as Chat memory / folder map). Prose prompts are
  /// saved as edited, since a line merge would append changed lines and contradict itself.
  static func textToSave(
    section: SystemPromptSection, edited: String, loaded: String, onDisk: String
  ) -> String {
    guard section == .whisperGlossary else { return edited }
    return LineListMerge.textToSave(edited: edited, loaded: loaded, onDisk: onDisk)
  }

  /// `resetBaseline` is true when the page opens: the loaded text becomes what Revert returns to.
  /// File-change notifications reload with it false and do nothing while edits are unsaved, when
  /// the disk body is our own trimmed or emptied save, or when the loaded text already matches.
  private func load(resetBaseline: Bool) {
    // Treat a missing OR empty section as "not customized" and fall back to the
    // default, matching the runtime loaders in SystemPromptsStore. A header can
    // exist with an empty body when the file predates this section and was
    // rewritten by formatContent while saving another section.
    let saved = SystemPromptsStore.shared.loadSection(section)?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    unreadableReason = SystemPromptsStore.shared.unreadableReason
    if isAdditions { legacyPrompt = SystemPromptsStore.shared.legacyFullPrompt(for: section) }
    let content = (saved?.isEmpty ?? true) ? defaultContent : saved!
    if !resetBaseline
      && (text != lastSavedText
        || Self.isOwnSave(onDisk: saved, lastSaved: lastSavedText)
        || content == lastSavedText) { return }
    autosaveTask?.cancel()
    lastSavedText = content
    text = content
    if resetBaseline { openedText = content }
  }

  private func scheduleAutosave() {
    guard text != lastSavedText, unreadableReason == nil else { return }
    autosaveTask?.cancel()
    autosaveTask = Task { @MainActor in
      try? await Task.sleep(for: Self.autosaveDelay)
      guard !Task.isCancelled else { return }
      save()
    }
  }

  /// Saves pending edits now (view going away, window closing, app quitting).
  private func flush() {
    autosaveTask?.cancel()
    autosaveTask = nil
    save()
  }

  private func save() {
    guard text != lastSavedText, unreadableReason == nil else { return }
    let onDisk = section == .whisperGlossary
      ? (SystemPromptsStore.shared.loadSection(section) ?? "") : ""
    let toSave = Self.textToSave(
      section: section, edited: text, loaded: lastSavedText, onDisk: onDisk)
    let previous = lastSavedText
    // Set before writing: the store posts `.contextFileDidUpdate` synchronously, and `load` must
    // see this text as already saved rather than reload over it. Assign `lastSavedText` first
    // so a merge that updates `text` does not schedule another autosave.
    lastSavedText = toSave
    if toSave != text { text = toSave }
    if SystemPromptsStore.shared.updateSection(section, content: toSave, source: .settings) {
      saveFailed = false
    } else {
      lastSavedText = previous
      saveFailed = true
      unreadableReason = SystemPromptsStore.shared.unreadableReason
    }
  }

  private func revert() {
    text = openedText
  }

  private func openFile() {
    let url = SystemPromptsStore.shared.systemPromptsFileURL
    if FileManager.default.fileExists(atPath: url.path) {
      NSWorkspace.shared.open(url)
    } else {
      NSWorkspace.shared.open(url.deletingLastPathComponent())
    }
  }
}

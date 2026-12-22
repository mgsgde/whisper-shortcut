//
//  SettingsTransferSection.swift
//  WhisperShortcut
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// "Export settings…" / "Import settings…" in Data & Reset: carries a tested setup (templates,
/// glossary, instructions, model choice, quick prompts, commands) to another computer, Mac or
/// Windows. The file format is shared with the Windows app; the logic is `SettingsTransfer`.
struct SettingsTransferSection: View {
  @State private var pending: PendingImport?
  @State private var status: String?
  @State private var errorMessage: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(alignment: .center, spacing: 12) {
        Button(action: exportSettings) {
          Label("Export settings…", systemImage: "square.and.arrow.up")
            .font(.callout)
        }
        .buttonStyle(.bordered)
        .help("Save templates, glossary, instructions, model choice, quick prompts and commands to a file")
        .pointerCursorOnHover()

        Button(action: pickImportFile) {
          Label("Import settings…", systemImage: "square.and.arrow.down")
            .font(.callout)
        }
        .buttonStyle(.bordered)
        .help("Load a settings file from another Mac or from WhisperShortcut for Windows. You see what changes before anything is applied.")
        .pointerCursorOnHover()
      }

      Text("Move a tested setup to another computer, Mac or Windows. API keys, shortcuts and usage data are never part of the file.")
        .font(.caption)
        .foregroundColor(.secondary)
        .fixedSize(horizontal: false, vertical: true)

      if let status {
        Label(status, systemImage: "checkmark.circle")
          .font(.caption)
          .foregroundColor(.secondary)
      }
      if let errorMessage {
        Label(errorMessage, systemImage: "exclamationmark.triangle")
          .font(.caption)
          .foregroundColor(.orange)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .onAppear {
      // Test profile only: the Open panel cannot be driven there.
      if pending == nil, let path = TestProfileOverrides.current.importSettingsFile {
        importFile(at: URL(fileURLWithPath: path))
      }
    }
    .sheet(item: $pending) { pending in
      SettingsImportPreviewSheet(
        plan: pending.plan,
        onApply: { applyImport(pending.file) },
        onCancel: { self.pending = nil })
    }
  }

  // MARK: - Export

  private func exportSettings() {
    status = nil
    errorMessage = nil
    let panel = NSSavePanel()
    panel.nameFieldStringValue = Self.suggestedFileName(date: Date())
    panel.canCreateDirectories = true
    panel.message = String(localized: "Save your WhisperShortcut setup. Import it on the other computer in Settings → General → Data & Reset.")
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      try SettingsTransfer.export(env: .live).write(to: url, options: .atomic)
      status = String(localized: "Settings exported to \(url.lastPathComponent).")
    } catch {
      DebugLogger.logError("SETTINGS-TRANSFER: export failed: \(error.logDescription)")
      errorMessage = String(localized: "Could not save the file. Pick another folder and try again.")
    }
  }

  static func suggestedFileName(date: Date) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd"
    let stem = String(localized: "WhisperShortcut-Settings")
    return "\(stem)-\(formatter.string(from: date)).\(SettingsTransfer.fileExtension)"
  }

  // MARK: - Import

  private func pickImportFile() {
    status = nil
    errorMessage = nil
    let panel = NSOpenPanel()
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = false
    panel.allowedContentTypes = [.json]
    panel.message = String(localized: "Choose a WhisperShortcut settings file (.whispershortcut.json).")
    guard panel.runModal() == .OK, let url = panel.url else { return }
    importFile(at: url)
  }

  private func importFile(at url: URL) {
    do {
      let data = try Data(contentsOf: url)
      let file = try SettingsTransfer.decode(data)
      pending = PendingImport(file: file, plan: SettingsTransfer.preview(file, env: .live))
    } catch let error as SettingsTransferError {
      errorMessage = Self.message(for: error)
    } catch {
      DebugLogger.logError("SETTINGS-TRANSFER: read failed: \(error.logDescription)")
      errorMessage = Self.message(for: .unreadable)
    }
  }

  private func applyImport(_ file: SettingsTransferFile) {
    let result = SettingsTransfer.apply(file, env: .live)
    pending = nil
    status = Self.summary(of: result)
  }

  static func message(for error: SettingsTransferError) -> String {
    switch error {
    case .unreadable:
      return String(localized: "This file could not be read. Export it again on the other computer.")
    case .notASettingsFile:
      return String(localized: "This is not a WhisperShortcut settings file.")
    case .newerVersion:
      return String(localized: "This file comes from a newer WhisperShortcut. Update the app, then import it again.")
    }
  }

  static func summary(of result: SettingsImportResult) -> String {
    if result.failures > 0 {
      return String(localized: "Settings imported. \(result.failures) item(s) could not be applied, see the log.")
    }
    return String(localized: "Settings imported.")
  }
}

/// One file picked for import, with what applying it would change. `.sheet(item:)` needs an id.
private struct PendingImport: Identifiable {
  let id = UUID()
  let file: SettingsTransferFile
  let plan: SettingsImportPlan
}

// MARK: - Preview sheet

/// What an import adds, replaces and leaves out, shown before anything is written.
struct SettingsImportPreviewSheet: View {
  let plan: SettingsImportPlan
  let onApply: () -> Void
  let onCancel: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      VStack(alignment: .leading, spacing: 4) {
        Text("Import settings")
          .font(.headline)
        Text(sourceLine)
          .font(.caption)
          .foregroundColor(.secondary)
      }

      if plan.hasOtherPlatformSection && !plan.hasMacSection {
        SettingsCallout(
          symbol: "info.circle", tint: .blue,
          title: "This file comes from WhisperShortcut for Windows",
          detail: "Only templates and glossary are imported. Instructions and model choice work differently there, so they stay as they are on this Mac."
        ) { EmptyView() }
      }

      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          if plan.isEmpty {
            Text("Nothing to change. Everything in this file is already set up on this Mac.")
              .font(.callout)
              .foregroundColor(.secondary)
          }
          templatesGroup
          glossaryGroup
          promptsGroup
          settingsGroup
          commandsGroup
          skippedGroup
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .frame(maxHeight: 380)

      Text("Nothing is deleted. Templates keep their shortcuts; new templates get none.")
        .font(.caption)
        .foregroundColor(.secondary)

      HStack {
        Spacer()
        Button("Cancel", action: onCancel)
          .keyboardShortcut(.cancelAction)
        Button("Apply", action: onApply)
          .keyboardShortcut(.defaultAction)
          .buttonStyle(.borderedProminent)
          .disabled(plan.isEmpty)
      }
    }
    .padding(20)
    .frame(width: 540)
  }

  private var sourceLine: String {
    let platform = plan.sourcePlatform == "windows" ? "Windows" : "Mac"
    if let version = plan.sourceAppVersion, !version.isEmpty {
      return String(localized: "From WhisperShortcut \(version) for \(platform)")
    }
    return String(localized: "From WhisperShortcut for \(platform)")
  }

  // MARK: Groups

  @ViewBuilder private var templatesGroup: some View {
    if !plan.templatesAdded.isEmpty || !plan.templatesReplaced.isEmpty {
      PreviewGroup(title: "Templates", systemImage: "doc.text") {
        if !plan.templatesAdded.isEmpty {
          PreviewLine(label: String(localized: "New"), value: plan.templatesAdded.map(\.name).joined(separator: ", "))
        }
        if !plan.templatesReplaced.isEmpty {
          PreviewLine(label: String(localized: "Replaced"), value: plan.templatesReplaced.map(\.name).joined(separator: ", "))
        }
      }
    }
  }

  @ViewBuilder private var glossaryGroup: some View {
    if !plan.glossaryAdded.isEmpty {
      PreviewGroup(title: "Glossary", systemImage: "character.book.closed") {
        PreviewLine(
          label: String(localized: "\(plan.glossaryAdded.count) new"),
          value: Self.abbreviated(plan.glossaryAdded, limit: 12))
        if plan.glossaryAlreadyPresent > 0 {
          Text("\(plan.glossaryAlreadyPresent) term(s) already in your glossary")
            .font(.caption)
            .foregroundColor(.secondary)
        }
      }
    }
  }

  @ViewBuilder private var promptsGroup: some View {
    if !plan.promptsReplaced.isEmpty {
      PreviewGroup(title: "Additional instructions", systemImage: "text.alignleft") {
        PreviewLine(
          label: String(localized: "Replaced"),
          value: plan.promptsReplaced.map { Self.promptTitle($0.name) }.joined(separator: ", "))
      }
    }
  }

  @ViewBuilder private var settingsGroup: some View {
    if !plan.settingsChanged.isEmpty {
      PreviewGroup(title: "Models and settings", systemImage: "slider.horizontal.3") {
        ForEach(plan.settingsChanged, id: \.id) { change in
          PreviewLine(label: Self.settingTitle(change.id), value: Self.label(change.toLabel, change.to))
        }
      }
    }
  }

  @ViewBuilder private var commandsGroup: some View {
    if !plan.commandsAdded.isEmpty || !plan.commandsReplaced.isEmpty {
      PreviewGroup(title: "Commands", systemImage: "command") {
        if !plan.commandsAdded.isEmpty {
          PreviewLine(label: String(localized: "New"), value: plan.commandsAdded.map { "/" + $0.name }.joined(separator: ", "))
        }
        if !plan.commandsReplaced.isEmpty {
          PreviewLine(label: String(localized: "Replaced"), value: plan.commandsReplaced.map { "/" + $0.name }.joined(separator: ", "))
        }
      }
    }
  }

  @ViewBuilder private var skippedGroup: some View {
    if !plan.settingsSkipped.isEmpty || !plan.glossarySkipped.isEmpty || !plan.commandsSkipped.isEmpty
      || plan.templatesSkipped > 0
    {
      PreviewGroup(title: "Not imported", systemImage: "minus.circle") {
        ForEach(Self.skipReasons, id: \.self) { reason in
          let titles = plan.settingsSkipped.filter { $0.reason == reason }.map { Self.settingTitle($0.id) }
          if !titles.isEmpty {
            PreviewLine(label: titles.joined(separator: ", "), value: Self.skipText(reason))
          }
        }
        if !plan.glossarySkipped.isEmpty {
          PreviewLine(
            label: String(localized: "Glossary"),
            value: String(localized: "\(plan.glossarySkipped.count) entry(s) are not terms or no longer fit."))
        }
        if !plan.commandsSkipped.isEmpty {
          PreviewLine(
            label: String(localized: "Commands"),
            value: plan.commandsSkipped.map { "/" + $0.name }.joined(separator: ", "))
        }
        if plan.templatesSkipped > 0 {
          PreviewLine(
            label: String(localized: "Templates"),
            value: String(localized: "\(plan.templatesSkipped) without name or text"))
        }
      }
    }
  }

  // MARK: Helpers

  static func abbreviated(_ items: [String], limit: Int) -> String {
    guard items.count > limit else { return items.joined(separator: ", ") }
    let shown = items.prefix(limit).joined(separator: ", ")
    return String(localized: "\(shown) and \(items.count - limit) more")
  }

  static let skipReasons: [SettingsImportPlan.SettingSkip.Reason] = [
    .needsSetup, .invalidValue, .unknownSetting, .notTransferred,
  ]

  static func skipText(_ reason: SettingsImportPlan.SettingSkip.Reason) -> String {
    switch reason {
    case .needsSetup:
      return String(localized: "needs an API key or a model download on this Mac first. Set it up, then import again.")
    case .invalidValue:
      return String(localized: "value is unknown, invalid or not available on this Mac.")
    case .unknownSetting:
      return String(localized: "not known to this version of the app.")
    case .notTransferred:
      return String(localized: "never imported. Turn it on yourself in Settings → Dictate Prompt.")
    }
  }

  /// Own localized titles: the catalog's titles are English text for AI apps.
  static func settingTitle(_ id: String) -> String {
    switch id {
    case "dictation.transcription_model": return String(localized: "Dictation model")
    case "dictate_prompt.model": return String(localized: "Dictate Prompt model")
    case "chat.model": return String(localized: "Chat model")
    case "meetings.transcription_model": return String(localized: "Meeting transcription model")
    case "meetings.summary_model": return String(localized: "Meeting summary model")
    case "read_aloud.model": return String(localized: "Read Aloud model")
    case "improvement.model": return String(localized: "Writing Style model")
    case "chat.openrouter_model_id": return String(localized: "OpenRouter chat model")
    case "dictation.openrouter_model_id": return String(localized: "OpenRouter dictation model")
    case "dictate_prompt.quick_prompts": return String(localized: "Quick prompts")
    case "writing_style.enabled": return String(localized: "Use my writing style")
    default: return id
    }
  }

  static func promptTitle(_ name: String) -> String {
    switch name {
    case "dictation": return String(localized: "Dictate")
    case "dictate_prompt": return "Dictate Prompt"
    case "chat": return "Chat"
    case "read_aloud_rewrite": return "Read Aloud"
    default: return name
    }
  }

  static func label(_ optionLabel: String?, _ value: SettingsTransferValue) -> String {
    if let optionLabel { return optionLabel }
    switch value {
    case .bool(let on): return on ? String(localized: "On") : String(localized: "Off")
    case .string(let text): return text
    case .strings(let list): return list.isEmpty ? String(localized: "None") : list.joined(separator: " · ")
    }
  }
}

private struct PreviewGroup<Content: View>: View {
  let title: LocalizedStringKey
  let systemImage: String
  @ViewBuilder let content: Content

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Label(title, systemImage: systemImage)
        .font(.callout.weight(.semibold))
      VStack(alignment: .leading, spacing: 4) { content }
        .padding(.leading, 24)
    }
  }
}

private struct PreviewLine: View {
  let label: String
  let value: String

  init(label: String, value: String) {
    self.label = label
    self.value = value
  }

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 8) {
      Text(label)
        .font(.callout)
        .foregroundColor(.secondary)
      Text(value)
        .font(.callout)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
    }
  }
}

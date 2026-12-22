import AppKit
import Foundation
import HotKey
import Testing

@testable import WhisperShortcut_AppStore

/// Export and import of a settings file. The harness never touches the user's stores.
@MainActor
@Suite("Settings transfer")
struct SettingsTransferTests {

  @Test("Export decodes back to the same file, without shortcuts or keys")
  func exportRoundTrip() throws {
    let harness = TransferHarness()
    let kept = UUID(uuidString: "10000000-0000-0000-0000-000000000001")!
    harness.templates = [
      DictationTemplate(
        id: kept, name: "  Behandlung  ", instructions: "Write a note",
        shortcut: ShortcutDefinition(key: .a, modifiers: [.command])),
      DictationTemplate(name: "Blank", instructions: "   "),
    ]
    harness.sections[.dictationAdditions] = "  \n"
    harness.sections[.chat] = "Be concise"
    harness.glossary = "Osteopathie\nFaszien (not \"Faszin\")"
    harness.chatModel = "a"
    harness.writingStyle = true
    harness.quickPrompts = ["One", "Two"]
    harness.commands = [
      UserCommand(
        name: "brief", label: "Brief", description: "A letter", scope: .chat, body: "Write a letter",
        fileURL: URL(fileURLWithPath: "/tmp/brief.md"))
    ]

    let data = SettingsTransfer.export(env: harness.env())
    let json = String(decoding: data, as: UTF8.self)
    let outsideTheFormatName = json.replacingOccurrences(of: "whispershortcut", with: "")
    #expect(!outsideTheFormatName.contains("shortcut"))
    #expect(!json.contains("\"shortcut\""))
    #expect(!json.contains("apiKey"))

    let file = try SettingsTransfer.decode(data)
    #expect(file.format == SettingsTransfer.format)
    #expect(file.version == SettingsTransfer.version)
    #expect(file.source?.platform == "mac")
    #expect(file.source?.appVersion == "9.23")
    #expect(file.exportedAt == "2026-12-17T10:00:00Z")
    #expect(file.windows == nil)
    #expect(file.templates == [SettingsTransferTemplate(name: "Behandlung", instructions: "Write a note")])
    #expect(file.glossary == ["Osteopathie", "Faszien (not \"Faszin\")"])
    #expect(file.mac?.systemPrompts?["dictation"] == nil)
    #expect(file.mac?.systemPrompts?["chat"] == "Be concise")
    #expect(file.mac?.settings?["chat.model"] == .string("a"))
    #expect(file.mac?.settings?["writing_style.enabled"] == nil)
    #expect(file.mac?.settings?["dictate_prompt.quick_prompts"] == .strings(["One", "Two"]))
    let settingIDs = Set(file.mac?.settings?.keys.map { $0 } ?? [])
    #expect(settingIDs.isSubset(of: Set(SettingsTransfer.macSettingIDs)))
    #expect(!settingIDs.contains("shortcuts.dictate"))
    #expect(!settingIDs.contains("secrets.apiKey"))
    #expect(file.mac?.commands?.first?.name == "brief")
    #expect(file.mac?.commands?.first?.scope == "chat")
    #expect(file.mac?.commands?.first?.text == "Write a letter")

    let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let templates = try #require(root["templates"] as? [[String: Any]])
    #expect(templates.allSatisfy { Set($0.keys) == ["instructions", "name"] })
  }

  @Test("Commands are read from disk even when no chat has loaded them")
  func storedCommandsReloads() throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("settings-transfer-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try "---\nscope: chat\nlabel: Brief\n---\nWrite a letter\n".write(
      to: directory.appendingPathComponent("brief.md"), atomically: true, encoding: .utf8)

    let store = UserCommandStore(directoryURL: directory)
    #expect(store.commands.isEmpty)
    #expect(SettingsTransferEnvironment.storedCommands(in: store).map(\.name) == ["brief"])
  }

  @Test("A same-name template is updated in place and a new one is appended")
  func templatesMerge() {
    let harness = TransferHarness()
    let kept = UUID(uuidString: "20000000-0000-0000-0000-000000000002")!
    let stay = UUID(uuidString: "30000000-0000-0000-0000-000000000003")!
    let shortcut = ShortcutDefinition(key: .b, modifiers: [.command])
    harness.templates = [
      DictationTemplate(id: kept, name: "Behandlung", instructions: "Alt", shortcut: shortcut),
      DictationTemplate(id: stay, name: "Bleibt", instructions: "Stay"),
    ]
    let file = SettingsTransferFile(
      format: SettingsTransfer.format, version: 1,
      templates: [
        SettingsTransferTemplate(name: "behandlung ", instructions: "Neue Fassung"),
        SettingsTransferTemplate(name: "  ", instructions: "Missing name"),
        SettingsTransferTemplate(name: "Extra", instructions: "   "),
        SettingsTransferTemplate(name: "Extra", instructions: "Fresh"),
      ])

    let plan = SettingsTransfer.preview(file, env: harness.env())
    #expect(plan.templatesReplaced.map(\.id) == [kept])
    #expect(plan.templatesReplaced.first?.name == "Behandlung")
    #expect(plan.templatesReplaced.first?.instructions == "Neue Fassung")
    #expect(plan.templatesAdded.map(\.name) == ["Extra"])
    #expect(plan.templatesUnchanged == 0)
    #expect(plan.templatesSkipped == 2)
    #expect(harness.savedTemplates.isEmpty)

    let result = SettingsTransfer.apply(file, env: harness.env())
    #expect(result.templatesReplaced == 1)
    #expect(result.templatesAdded == 1)
    #expect(harness.savedTemplates.count == 1)
    let saved = harness.templates
    #expect(saved.count == 3)
    #expect(saved[0].id == kept)
    #expect(saved[0].name == "Behandlung")
    #expect(saved[0].instructions == "Neue Fassung")
    #expect(saved[0].shortcut == shortcut)
    #expect(saved[1].id == stay)
    #expect(saved[1].instructions == "Stay")
    #expect(saved[1].shortcut == nil)
    #expect(saved[2].name == "Extra")
    #expect(saved[2].instructions == "Fresh")
    #expect(saved[2].shortcut == nil)
  }

  @Test("Glossary import keeps an existing term and an annotation")
  func glossaryMergesTerms() {
    let harness = TransferHarness()
    harness.glossary = "Osteopathie"
    let file = SettingsTransferFile(
      format: SettingsTransfer.format, version: 1,
      glossary: ["Osteopathie", "Faszien (not \"Faszin\")", "This is a whole sentence and not a term at all"])

    let plan = SettingsTransfer.preview(file, env: harness.env())
    #expect(plan.glossaryAdded == ["Faszien"])
    #expect(plan.glossaryAlreadyPresent == 1)
    #expect(plan.glossarySkipped.count == 1)

    let result = SettingsTransfer.apply(file, env: harness.env())
    #expect(result.glossaryAdded == 1)
    #expect(harness.merged == [file.glossary ?? []])
    let entries = GlossaryLearning.entries(in: harness.glossary)
    #expect(entries.map(\.term) == ["Osteopathie", "Faszien"])
    #expect(entries[1].rejected == ["Faszin"])
  }

  @Test("A Windows file applies shared sections and leaves the Mac ones alone")
  func windowsFileIsSharedOnly() throws {
    let harness = TransferHarness()
    harness.templates = [DictationTemplate(name: "Bleibt", instructions: "Stay")]
    harness.glossary = "Osteopathie"
    harness.sections[.chat] = "Leave this"
    harness.chatModel = "a"
    harness.commands = [
      UserCommand(
        name: "note", label: "Note", description: "d", scope: .chat, body: "Body",
        fileURL: URL(fileURLWithPath: "/tmp/note.md"))
    ]
    let raw = """
    {
      "format": "whispershortcut-settings",
      "version": 1,
      "source": { "platform": "windows", "appVersion": "1.0" },
      "templates": [{ "name": "Neu", "instructions": "Fresh" }],
      "glossary": ["Sakrum"],
      "windows": { "theme": "dark", "nested": { "a": 1 } }
    }
    """
    let file = try SettingsTransfer.decode(Data(raw.utf8))
    let plan = SettingsTransfer.preview(file, env: harness.env())
    #expect(plan.hasMacSection == false)
    #expect(plan.hasOtherPlatformSection == true)
    #expect(plan.sourcePlatform == "windows")
    #expect(plan.sourceAppVersion == "1.0")
    #expect(plan.promptsReplaced.isEmpty)
    #expect(plan.settingsChanged.isEmpty)
    #expect(plan.commandsAdded.isEmpty)
    #expect(plan.isEmpty == false)

    _ = SettingsTransfer.apply(file, env: harness.env())
    #expect(harness.templates.map(\.name) == ["Bleibt", "Neu"])
    #expect(harness.templates[1].shortcut == nil)
    #expect(GlossaryLearning.entries(in: harness.glossary).map(\.term) == ["Osteopathie", "Sakrum"])
    #expect(harness.sections[.chat] == "Leave this")
    #expect(harness.updated.isEmpty)
    #expect(harness.chatModel == "a")
    #expect(harness.shortcutApplied == false)
    #expect(harness.savedCommands.isEmpty)
    #expect(harness.posts == 0)
  }

  @Test("Decode rejects a foreign file, a newer version, and garbage")
  func decodeErrors() throws {
    #expect(throws: SettingsTransferError.notASettingsFile) {
      try SettingsTransfer.decode(Data(#"{"format":"other","version":1}"#.utf8))
    }
    #expect(throws: SettingsTransferError.newerVersion(2)) {
      try SettingsTransfer.decode(Data(#"{"format":"whispershortcut-settings","version":2}"#.utf8))
    }
    #expect(throws: SettingsTransferError.unreadable) {
      try SettingsTransfer.decode(Data("not json".utf8))
    }
    // A newer version may change any other field's type.
    #expect(throws: SettingsTransferError.newerVersion(2)) {
      try SettingsTransfer.decode(
        Data(#"{"format":"whispershortcut-settings","version":2,"templates":{"a":1},"mac":[]}"#.utf8))
    }
    for foreign in [#"{"name":"x","version":"3"}"#, #"{"format":7}"#, "[1,2]", "42"] {
      #expect(throws: SettingsTransferError.notASettingsFile) {
        try SettingsTransfer.decode(Data(foreign.utf8))
      }
    }
    #expect(throws: SettingsTransferError.unreadable) {
      try SettingsTransfer.decode(
        Data(#"{"format":"whispershortcut-settings","version":1,"templates":"x"}"#.utf8))
    }
    let unversioned = try SettingsTransfer.decode(
      Data(#"{"format":"whispershortcut-settings","glossary":["Sakrum"]}"#.utf8))
    #expect(unversioned.version == 1)
    #expect(unversioned.glossary == ["Sakrum"])
    let extra = try SettingsTransfer.decode(
      Data(#"{"format":"whispershortcut-settings","version":1,"unknown":{"x":1}}"#.utf8))
    #expect(extra.version == 1)
    #expect(extra.mac == nil)
  }

  @Test("A setting that fails validation is skipped, and shortcuts are ignored")
  func settingsFilter() {
    let harness = TransferHarness()
    harness.chatModel = "a"
    harness.quickPrompts = []
    let file = SettingsTransferFile(
      format: SettingsTransfer.format, version: 1,
      mac: SettingsTransferMac(settings: [
        "dictation.transcription_model": .string("missing"),
        "chat.model": .string("b"),
        "writing_style.enabled": .bool(true),
        "dictate_prompt.quick_prompts": .strings(["Hi"]),
        "shortcuts.dictate": .string("should-ignore"),
        "secrets.apiKey": .string("sk-test"),
        "improvement.model": .string("z"),
      ]))

    let plan = SettingsTransfer.preview(file, env: harness.env())
    #expect(plan.settingsSkipped.contains { $0.id == "chat.model" && $0.reason == .needsSetup })
    #expect(plan.settingsSkipped.contains { $0.id == "improvement.model" && $0.reason == .needsSetup })
    #expect(plan.settingsSkipped.contains { $0.id == "dictation.transcription_model" && $0.reason == .unknownSetting })
    #expect(!plan.settingsSkipped.contains { $0.id == "shortcuts.dictate" })
    #expect(plan.settingsSkipped.contains { $0.id == "writing_style.enabled" && $0.reason == .notTransferred })
    #expect(!plan.settingsChanged.contains { $0.id == "writing_style.enabled" })
    #expect(!plan.settingsChanged.contains { $0.id == "shortcuts.dictate" })
    let quick = plan.settingsChanged.first { $0.id == "dictate_prompt.quick_prompts" }
    #expect(quick?.from == .strings([]))
    #expect(quick?.to == .strings(["Hi"]))
    #expect(quick?.fromLabel == nil)
    #expect(quick?.toLabel == nil)

    let labeled = SettingsTransfer.preview(
      SettingsTransferFile(
        format: SettingsTransfer.format, version: 1,
        mac: SettingsTransferMac(settings: ["chat.model": .string("c")])),
      env: harness.env())
    let model = labeled.settingsChanged.first { $0.id == "chat.model" }
    #expect(model?.from == .string("a"))
    #expect(model?.to == .string("c"))
    #expect(model?.fromLabel == "Alpha")
    #expect(model?.toLabel == "Gamma")

    let result = SettingsTransfer.apply(file, env: harness.env())
    #expect(result.settingsChanged == 1)
    #expect(result.failures == 0)
    #expect(harness.chatModel == "a")
    #expect(harness.improvementApplied == false)
    #expect(harness.shortcutApplied == false)
    #expect(harness.quickPrompts == ["Hi"])
    #expect(harness.writingStyle == false)
    #expect(harness.writingStyleApplied == false)
    #expect(harness.posts == 1)
  }

  @Test("A rejected value is reported as invalid, one without a key as needing setup")
  func settingSkipReasons() {
    let harness = TransferHarness()
    func reason(_ id: String, _ value: SettingsTransferValue) -> SettingsImportPlan.SettingSkip.Reason? {
      SettingsTransfer.preview(
        SettingsTransferFile(
          format: SettingsTransfer.format, version: 1,
          mac: SettingsTransferMac(settings: [id: value])),
        env: harness.env()
      ).settingsSkipped.first?.reason
    }
    #expect(reason("chat.model", .string("b")) == .needsSetup)
    #expect(reason("chat.model", .string("no-such-model")) == .invalidValue)
    #expect(reason("chat.model", .bool(true)) == .invalidValue)
    #expect(reason("dictate_prompt.quick_prompts", .string("Hi")) == .invalidValue)
    #expect(reason("chat.model", .string("c")) == nil)
  }

  @Test("An empty quick prompt list is not exported and deletes nothing on import")
  func emptyQuickPromptsAreIgnored() throws {
    let harness = TransferHarness()
    let exported = try SettingsTransfer.decode(SettingsTransfer.export(env: harness.env()))
    #expect(exported.mac?.settings?["chat.model"] == .string("a"))
    #expect(exported.mac?.settings?["dictate_prompt.quick_prompts"] == nil)

    harness.quickPrompts = ["Mine"]
    for list in [[], ["", "  "]] as [[String]] {
      let file = SettingsTransferFile(
        format: SettingsTransfer.format, version: 1,
        mac: SettingsTransferMac(settings: ["dictate_prompt.quick_prompts": .strings(list)]))
      #expect(SettingsTransfer.preview(file, env: harness.env()).isEmpty)
      #expect(SettingsTransfer.apply(file, env: harness.env()).settingsChanged == 0)
      #expect(harness.quickPrompts == ["Mine"])
    }
  }

  @Test("An unreadable prompts file counts the glossary as failed, not imported")
  func unreadablePromptsFile() throws {
    let harness = TransferHarness()
    let store = try harness.useScratchPromptsStore()
    defer { harness.removeScratchDirectory() }
    let path = store.systemPromptsFileURL.path
    #expect(store.updateSection(.whisperGlossary, content: "Osteopathie", source: .settings))
    let file = SettingsTransferFile(
      format: SettingsTransfer.format, version: 1, glossary: ["Sakrum", "Faszien (not \"Faszin\")"])

    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: path)
    let refused = SettingsTransfer.apply(file, env: harness.env())
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
    #expect(refused.glossaryAdded == 0)
    #expect(refused.failures == 2)
    #expect(store.loadSection(.whisperGlossary) == "Osteopathie")

    let readable = SettingsTransfer.apply(file, env: harness.env())
    #expect(readable.glossaryAdded == 2)
    #expect(readable.failures == 0)
  }

  @Test("A section header inside imported text does not replace another section")
  func headerLinesStayInsideTheirSection() throws {
    let harness = TransferHarness()
    let store = try harness.useScratchPromptsStore()
    defer { harness.removeScratchDirectory() }
    #expect(store.updateSection(.chat, content: "My chat prompt", source: .settings))
    #expect(store.updateSection(.whisperGlossary, content: "Osteopathie\nFaszien", source: .settings))
    let file = SettingsTransferFile(
      format: SettingsTransfer.format, version: 1,
      glossary: ["=== Chat ===", "\"=== Dictate Prompt ===\"", "Sakrum"],
      mac: SettingsTransferMac(systemPrompts: [
        "dictation": "First\n  === Chat ===  \nInjected\n=== Later Section ===\nLast"
      ]))

    let plan = SettingsTransfer.preview(file, env: harness.env())
    #expect(plan.glossaryAdded == ["Sakrum"])
    #expect(plan.glossarySkipped.count == 2)
    let result = SettingsTransfer.apply(file, env: harness.env())
    #expect(result.failures == 0)
    #expect(store.loadSection(.chat) == "My chat prompt")
    #expect(store.loadSection(.whisperGlossary) == "Osteopathie\nFaszien\nSakrum")
    #expect(
      store.loadSection(.dictationAdditions)
        == "First\n== Chat ==\nInjected\n== Later Section ==\nLast")
    #expect(SettingsTransfer.preview(file, env: harness.env()).isEmpty, "a second import changes nothing")
  }

  /// `PreviewLine` takes a plain String, so a literal label would stay English.
  @Test("Preview labels are localized")
  func previewLabelsAreLocalized() throws {
    let source = try String(
      contentsOf: URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("WhisperShortcut/Settings/Tabs/General/SettingsTransferSection.swift"),
      encoding: .utf8)
    #expect(source.contains("PreviewLine("))
    #expect(!source.contains("label: \""))
  }

  @Test("An unchanged prompt is left alone and a different one is written")
  func promptsReplaceOnlyDifferences() {
    let harness = TransferHarness()
    harness.sections[.chat] = "Same text"
    harness.sections[.dictationAdditions] = "Old"
    let file = SettingsTransferFile(
      format: SettingsTransfer.format, version: 1,
      mac: SettingsTransferMac(systemPrompts: [
        "chat": "Same text",
        "dictation": "  New text  ",
        "read_aloud_rewrite": "   ",
        "unknown_section": "Nope",
      ]))

    let same = SettingsTransfer.preview(
      SettingsTransferFile(
        format: SettingsTransfer.format, version: 1,
        mac: SettingsTransferMac(systemPrompts: ["chat": "  Same text "])),
      env: harness.env())
    #expect(same.promptsReplaced.isEmpty)
    #expect(same.isEmpty)

    let plan = SettingsTransfer.preview(file, env: harness.env())
    #expect(plan.promptsReplaced.map(\.name) == ["dictation"])
    #expect(plan.promptsReplaced.first?.text == "New text")

    let result = SettingsTransfer.apply(file, env: harness.env())
    #expect(result.promptsReplaced == 1)
    #expect(harness.updated.map(\.0) == [.dictationAdditions])
    #expect(harness.updated.first?.1 == "New text")
    #expect(harness.sections[.chat] == "Same text")
  }

  @Test("An invalid command name is skipped and a new command is saved")
  func commandsFilter() {
    let harness = TransferHarness()
    harness.commands = [
      UserCommand(
        name: "note", label: "Note", description: "d", scope: .chat, body: "Body",
        fileURL: URL(fileURLWithPath: "/tmp/note.md"))
    ]
    let file = SettingsTransferFile(
      format: SettingsTransfer.format, version: 1,
      mac: SettingsTransferMac(commands: [
        SettingsTransferCommand(name: "Brief", label: "Brief", description: nil, scope: "chat", text: "Hello"),
        SettingsTransferCommand(name: "blank", scope: "chat", text: "  "),
        SettingsTransferCommand(
          name: "note", label: "Note", description: "d", scope: "chat", text: "Body"),
        SettingsTransferCommand(
          name: "brief", label: "Brief", description: "A letter", scope: "nope", text: "Write it"),
      ]))

    let plan = SettingsTransfer.preview(file, env: harness.env())
    #expect(plan.commandsSkipped.contains { $0.name == "Brief" && $0.reason == .invalidName })
    #expect(plan.commandsSkipped.contains { $0.name == "blank" && $0.reason == .empty })
    #expect(plan.commandsUnchanged == 1)
    #expect(plan.commandsAdded.map(\.name) == ["brief"])
    #expect(plan.commandsAdded.first?.scope == "both")
    #expect(plan.commandsReplaced.isEmpty)

    let unchanged = SettingsTransfer.preview(
      SettingsTransferFile(
        format: SettingsTransfer.format, version: 1,
        mac: SettingsTransferMac(commands: [
          SettingsTransferCommand(name: "note", label: "Note", description: "d", scope: "chat", text: "Body")
        ])),
      env: harness.env())
    #expect(unchanged.isEmpty)

    let result = SettingsTransfer.apply(file, env: harness.env())
    #expect(result.commandsWritten == 1)
    #expect(result.failures == 0)
    #expect(harness.savedCommands.map(\.name) == ["brief"])
    #expect(harness.savedCommands.first?.scope == "both")
    #expect(harness.savedCommands.first?.text == "Write it")
  }
}

@MainActor
private final class TransferHarness {
  var templates: [DictationTemplate] = []
  var sections: [SystemPromptSection: String] = [:]
  var glossary = ""
  var commands: [UserCommand] = []
  var chatModel = "a"
  var writingStyle = false
  var writingStyleApplied = false
  var quickPrompts: [String] = []
  var shortcutApplied = false
  var improvementApplied = false
  var savedTemplates: [[DictationTemplate]] = []
  var updated: [(SystemPromptSection, String)] = []
  var merged: [[String]] = []
  var savedCommands: [SettingsTransferCommand] = []
  var posts = 0
  private var catalog: [MCPSetting] = []
  private var promptsStore: SystemPromptsStore?
  private var scratchDirectory: URL?

  init() {
    installCatalog()
  }

  /// Prompts and glossary go through a real store on a file in a temporary directory.
  func useScratchPromptsStore() throws -> SystemPromptsStore {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("SettingsTransferTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let store = SystemPromptsStore(contextDirectoryURL: dir)
    scratchDirectory = dir
    promptsStore = store
    return store
  }

  func removeScratchDirectory() {
    if let scratchDirectory { try? FileManager.default.removeItem(at: scratchDirectory) }
  }

  func env() -> SettingsTransferEnvironment {
    var env = inMemoryEnv()
    if let store = promptsStore {
      env.loadSection = { store.loadSection($0) }
      env.updateSection = { store.updateSection($0, content: $1, source: .settingsImport) }
      env.loadGlossarySection = { store.loadSection(.whisperGlossary) }
      env.mergeGlossary = { store.mergeGlossary($0, source: .settingsImport) }
    }
    return env
  }

  private func inMemoryEnv() -> SettingsTransferEnvironment {
    SettingsTransferEnvironment(
      loadTemplates: { self.templates },
      saveTemplates: { saved in
        self.savedTemplates.append(saved)
        self.templates = saved
      },
      loadSection: { self.sections[$0] },
      updateSection: { section, text in
        self.updated.append((section, text))
        self.sections[section] = text
        return true
      },
      loadGlossarySection: { self.glossary },
      mergeGlossary: { lines in
        self.merged.append(lines)
        let applied = SystemPromptsStore.applyingGlossaryTerms(lines, to: self.glossary)
        self.glossary = applied.glossary
        return applied.results
      },
      catalog: { self.catalog },
      commands: { self.commands },
      saveCommand: { command in self.savedCommands.append(command) },
      postSettingsChanged: { self.posts += 1 },
      appVersion: "9.23",
      now: { ISO8601DateFormatter().date(from: "2026-12-17T10:00:00Z")! })
  }

  private func installCatalog() {
    catalog = [
      MCPSetting(
        id: "chat.model", title: "Chat model", category: "models",
        kind: .enumeration(options: {
          [
            MCPSetting.Option("a", "Alpha"),
            MCPSetting.Option("b", "Beta", available: false, reason: "Needs key"),
            MCPSetting.Option("c", "Gamma"),
          ]
        }),
        read: { self.chatModel },
        validate: { value in
          guard let raw = value as? String, ["a", "b", "c"].contains(raw) else { return "Unknown chat model." }
          return raw == "b" ? "not available" : nil
        },
        apply: { value in
          guard let raw = value as? String else { throw FixtureError() }
          self.chatModel = raw
        }),
      MCPSetting(
        id: "writing_style.enabled", title: "Writing style", category: "writing_style", kind: .bool,
        read: { self.writingStyle },
        validate: { $0 is Bool ? nil : "bool" },
        apply: { value in
          guard let flag = value as? Bool else { throw FixtureError() }
          self.writingStyle = flag
          self.writingStyleApplied = true
        }),
      MCPSetting(
        id: "dictate_prompt.quick_prompts", title: "Quick prompts", category: "dictate_prompt",
        kind: .stringList(maxItems: 8, maxLength: 100),
        read: { self.quickPrompts },
        validate: { value in
          if value is [String] { return nil }
          if let list = value as? [Any], list.allSatisfy({ $0 is String }) { return nil }
          return "list"
        },
        apply: { value in
          if let list = value as? [String] {
            self.quickPrompts = list
            return
          }
          if let list = value as? [Any] {
            self.quickPrompts = list.compactMap { $0 as? String }
            return
          }
          throw FixtureError()
        }),
      MCPSetting(
        id: "improvement.model", title: "Improvement model", category: "models",
        kind: .enumeration(options: { [MCPSetting.Option("a", "Alpha")] }),
        unavailableReason: { "Needs a key" },
        read: { "a" },
        validate: { _ in nil },
        apply: { _ in self.improvementApplied = true }),
      MCPSetting(
        id: "shortcuts.dictate", title: "Dictate", category: "shortcuts", kind: .shortcut,
        read: { "bound" },
        validate: { _ in nil },
        apply: { _ in self.shortcutApplied = true }),
      MCPSetting(
        id: "secrets.apiKey", title: "Key", category: "secrets", kind: .string(maxLength: 200),
        read: { "sk-secret" },
        validate: { _ in nil },
        apply: { _ in }),
    ]
  }
}

private struct FixtureError: Error {}

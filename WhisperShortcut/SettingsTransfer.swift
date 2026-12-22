//
//  SettingsTransfer.swift
//  WhisperShortcut
//
//  Export and import of the user's setup as one JSON file shared with the Windows app.
//  The core returns ids and values. Settings copy maps those to text.
//

import Foundation

// MARK: - File

/// One `whispershortcut-settings` document. Every field except `format` may be missing. Keys this
/// build does not know are ignored.
struct SettingsTransferFile: Codable {
  var format: String
  var version: Int
  var exportedAt: String?
  var source: SettingsTransferSource?
  var templates: [SettingsTransferTemplate]?
  var glossary: [String]?
  var mac: SettingsTransferMac?
  /// Set when the file was written by another platform. The payload is not read.
  var windows: IgnoredSection?

  init(
    format: String, version: Int, exportedAt: String? = nil, source: SettingsTransferSource? = nil,
    templates: [SettingsTransferTemplate]? = nil, glossary: [String]? = nil,
    mac: SettingsTransferMac? = nil
  ) {
    self.format = format
    self.version = version
    self.exportedAt = exportedAt
    self.source = source
    self.templates = templates
    self.glossary = glossary
    self.mac = mac
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    format = try container.decode(String.self, forKey: .format)
    // Windows accepts a missing or non-numeric version too. `decode` has refused newer ones by now.
    version = (try? container.decode(Int.self, forKey: .version)) ?? SettingsTransfer.version
    exportedAt = try container.decodeIfPresent(String.self, forKey: .exportedAt)
    source = try container.decodeIfPresent(SettingsTransferSource.self, forKey: .source)
    templates = try container.decodeIfPresent(LossyList<SettingsTransferTemplate>.self, forKey: .templates)?.values
    glossary = try container.decodeIfPresent(LossyStringList.self, forKey: .glossary)?.values
    mac = try container.decodeIfPresent(SettingsTransferMac.self, forKey: .mac)
    windows = try container.decodeIfPresent(IgnoredSection.self, forKey: .windows)
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(format, forKey: .format)
    try container.encode(version, forKey: .version)
    try container.encodeIfPresent(exportedAt, forKey: .exportedAt)
    try container.encodeIfPresent(source, forKey: .source)
    try container.encodeIfPresent(templates, forKey: .templates)
    try container.encodeIfPresent(glossary, forKey: .glossary)
    try container.encodeIfPresent(mac, forKey: .mac)
    // `windows` is the other platform's section. This app never writes it.
  }

  private enum CodingKeys: String, CodingKey {
    case format, version, exportedAt, source, templates, glossary, mac, windows
  }
}

struct SettingsTransferSource: Codable, Equatable {
  var platform: String?
  var appVersion: String?
}

struct SettingsTransferTemplate: Codable, Equatable {
  var name: String
  var instructions: String

  init(name: String, instructions: String) {
    self.name = name
    self.instructions = instructions
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
    instructions = try container.decodeIfPresent(String.self, forKey: .instructions) ?? ""
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(name, forKey: .name)
    try container.encode(instructions, forKey: .instructions)
  }

  private enum CodingKeys: String, CodingKey {
    case name, instructions
  }
}

struct SettingsTransferMac: Codable, Equatable {
  var systemPrompts: [String: String]?
  var settings: [String: SettingsTransferValue]?
  var commands: [SettingsTransferCommand]?

  init(
    systemPrompts: [String: String]? = nil, settings: [String: SettingsTransferValue]? = nil,
    commands: [SettingsTransferCommand]? = nil
  ) {
    self.systemPrompts = systemPrompts
    self.settings = settings
    self.commands = commands
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    systemPrompts = try container.decodeIfPresent(LossyStringMap.self, forKey: .systemPrompts)?.values
    settings = try container.decodeIfPresent(LossySettings.self, forKey: .settings)?.values
    commands = try container.decodeIfPresent(LossyList<SettingsTransferCommand>.self, forKey: .commands)?.values
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encodeIfPresent(systemPrompts, forKey: .systemPrompts)
    try container.encodeIfPresent(settings, forKey: .settings)
    try container.encodeIfPresent(commands, forKey: .commands)
  }

  private enum CodingKeys: String, CodingKey {
    case systemPrompts, settings, commands
  }
}

struct SettingsTransferCommand: Codable, Equatable {
  var name: String
  var label: String?
  var description: String?
  var scope: String
  var text: String

  init(name: String, label: String? = nil, description: String? = nil, scope: String, text: String) {
    self.name = name
    self.label = label
    self.description = description
    self.scope = scope
    self.text = text
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
    label = try container.decodeIfPresent(String.self, forKey: .label)
    description = try container.decodeIfPresent(String.self, forKey: .description)
    scope = try container.decodeIfPresent(String.self, forKey: .scope) ?? ""
    text = try container.decodeIfPresent(String.self, forKey: .text) ?? ""
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(name, forKey: .name)
    try container.encodeIfPresent(label, forKey: .label)
    try container.encodeIfPresent(description, forKey: .description)
    try container.encode(scope, forKey: .scope)
    try container.encode(text, forKey: .text)
  }

  private enum CodingKeys: String, CodingKey {
    case name, label, description, scope, text
  }
}

/// A JSON bool, string, or list of strings. Anything else is not a value this transfer writes.
enum SettingsTransferValue: Codable, Equatable {
  case bool(Bool)
  case string(String)
  case strings([String])

  init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    if let value = try? container.decode(Bool.self) {
      self = .bool(value)
      return
    }
    if let value = try? container.decode(String.self) {
      self = .string(value)
      return
    }
    if let value = try? container.decode([String].self) {
      self = .strings(value)
      return
    }
    throw DecodingError.typeMismatch(
      SettingsTransferValue.self,
      DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Expected a bool, string, or list of strings"))
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .bool(let value): try container.encode(value)
    case .string(let value): try container.encode(value)
    case .strings(let value): try container.encode(value)
    }
  }
}

/// Decodes as present and encodes as `{}`. The contents belong to another platform.
struct IgnoredSection: Codable, Equatable {
  init() {}

  init(from decoder: Decoder) throws {
    _ = decoder
  }

  func encode(to encoder: Encoder) throws {
    _ = encoder.container(keyedBy: SettingsTransferDynamicKey.self)
  }
}

// MARK: - Plan

struct SettingsImportPlan: Equatable {
  struct ReplacedTemplate: Equatable {
    var id: UUID
    /// Name already stored on the template. Import does not rename it.
    var name: String
    var instructions: String
  }

  struct AddedTemplate: Equatable {
    var name: String
    var instructions: String
  }

  struct PromptChange: Equatable {
    var name: String
    var text: String
  }

  struct SettingChange: Equatable {
    var id: String
    var title: String
    var from: SettingsTransferValue?
    var to: SettingsTransferValue
    /// Option label when the setting is an enumeration. Nil for bools and string lists.
    var fromLabel: String?
    var toLabel: String?
  }

  struct SettingSkip: Equatable {
    enum Reason: Equatable {
      case unknownSetting
      /// The value is fine, but this Mac lacks the key, setup or download for it.
      case needsSetup
      /// Not a value this setting takes on this Mac.
      case invalidValue
      /// Never carried over, whatever the file says (`neverImportedSettingIDs`).
      case notTransferred
    }
    var id: String
    var reason: Reason
  }

  struct CommandSkip: Equatable {
    enum Reason: Equatable {
      case invalidName
      case empty
    }
    var name: String
    var reason: Reason
  }

  var templatesReplaced: [ReplacedTemplate] = []
  var templatesAdded: [AddedTemplate] = []
  var templatesUnchanged: Int = 0
  var templatesSkipped: Int = 0

  var glossaryAdded: [String] = []
  var glossaryAlreadyPresent: Int = 0
  var glossarySkipped: [String] = []

  var hasMacSection = false
  var hasOtherPlatformSection = false
  var sourcePlatform: String?
  var sourceAppVersion: String?
  var exportedAt: String?

  var promptsReplaced: [PromptChange] = []
  var settingsChanged: [SettingChange] = []
  var settingsSkipped: [SettingSkip] = []
  var commandsAdded: [SettingsTransferCommand] = []
  var commandsReplaced: [SettingsTransferCommand] = []
  var commandsUnchanged: Int = 0
  var commandsSkipped: [CommandSkip] = []

  /// True when the file would not add, replace, or change anything.
  var isEmpty: Bool {
    templatesReplaced.isEmpty && templatesAdded.isEmpty && glossaryAdded.isEmpty
      && promptsReplaced.isEmpty && settingsChanged.isEmpty
      && commandsAdded.isEmpty && commandsReplaced.isEmpty
  }
}

struct SettingsImportResult: Equatable {
  var templatesAdded = 0
  var templatesReplaced = 0
  var glossaryAdded = 0
  var promptsReplaced = 0
  var settingsChanged = 0
  var commandsWritten = 0
  var failures = 0
}

enum SettingsTransferError: Error, Equatable {
  case unreadable
  case notASettingsFile
  case newerVersion(Int)
}

// MARK: - Environment

/// The stores an export or import talks to. Tests pass an in-memory copy. `live` is the app.
struct SettingsTransferEnvironment {
  var loadTemplates: () -> [DictationTemplate] = { DictationTemplateStore.load() }
  var saveTemplates: ([DictationTemplate]) -> Void = { DictationTemplateStore.save($0) }
  var loadSection: (SystemPromptSection) -> String? = { SystemPromptsStore.shared.loadSection($0) }
  var updateSection: (SystemPromptSection, String) -> Bool = { section, text in
    SystemPromptsStore.shared.updateSection(section, content: text, source: .settingsImport)
  }
  var loadGlossarySection: () -> String? = { SystemPromptsStore.shared.loadSection(.whisperGlossary) }
  var mergeGlossary: ([String]) -> [SystemPromptsStore.GlossaryAppendResult] = { lines in
    SystemPromptsStore.shared.mergeGlossary(lines, source: .settingsImport)
  }
  var catalog: () -> [MCPSetting] = { MCPSettingsCatalog.build(.live) }
  var commands: () -> [UserCommand] = { SettingsTransferEnvironment.storedCommands() }
  var saveCommand: (SettingsTransferCommand) throws -> Void = { command in
    let scope = UserCommandScope(rawValue: command.scope.lowercased()) ?? .both
    try UserCommandStore.shared.save(
      name: command.name, text: command.text, scope: scope,
      label: command.label, description: command.description)
  }
  var postSettingsChanged: () -> Void = {
    NotificationCenter.default.post(name: .settingsChangedExternally, object: nil)
  }
  var appVersion: String = AppConstants.appVersion
  var now: () -> Date = { Date() }

  @MainActor
  static var live: SettingsTransferEnvironment { SettingsTransferEnvironment() }

  /// Reloads first: the store is only filled when a chat opens, never in Dictation only.
  static func storedCommands(in store: UserCommandStore = .shared) -> [UserCommand] {
    store.reload()
    return store.commands
  }
}

// MARK: - Transfer

enum SettingsTransfer {
  static let format = "whispershortcut-settings"
  static let version = 1
  static let fileExtension = "whispershortcut.json"

  /// The only settings this transfer reads or writes.
  /// A new setting is not exported until added here on purpose.
  static let macSettingIDs = [
    "dictation.transcription_model",
    "dictate_prompt.model",
    "chat.model",
    "meetings.transcription_model",
    "meetings.summary_model",
    "read_aloud.model",
    "improvement.model",
    "chat.openrouter_model_id",
    "dictation.openrouter_model_id",
    "dictate_prompt.quick_prompts",
  ]

  /// Left out of the export, and only named in the preview when a file carries them.
  /// Turning on the writing style imports sent mail, which needs the user's own consent.
  static let neverImportedSettingIDs = ["writing_style.enabled"]

  static let promptSections: [(name: String, section: SystemPromptSection)] = [
    ("dictation", .dictationAdditions),
    ("dictate_prompt", .promptModeAdditions),
    ("chat", .chat),
    ("read_aloud_rewrite", .readAloudRewrite),
  ]

  @MainActor
  static func export(env: SettingsTransferEnvironment) -> Data {
    let templates = env.loadTemplates().compactMap { template -> SettingsTransferTemplate? in
      guard !trimmed(template.instructions).isEmpty else { return nil }
      return SettingsTransferTemplate(name: trimmed(template.name), instructions: template.instructions)
    }
    let glossary = GlossaryLearning.entries(in: env.loadGlossarySection() ?? "").map { entry in
      entry.rejected.isEmpty
        ? entry.term
        : GlossaryLearning.annotatedLine(term: entry.term, rejected: entry.rejected)
    }
    var prompts: [String: String] = [:]
    for item in promptSections {
      guard let raw = env.loadSection(item.section) else { continue }
      let text = trimmed(raw)
      guard !text.isEmpty else { continue }
      prompts[item.name] = text
    }
    let catalog = env.catalog()
    var settings: [String: SettingsTransferValue] = [:]
    for id in macSettingIDs {
      guard let setting = catalog.first(where: { $0.id == id }),
        let value = transferValue(from: setting.read()), !isBlankList(value)
      else { continue }
      settings[id] = value
    }
    let commands = env.commands().map { command in
      SettingsTransferCommand(
        name: command.name, label: command.label, description: command.description,
        scope: command.scope.rawValue, text: command.body)
    }
    let file = SettingsTransferFile(
      format: format,
      version: version,
      exportedAt: iso8601String(env.now()),
      source: SettingsTransferSource(platform: "mac", appVersion: env.appVersion),
      templates: templates.isEmpty ? nil : templates,
      glossary: glossary.isEmpty ? nil : glossary,
      mac: SettingsTransferMac(
        systemPrompts: prompts.isEmpty ? nil : prompts,
        settings: settings.isEmpty ? nil : settings,
        commands: commands.isEmpty ? nil : commands))
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    return (try? encoder.encode(file)) ?? Data()
  }

  static func decode(_ data: Data) throws -> SettingsTransferFile {
    // `format` and `version` first: a newer version may have changed the type of any other field,
    // and the user must then hear "update the app", not "unreadable".
    guard let json = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) else {
      throw SettingsTransferError.unreadable
    }
    guard let root = json as? [String: Any], root["format"] as? String == format else {
      throw SettingsTransferError.notASettingsFile
    }
    if let number = root["version"] as? NSNumber, number.doubleValue > Double(version) {
      throw SettingsTransferError.newerVersion(number.intValue)
    }
    do {
      return try JSONDecoder().decode(SettingsTransferFile.self, from: data)
    } catch {
      throw SettingsTransferError.unreadable
    }
  }

  @MainActor
  static func preview(_ file: SettingsTransferFile, env: SettingsTransferEnvironment) -> SettingsImportPlan {
    var plan = SettingsImportPlan()
    plan.hasMacSection = file.mac != nil
    plan.hasOtherPlatformSection = file.windows != nil
    plan.sourcePlatform = file.source?.platform
    plan.sourceAppVersion = file.source?.appVersion
    plan.exportedAt = file.exportedAt
    fillTemplates(file, env: env, plan: &plan)
    fillGlossary(file, env: env, plan: &plan)
    if file.mac != nil {
      fillPrompts(file, env: env, plan: &plan)
      fillSettings(file, env: env, plan: &plan)
      fillCommands(file, env: env, plan: &plan)
    }
    return plan
  }

  @MainActor
  static func apply(_ file: SettingsTransferFile, env: SettingsTransferEnvironment) -> SettingsImportResult {
    let plan = preview(file, env: env)
    var result = SettingsImportResult()

    if !plan.templatesReplaced.isEmpty || !plan.templatesAdded.isEmpty {
      var templates = env.loadTemplates()
      for change in plan.templatesReplaced {
        guard let index = templates.firstIndex(where: { $0.id == change.id }) else {
          result.failures += 1
          continue
        }
        templates[index].instructions = change.instructions
        result.templatesReplaced += 1
      }
      for change in plan.templatesAdded {
        templates.append(DictationTemplate(name: change.name, instructions: change.instructions))
        result.templatesAdded += 1
      }
      env.saveTemplates(templates)
    }

    if !plan.glossaryAdded.isEmpty {
      let before = env.loadGlossarySection()
      let merged = env.mergeGlossary(glossaryLines(file).usable)
      let added = merged.reduce(0) { count, item in
        switch item {
        case .added, .learned: return count + 1
        default: return count
        }
      }
      // The merge reports what it would add even when the prompts file cannot be read or written.
      // It is one write, so an unchanged or unreadable glossary means nothing was stored.
      if let after = env.loadGlossarySection(), after != before {
        result.glossaryAdded = added
      } else {
        result.failures += added
      }
    }

    for change in plan.promptsReplaced {
      guard let section = promptSections.first(where: { $0.name == change.name })?.section else {
        result.failures += 1
        continue
      }
      if env.updateSection(section, change.text) {
        result.promptsReplaced += 1
      } else {
        result.failures += 1
      }
    }

    if !plan.settingsChanged.isEmpty {
      let catalog = env.catalog()
      for change in plan.settingsChanged {
        guard let setting = catalog.first(where: { $0.id == change.id }) else {
          result.failures += 1
          continue
        }
        do {
          try setting.apply(applyPayload(change.to))
          result.settingsChanged += 1
        } catch {
          result.failures += 1
        }
      }
      if result.settingsChanged > 0 {
        env.postSettingsChanged()
      }
    }

    for command in plan.commandsAdded + plan.commandsReplaced {
      do {
        try env.saveCommand(command)
        result.commandsWritten += 1
      } catch {
        result.failures += 1
      }
    }

    DebugLogger.log(
      "SETTINGS-TRANSFER: templates added \(result.templatesAdded), replaced \(result.templatesReplaced), glossary \(result.glossaryAdded), prompts \(result.promptsReplaced), settings \(result.settingsChanged), commands \(result.commandsWritten), failures \(result.failures)"
    )
    return result
  }

  // MARK: Preview pieces

  private static func fillTemplates(
    _ file: SettingsTransferFile, env: SettingsTransferEnvironment, plan: inout SettingsImportPlan
  ) {
    var working = env.loadTemplates()
    let originalIDs = Set(working.map(\.id))
    for entry in file.templates ?? [] {
      let name = trimmed(entry.name)
      let instructions = trimmed(entry.instructions)
      if name.isEmpty || instructions.isEmpty {
        plan.templatesSkipped += 1
        continue
      }
      guard let index = working.firstIndex(where: { namesMatch($0.name, name) }) else {
        working.append(DictationTemplate(name: name, instructions: instructions))
        plan.templatesAdded.append(.init(name: name, instructions: instructions))
        continue
      }
      let existing = working[index]
      if trimmed(existing.instructions) == instructions {
        plan.templatesUnchanged += 1
        continue
      }
      working[index].instructions = instructions
      if originalIDs.contains(existing.id) {
        if let slot = plan.templatesReplaced.firstIndex(where: { $0.id == existing.id }) {
          plan.templatesReplaced[slot].instructions = instructions
        } else {
          plan.templatesReplaced.append(
            .init(id: existing.id, name: existing.name, instructions: instructions))
        }
      } else if let slot = plan.templatesAdded.firstIndex(where: { namesMatch($0.name, name) }) {
        plan.templatesAdded[slot].instructions = instructions
      }
    }
  }

  private static func fillGlossary(
    _ file: SettingsTransferFile, env: SettingsTransferEnvironment, plan: inout SettingsImportPlan
  ) {
    let lines = glossaryLines(file)
    plan.glossarySkipped = lines.headers
    let applied = SystemPromptsStore.applyingGlossaryTerms(
      lines.usable, to: env.loadGlossarySection() ?? "")
    for item in applied.results {
      switch item {
      case .added(let term), .learned(let term, _):
        plan.glossaryAdded.append(term)
      case .duplicate:
        plan.glossaryAlreadyPresent += 1
      case .notATerm(let term), .budgetExceeded(let term):
        plan.glossarySkipped.append(term)
      }
    }
  }

  /// The prompts file separates its sections with `=== Name ===` lines. A glossary line that would
  /// be stored as one would start another section, so it is not a term.
  private static func glossaryLines(_ file: SettingsTransferFile) -> (usable: [String], headers: [String]) {
    var usable: [String] = []
    var headers: [String] = []
    for line in file.glossary ?? [] {
      let stored = SystemPromptsStore.applyingGlossaryTerms([line], to: "").glossary
      if SystemPromptSection.isHeaderLine(stored) {
        headers.append(line)
      } else {
        usable.append(line)
      }
    }
    return (usable, headers)
  }

  /// `=== Chat ===` becomes `== Chat ==`: the text stays readable but no longer starts a section of
  /// the prompts file. Splits lines the way `SystemPromptsStore` parses them.
  private static func neutralizingHeaders(_ text: String) -> String {
    text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
      guard SystemPromptSection.isHeaderLine(String(line)) else { return String(line) }
      return String(trimmed(String(line)).dropFirst().dropLast())
    }.joined(separator: "\n")
  }

  private static func fillPrompts(
    _ file: SettingsTransferFile, env: SettingsTransferEnvironment, plan: inout SettingsImportPlan
  ) {
    let prompts = file.mac?.systemPrompts ?? [:]
    for item in promptSections {
      guard let raw = prompts[item.name] else { continue }
      let text = neutralizingHeaders(trimmed(raw))
      guard !text.isEmpty else { continue }
      let current = trimmed(env.loadSection(item.section) ?? "")
      guard text != current else { continue }
      plan.promptsReplaced.append(.init(name: item.name, text: text))
    }
  }

  private static func fillSettings(
    _ file: SettingsTransferFile, env: SettingsTransferEnvironment, plan: inout SettingsImportPlan
  ) {
    let incoming = file.mac?.settings ?? [:]
    let catalog = env.catalog()
    for id in macSettingIDs {
      // An empty list has nothing to import. Applying it would delete the user's own entries.
      guard let value = incoming[id], !isBlankList(value) else { continue }
      guard let setting = catalog.first(where: { $0.id == id }) else {
        plan.settingsSkipped.append(.init(id: id, reason: .unknownSetting))
        continue
      }
      let current = transferValue(from: setting.read())
      if current == value { continue }
      let payload = applyPayload(value)
      if setting.unavailableReason() != nil {
        plan.settingsSkipped.append(.init(id: id, reason: .needsSetup))
        continue
      }
      if setting.validate(payload) != nil {
        plan.settingsSkipped.append(
          .init(id: id, reason: needsSetup(setting, value) ? .needsSetup : .invalidValue))
        continue
      }
      plan.settingsChanged.append(
        .init(
          id: setting.id, title: setting.title, from: current, to: value,
          fromLabel: current.flatMap { enumerationLabel(setting, $0) },
          toLabel: enumerationLabel(setting, value)))
    }
    for id in neverImportedSettingIDs where incoming[id] != nil {
      plan.settingsSkipped.append(.init(id: id, reason: .notTransferred))
    }
  }

  /// Whether a rejected value is a real choice that only lacks a key, setup or download here.
  private static func needsSetup(_ setting: MCPSetting, _ value: SettingsTransferValue) -> Bool {
    guard case .enumeration(let options) = setting.kind, case .string(let raw) = value else { return false }
    if let option = options().first(where: { $0.value == raw }) { return !option.available }
    // The options leave out superseded models, which the setting still accepts.
    switch setting.id {
    case "dictation.transcription_model", "meetings.transcription_model":
      return TranscriptionModel(rawValue: raw)?.pickerSetupBadge != nil
    case "read_aloud.model":
      return TTSModel(rawValue: raw)?.pickerSetupBadge != nil
    default:
      return PromptModel(rawValue: raw)?.pickerSetupBadge != nil
    }
  }

  private static func fillCommands(
    _ file: SettingsTransferFile, env: SettingsTransferEnvironment, plan: inout SettingsImportPlan
  ) {
    let existing = env.commands()
    for var command in file.mac?.commands ?? [] {
      let name = trimmed(command.name)
      guard UserCommandParser.isValidName(name) else {
        plan.commandsSkipped.append(.init(name: command.name, reason: .invalidName))
        continue
      }
      let text = trimmed(command.text)
      guard !text.isEmpty else {
        plan.commandsSkipped.append(.init(name: name, reason: .empty))
        continue
      }
      let scope = UserCommandScope(rawValue: trimmed(command.scope).lowercased()) ?? .both
      command.name = name
      command.text = text
      command.scope = scope.rawValue
      command.label = blankToNil(command.label)
      command.description = blankToNil(command.description)
      if let match = existing.first(where: { $0.name.lowercased() == name }) {
        if sameCommand(match, command, scope: scope) {
          plan.commandsUnchanged += 1
        } else {
          plan.commandsReplaced.append(command)
        }
      } else {
        plan.commandsAdded.append(command)
      }
    }
  }

  // MARK: Values

  private static func trimmed(_ text: String) -> String {
    text.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func isBlankList(_ value: SettingsTransferValue) -> Bool {
    guard case .strings(let items) = value else { return false }
    return items.allSatisfy { trimmed($0).isEmpty }
  }

  private static func blankToNil(_ text: String?) -> String? {
    guard let text else { return nil }
    let value = trimmed(text)
    return value.isEmpty ? nil : value
  }

  private static func namesMatch(_ a: String, _ b: String) -> Bool {
    trimmed(a).localizedCaseInsensitiveCompare(trimmed(b)) == .orderedSame
  }

  private static func sameCommand(
    _ existing: UserCommand, _ incoming: SettingsTransferCommand, scope: UserCommandScope
  ) -> Bool {
    guard trimmed(existing.body) == trimmed(incoming.text), existing.scope == scope else { return false }
    if let label = incoming.label, trimmed(label) != existing.label { return false }
    if let description = incoming.description, trimmed(description) != existing.description { return false }
    return true
  }

  private static func transferValue(from raw: Any) -> SettingsTransferValue? {
    if let value = raw as? Bool { return .bool(value) }
    if let value = raw as? String { return .string(value) }
    if let value = raw as? [String] { return .strings(value) }
    if let array = raw as? NSArray {
      var strings: [String] = []
      strings.reserveCapacity(array.count)
      for item in array {
        guard let string = item as? String else { return nil }
        strings.append(string)
      }
      return .strings(strings)
    }
    return nil
  }

  /// Bool and String pass through. A string list is an `NSArray` so catalog validators that
  /// check `[Any]` and callers that check `[String]` both see it. A Swift `[String]` boxed as
  /// `Any` does not bridge to `[Any]`.
  private static func applyPayload(_ value: SettingsTransferValue) -> Any {
    switch value {
    case .bool(let value): return value
    case .string(let value): return value
    case .strings(let value): return value as NSArray
    }
  }

  private static func enumerationLabel(_ setting: MCPSetting, _ value: SettingsTransferValue) -> String? {
    guard case .enumeration(let options) = setting.kind, case .string(let raw) = value else { return nil }
    return options().first { $0.value == raw }?.label
  }

  private static func iso8601String(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    return formatter.string(from: date)
  }
}

// MARK: - Lenient JSON

/// Key this build does not know, used while skipping a value.
private struct SettingsTransferDynamicKey: CodingKey {
  var stringValue: String
  var intValue: Int?

  init?(stringValue: String) {
    self.stringValue = stringValue
    intValue = nil
  }

  init?(intValue: Int) {
    stringValue = "\(intValue)"
    self.intValue = intValue
  }
}

/// One JSON object per element. An element that is not an object is dropped, not fatal.
private struct LossyList<Element: Decodable>: Decodable {
  var values: [Element] = []

  init(from decoder: Decoder) throws {
    var container = try decoder.unkeyedContainer()
    while !container.isAtEnd {
      if let element = try? container.decode(Element.self) {
        values.append(element)
      } else {
        _ = try container.decode(IgnoredSection.self)
      }
    }
  }
}

private struct LossyStringList: Decodable {
  var values: [String] = []

  init(from decoder: Decoder) throws {
    var container = try decoder.unkeyedContainer()
    while !container.isAtEnd {
      if let value = try? container.decode(String.self) {
        values.append(value)
      } else {
        _ = try container.decode(IgnoredSection.self)
      }
    }
  }
}

private struct LossyStringMap: Decodable {
  var values: [String: String] = [:]

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: SettingsTransferDynamicKey.self)
    for key in container.allKeys {
      if let value = try? container.decode(String.self, forKey: key) {
        values[key.stringValue] = value
      }
    }
  }
}

private struct LossySettings: Decodable {
  var values: [String: SettingsTransferValue] = [:]

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: SettingsTransferDynamicKey.self)
    for key in container.allKeys {
      if let value = try? container.decode(SettingsTransferValue.self, forKey: key) {
        values[key.stringValue] = value
      }
    }
  }
}

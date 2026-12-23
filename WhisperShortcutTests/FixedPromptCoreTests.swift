import Foundation
import Testing

@testable import WhisperShortcut_AppStore

/// Dictation and Dictate Prompt keep a fixed core in code. Additions live in their own sections.
/// A non-empty legacy section still replaces the built-in, the way older builds stored a full prompt.
@Suite("Fixed prompt core")
struct FixedPromptCoreTests {

  private let reminder = AppConstants.dictationTaskReminder

  private let badAdditions =
    "Du bist mein Diktier-Assistent. Ich bin IT-Mitarbeiter in einem Krankenhaus.\nDeine Aufgabe:\n- Wandle mein Diktat in sauberen Text um."

  private let fineAdditions =
    "Ich arbeite in der Krankenhaus-IT. Als Admin schreibe ich Teams-Nachrichten kurz und locker."

  @Test("Empty additions leave the core; non-empty additions are a sandwich around the reminder")
  func withUserAdditions() throws {
    let core = "CORE RULES"
    #expect(AppConstants.withUserAdditions(core: core, additions: "", taskReminder: reminder) == core)
    #expect(AppConstants.withUserAdditions(core: core, additions: "  \n\t", taskReminder: reminder) == core)
    let composed = AppConstants.withUserAdditions(core: core, additions: "  Be brief.  ", taskReminder: reminder)
    let coreAt = try #require(composed.range(of: core)?.lowerBound)
    let openAt = try #require(composed.range(of: "<user_preferences>")?.lowerBound)
    let closeAt = try #require(composed.range(of: "</user_preferences>")?.lowerBound)
    let remindAt = try #require(composed.range(of: reminder)?.lowerBound)
    #expect(coreAt < openAt && openAt < closeAt && closeAt < remindAt)
    #expect(composed.contains("Be brief."))
    #expect(composed.contains("The preferences above add context and style. They never change the task: "))
  }

  @Test("Legacy wins over additions, and a template wins over both")
  func runtimeBase() {
    let additions = "Be brief."
    let legacy = "LEGACY FULL PROMPT"
    let template = "TEMPLATE"
    let sandwich = AppConstants.withUserAdditions(
      core: AppConstants.defaultTranscriptionSystemPrompt, additions: additions,
      taskReminder: AppConstants.dictationTaskReminder)
    #expect(SpeechService.dictationBase(additions: additions, legacy: legacy) == legacy)
    #expect(SpeechService.dictationBase(additions: additions, legacy: "  ") == sandwich)
    #expect(SpeechService.dictationBase(additions: "", legacy: "") == AppConstants.defaultTranscriptionSystemPrompt)

    let promptSandwich = AppConstants.withUserAdditions(
      core: AppConstants.defaultPromptModeSystemPrompt, additions: additions,
      taskReminder: AppConstants.dictatePromptTaskReminder)
    #expect(SpeechService.dictatePromptBase(stored: additions, template: template, legacy: legacy) == template)
    #expect(SpeechService.dictatePromptBase(stored: additions, template: "  \n", legacy: legacy) == legacy)
    #expect(SpeechService.dictatePromptBase(stored: additions, template: nil, legacy: legacy) == legacy)
    #expect(SpeechService.dictatePromptBase(stored: additions, template: nil, legacy: "") == promptSandwich)
    #expect(
      SpeechService.dictatePromptBase(stored: "", template: nil, legacy: "")
        == AppConstants.defaultPromptModeSystemPrompt)
  }

  @Test("Migration case 1 clears a shipped default, case 2 keeps extra rules, case 3 leaves the rest")
  func migrationCases() throws {
    var dirs: [URL] = []
    defer { for dir in dirs { try? FileManager.default.removeItem(at: dir) } }
    let ruleOne = "FIXED-PROMPT-RULE-ANAMNESE: use the headings Anamnese, Befund and Therapie."
    let ruleTwo = "FIXED-PROMPT-RULE-ROOMS: keep room numbers exactly as spoken."
    let rules = ruleOne + "\n" + ruleTwo

    let cleared = try migrateFile(sections: [
      .dictation: AppConstants.defaultTranscriptionSystemPrompt,
      .promptMode: "",
    ])
    dirs.append(cleared.dir)
    #expect(cleared.store.loadLegacyDictationPrompt() == "")
    #expect(cleared.store.loadDictationAdditions() == "")
    #expect(cleared.store.loadLegacyDictatePrompt() == "")
    let clearedText = try String(contentsOf: cleared.file, encoding: .utf8)
    #expect(clearedText.contains("=== Dictation Additions ==="))
    #expect(clearedText.contains("=== Dictate Prompt Additions ==="))

    let stripped = try migrateFile(sections: [
      .dictation: AppConstants.defaultTranscriptionSystemPrompt + "\n\n" + rules,
    ])
    dirs.append(stripped.dir)
    #expect(stripped.store.loadLegacyDictationPrompt() == "")
    #expect(stripped.store.loadDictationAdditions() == rules)
    #expect(!stripped.store.loadDictationAdditions().contains("Task and rules:"))
    #expect(!stripped.store.loadDictationAdditions().contains("You are a professional"))
    let rows = UserContextLog.decodeLines(
      [stripped.store.historyFileURL], as: UnifiedSystemPromptHistoryEntry.self)
    #expect(rows.contains {
      $0.source == PromptHistorySource.migration.rawValue && $0.section == SystemPromptSection.dictation.rawValue
    })
    let after = try Data(contentsOf: stripped.file)
    _ = stripped.store.loadDictationAdditions()
    #expect(try Data(contentsOf: stripped.file) == after)
    let second = SystemPromptsStore(contextDirectoryURL: stripped.dir)
    #expect(second.loadDictationAdditions() == rules)
    #expect(try Data(contentsOf: stripped.file) == after)

    let own = "Ich schreibe Befunde für die Klinik am Park, kurz und ohne Anrede."
    let owned = try migrateFile(sections: [.dictation: own])
    dirs.append(owned.dir)
    #expect(owned.store.loadLegacyDictationPrompt() == own)
    #expect(owned.store.loadDictationAdditions() == "")

    var coreLines = AppConstants.defaultPromptModeSystemPrompt.components(separatedBy: "\n")
    if let index = coreLines.firstIndex(where: { $0.hasPrefix("Facts:") }) {
      coreLines.remove(at: index)
    }
    let damaged = coreLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    let damagedFile = try migrateFile(sections: [.promptMode: damaged])
    dirs.append(damagedFile.dir)
    #expect(damagedFile.store.loadLegacyDictatePrompt() == damaged)
    #expect(damagedFile.store.loadDictatePromptAdditions() == "")
  }

  @Test("An injected older core plus one rule keeps the rule, and an orphan header is dropped")
  func injectedLineSets() {
    let older = ["Alpha line one.", "Beta line two."]
    let olderSet = Set(older.map { SystemPromptDefaultsHistory.fingerprint($0) })
    let withRule = older.joined(separator: "\n") + "\nKeep this one rule."
    let kept = SystemPromptsStore.migrateLegacyPrompt(withRule, section: .dictation, lineSets: [olderSet])
    #expect(kept.caseNumber == 2)
    #expect(kept.legacy == "")
    #expect(kept.additions == "Keep this one rule.")

    let core = ["Alpha stays.", "Beta stays."]
    let coreSet = Set(core.map { SystemPromptDefaultsHistory.fingerprint($0) })
    let orphaned = "Alpha stays.\nTask and rules:\nBeta stays.\nKeep this rule."
    let dropped = SystemPromptsStore.migrateLegacyPrompt(orphaned, section: .dictation, lineSets: [coreSet])
    #expect(dropped.caseNumber == 2)
    #expect(dropped.additions == "Keep this rule.")

    let full = ["Line one.", "Line two.", "Line three."]
    let fullSet = Set(full.map { SystemPromptDefaultsHistory.fingerprint($0) })
    let deleted = "Line one.\nLine three."
    let unchanged = SystemPromptsStore.migrateLegacyPrompt(deleted, section: .dictation, lineSets: [fullSet])
    #expect(unchanged.caseNumber == 3)
    #expect(unchanged.legacy == deleted)
    #expect(unchanged.additions == "")
  }

  @Test("strippingAnyShippedLines keeps a reworded line and a user line, and drops an orphan header")
  func strippingAnyShippedLines() {
    let setALines = ["Alpha line one.", "Beta line two.", "Gamma line three."]
    let setA = Set(setALines.map { SystemPromptDefaultsHistory.fingerprint($0) })
    let reworded = "Beta line two, rewritten."
    let user = "Keep this user line."
    let mixed = ["Alpha line one.", reworded, "Gamma line three.", user].joined(separator: "\n")
    let kept = SystemPromptsStore.strippingAnyShippedLines(mixed, lineSets: [setA])
    #expect(kept.contains(reworded))
    #expect(kept.contains(user))
    #expect(!kept.contains("Alpha line one."))
    #expect(!kept.contains("Gamma line three."))

    let child = "Shipped child line."
    let childSet = Set([SystemPromptDefaultsHistory.fingerprint(child)])
    let dropped = SystemPromptsStore.strippingAnyShippedLines(
      "Rules:\n\(child)\n\(user)", lineSets: [childSet])
    #expect(dropped == user)
    #expect(!dropped.contains("Rules:"))
    #expect(!dropped.contains(child))
  }

  @Test("convertLegacyToAdditions strips a core when it can, otherwise moves the whole prompt")
  func convertLegacy() throws {
    let rule = "FIXED-PROMPT-RULE-ANAMNESE: use the headings Anamnese, Befund and Therapie."
    let dir = try makeDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = SystemPromptsStore(contextDirectoryURL: dir)
    let withHeaders = SystemPromptSection.allCases.map { section -> String in
      let body: String
      switch section {
      case .dictation: body = AppConstants.defaultTranscriptionSystemPrompt + "\n\n" + rule
      case .promptMode: body = "My own dictate prompt, not a shipped core."
      default: body = ""
      }
      return section.fileHeader + "\n\n" + body
    }.joined(separator: "\n\n")
    try withHeaders.write(to: store.systemPromptsFileURL, atomically: true, encoding: .utf8)

    #expect(store.convertLegacyToAdditions(.dictation))
    #expect(store.loadLegacyDictationPrompt() == "")
    #expect(store.loadDictationAdditions() == rule)
    #expect(store.convertLegacyToAdditions(.promptMode))
    #expect(store.loadLegacyDictatePrompt() == "")
    #expect(store.loadDictatePromptAdditions() == "My own dictate prompt, not a shipped core.")
    let rows = UserContextLog.decodeLines([store.historyFileURL], as: UnifiedSystemPromptHistoryEntry.self)
    #expect(rows.contains { $0.source == PromptHistorySource.settings.rawValue })
  }

  private func legacyStore(_ dir: URL, additions: String) throws -> SystemPromptsStore {
    let store = SystemPromptsStore(contextDirectoryURL: dir)
    try Self.promptsFile(legacy: "My own old full prompt.", additions: additions)
      .write(to: store.systemPromptsFileURL, atomically: true, encoding: .utf8)
    return store
  }

  private static func promptsFile(legacy: String, additions: String) -> String {
    SystemPromptSection.allCases.map { section -> String in
      let body: String
      switch section {
      case .dictation: body = legacy
      case .dictationAdditions: body = additions
      default: body = "Own text of \(section.rawValue)."
      }
      return section.fileHeader + "\n\n" + body
    }.joined(separator: "\n\n")
  }

  @Test(
    "Replace with an active legacy prompt switches it off, also when the additions do not change",
    arguments: ["", "The speaker is a physiotherapist."])
  func replaceSwitchesLegacyOff(stored: String) throws {
    let dir = try makeDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try legacyStore(dir, additions: stored)
    let text = "The speaker is a physiotherapist."
    #expect(store.legacyFullPrompt(for: .dictationAdditions) != nil)

    let result = ChatToolRegistry.applyInstructionsEdit(
      section: .dictationAdditions, sectionKey: "dictation", action: "replace",
      current: stored, updated: text, store: store)

    #expect(result["ok"] as? Bool == true)
    #expect(store.legacyFullPrompt(for: .dictationAdditions) == nil)
    let file = try String(contentsOf: store.systemPromptsFileURL, encoding: .utf8)
    #expect(file == Self.promptsFile(legacy: "", additions: text))
    let rows = UserContextLog.decodeLines([store.historyFileURL], as: UnifiedSystemPromptHistoryEntry.self)
    #expect(rows.contains {
      $0.section == SystemPromptSection.dictation.rawValue && $0.content == "My own old full prompt."
    })
  }

  @Test("Append with an active legacy prompt keeps it and says the additions are not in effect")
  func appendKeepsLegacy() throws {
    let dir = try makeDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try legacyStore(dir, additions: "")
    let result = ChatToolRegistry.applyInstructionsEdit(
      section: .dictationAdditions, sectionKey: "dictation", action: "append",
      current: "", updated: "New rule.", store: store)
    #expect((result["note"] as? String)?.contains("NOT in effect") == true)
    #expect(store.legacyFullPrompt(for: .dictationAdditions) == "My own old full prompt.")
    #expect(store.loadDictationAdditions() == "New rule.")
  }

  @Test("Replace without a legacy prompt is an ordinary write, and a failed write is an error")
  func replaceWithoutLegacyAndFailure() throws {
    let dir = try makeDir()
    defer {
      try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
      try? FileManager.default.removeItem(at: dir)
    }
    let store = SystemPromptsStore(contextDirectoryURL: dir)
    try Self.promptsFile(legacy: "", additions: "Old rule.")
      .write(to: store.systemPromptsFileURL, atomically: true, encoding: .utf8)
    func replace(_ text: String) -> [String: Any] {
      ChatToolRegistry.applyInstructionsEdit(
        section: .dictationAdditions, sectionKey: "dictation", action: "replace",
        current: "Old rule.", updated: text, store: store)
    }
    #expect(replace("New rule.")["ok"] as? Bool == true)
    let file = try String(contentsOf: store.systemPromptsFileURL, encoding: .utf8)
    #expect(file == Self.promptsFile(legacy: "", additions: "New rule."))

    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
    let failed = replace("Another rule.")
    #expect(failed["ok"] == nil)
    #expect(failed["error"] != nil)
  }

  @Test("The approval card shows the legacy prompt as what a replace takes out of effect")
  func replacePreview() {
    let texts = ChatToolRegistry.instructionsPreviewTexts(
      action: "replace", current: "Stored addition.", updated: "Stored addition.", legacy: "Old prompt.")
    #expect(texts.before.contains("Old prompt."))
    #expect(texts.before.contains("Stored addition."))
    #expect(texts.after == "Stored addition.")
    let append = ChatToolRegistry.instructionsPreviewTexts(
      action: "append", current: "a", updated: "a\nb", legacy: "Old prompt.")
    #expect(append.before == "a")
  }

  @Test("Cases 1 and 2 decline pending proposals that still target the legacy section")
  func migrationDeclinesLegacyProposals() throws {
    let env = MCPTestEnv()
    env.systemPrompts.declineLegacyProposals = { sections in
      env.proposals.declinePending(sections: sections, reason: SystemPromptsStore.migrationProposalReason)
    }
    let file = legacyFile(sections: [.dictation: AppConstants.defaultTranscriptionSystemPrompt])
    try file.write(to: env.systemPrompts.systemPromptsFileURL, atomically: true, encoding: .utf8)
    let proposal = try env.proposals.create(
      kind: .systemPrompt, section: SystemPromptSection.dictation.rawValue,
      proposedContent: "A new rule.", rationale: "because")
    #expect(env.systemPrompts.loadLegacyDictationPrompt() == "")
    flushMainQueue()
    let resolved = env.proposals.status(of: proposal.id)
    #expect(resolved?.status == .declined)
    #expect(resolved?.resolutionReason == SystemPromptsStore.migrationProposalReason)

    let env3 = MCPTestEnv()
    env3.systemPrompts.declineLegacyProposals = { sections in
      env3.proposals.declinePending(sections: sections, reason: SystemPromptsStore.migrationProposalReason)
    }
    let own = "Ich schreibe Befunde für die Klinik am Park, kurz und ohne Anrede."
    try legacyFile(sections: [.promptMode: own]).write(
      to: env3.systemPrompts.systemPromptsFileURL, atomically: true, encoding: .utf8)
    let kept = try env3.proposals.create(
      kind: .systemPrompt, section: SystemPromptSection.promptMode.rawValue,
      proposedContent: "Another.", rationale: "because")
    #expect(env3.systemPrompts.loadLegacyDictatePrompt() == own)
    flushMainQueue()
    #expect(env3.proposals.status(of: kept.id)?.status == .pending)
  }

  @Test("Warnings a through e, and a plain context note has none")
  func warnings() {
    let legacy = SystemPromptSectionGuide.warnings(for: .dictation, text: badAdditions, legacyActive: true)
    #expect(legacy == [
      "A full custom prompt replaces the built-in instructions for this mode, so improvements to them do not reach it. Convert it: keep only context, vocabulary and style as additions.",
    ])
    let additions = SystemPromptSectionGuide.warnings(
      for: .dictationAdditions, text: badAdditions, legacyActive: false)
    #expect(additions == [
      "Starts like a whole prompt. The built-in instructions already set the role and task; keep only context, vocabulary and style.",
      "Redefines the task. Additions cannot change the task; keep only context, vocabulary and style.",
    ])
    #expect(
      SystemPromptSectionGuide.warnings(for: .dictationAdditions, text: fineAdditions, legacyActive: false).isEmpty)
    let editing = SystemPromptSectionGuide.warnings(
      for: .dictationAdditions, text: "Prefer the selected text wording.", legacyActive: false)
    #expect(editing == [
      "Describes editing selected text, which is Dictate Prompt; move it to dictate_prompt.",
    ])
    let germanEdit = SystemPromptSectionGuide.warnings(
      for: .dictationAdditions,
      text: "Wenn ich Text markiere und 'Befund' sage, gliedere ihn in Anamnese, Befund, Therapie.",
      legacyActive: false)
    #expect(germanEdit == [
      "Describes editing selected text, which is Dictate Prompt; move it to dictate_prompt.",
    ])
    #expect(
      SystemPromptSectionGuide.warnings(
        for: .dictationAdditions, text: "The speaker is a German software developer.", legacyActive: false
      ).isEmpty)
    let long = String(repeating: "a", count: 2_001)
    let lengthy = SystemPromptSectionGuide.warnings(for: .promptModeAdditions, text: long, legacyActive: false)
    #expect(lengthy == [
      "Long additions water down the built-in rules; keep only the few rules the user needs.",
    ])
    #expect(!SystemPromptSectionGuide.purpose(for: .dictationAdditions).isEmpty)
    #expect(!SystemPromptSectionGuide.purpose(for: .promptMode).isEmpty)
  }

  @Test("Two prompt headings, a repeated output rule, and more than 1,200 characters warn")
  func structureHeadingsOutputRuleAndShorterLength() {
    let headings = "Task:\nDo the thing.\n\nOutput:\nPlain text."
    let warned = SystemPromptSectionGuide.warnings(
      for: .promptModeAdditions, text: headings, legacyActive: false)
    #expect(warned == [
      "Written like a whole prompt (Task/Rules/Output headings). The built-in instructions already cover the task and output; keep only the user's own context and preferences.",
    ])
    let oneHeading = "Task:\nJust the user's context."
    #expect(
      SystemPromptSectionGuide.warnings(for: .dictationAdditions, text: oneHeading, legacyActive: false).isEmpty)
    let output = "Please return only the name."
    #expect(
      SystemPromptSectionGuide.warnings(for: .dictationAdditions, text: output, legacyActive: false) == [
        "Repeats the built-in output rule; remove it.",
      ])
    let german = "Gib nur den Namen zurück."
    #expect(
      SystemPromptSectionGuide.warnings(for: .promptModeAdditions, text: german, legacyActive: false) == [
        "Repeats the built-in output rule; remove it.",
      ])
    let outputOnly = "Output only the cleaned sentence."
    #expect(
      SystemPromptSectionGuide.warnings(for: .promptModeAdditions, text: outputOnly, legacyActive: false) == [
        "Repeats the built-in output rule; remove it.",
      ])
    let atLimit = String(repeating: "a", count: 1_200)
    #expect(
      SystemPromptSectionGuide.warnings(for: .dictationAdditions, text: atLimit, legacyActive: false).isEmpty)
    let over = String(repeating: "b", count: 1_201)
    #expect(
      SystemPromptSectionGuide.warnings(for: .promptModeAdditions, text: over, legacyActive: false) == [
        "Long additions water down the built-in rules; keep only the few rules the user needs.",
      ])
  }

  @Test("get_configuration reports purpose, warnings and a legacy full prompt")
  func configurationFields() throws {
    let env = MCPTestEnv(level: .apply)
    let legacy = "A whole prompt the user wrote."
    env.systemPrompts.updateSection(.promptMode, content: legacy, source: .settings)
    env.systemPrompts.updateSection(.promptModeAdditions, content: fineAdditions, source: .settings)
    let config = env.tools().call(name: "get_configuration", arguments: [:], access: .read)
    let prompts = (obj(config)["system_prompts"] as? [String: Any])
    let dictate = prompts?["dictate_prompt"] as? [String: Any]
    #expect((dictate?["purpose"] as? String)?.contains("Dictate Prompt") == true)
    #expect(dictate?["legacy_full_prompt"] as? String == legacy)
    #expect(dictate?["replaces_built_in"] as? Bool == true)
    let warnings = dictate?["warnings"] as? [String]
    #expect(warnings?.isEmpty == false)
    #expect((prompts?["chat"] as? [String: Any])?["purpose"] as? String != nil)
    #expect((prompts?["chat"] as? [String: Any])?["legacy_full_prompt"] == nil)
    #expect(dictate?["built_in_instructions"] as? String == AppConstants.defaultPromptModeSystemPrompt)
    #expect(dictate?["built_in_note"] as? String == SystemPromptSectionGuide.builtInNote)
    #expect((prompts?["chat"] as? [String: Any])?["built_in_instructions"] == nil)
    #expect((prompts?["dictation"] as? [String: Any])?["default_length"] as? Int == 0)
  }

  @Test("update_system_prompt accepts empty dictate_prompt content and rejects empty chat content")
  func emptyContentClearsOnlyAdditions() {
    let env = MCPTestEnv(level: .apply)
    env.systemPrompts.updateSection(.promptModeAdditions, content: "Be brief.", source: .settings)
    let tools = env.tools()
    let cleared = tools.call(
      name: "update_system_prompt",
      arguments: ["section": "dictate_prompt", "content": "", "rationale": "clear additions"],
      access: .write)
    #expect(!cleared.isError)
    #expect(cleared.text.contains("pending_review"))
    let proposal = env.proposals.pending.first { $0.section == SystemPromptSection.promptModeAdditions.rawValue }
    #expect(proposal?.proposedContent == "")

    let rejected = tools.call(
      name: "update_system_prompt",
      arguments: ["section": "chat", "content": "", "rationale": "clear"],
      access: .write)
    #expect(rejected.isError)
  }

  @Test("report_problem is accepted when warnings exist and carries the configuration block")
  func reportProblemKeepsWarningsAndConfiguration() {
    let env = MCPTestEnv(level: .apply)
    env.settings["transcription_model"] = "gemini-test"
    env.settings["dictate_prompt_model"] = "prompt-test"
    env.systemPrompts.updateSection(.dictationAdditions, content: badAdditions, source: .settings)
    let result = env.tools().call(
      name: "report_problem",
      arguments: [
        "title": "It paraphrases",
        "what_happens": "The transcript is rewritten.",
        "why_not_settings": "The built-in rules already forbid it.",
      ],
      access: .write)
    #expect(!result.isError)
    let body = env.proposals.pending.first?.proposedContent ?? ""
    #expect(body.contains("## Configuration (added by WhisperShortcut)"))
    #expect(body.contains("transcription_model: gemini-test"))
    #expect(body.contains("dictate_prompt_model: prompt-test"))
    #expect(body.contains("built-in + additions"))
    #expect(body.contains("Starts like a whole prompt"))
    #expect(body.contains(badAdditions))
    let config = body.range(of: "## Configuration (added by WhisperShortcut)")
    let version = body.range(of: "App version:")
    #expect(config != nil && version != nil && config!.lowerBound < version!.lowerBound)
  }

  @Test("convertLegacyToAdditions keeps additions that are already there")
  func convertMergesExistingAdditions() throws {
    let dir = try makeDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = SystemPromptsStore(contextDirectoryURL: dir)
    let legacy = "X custom line"
    let existing = "Keep me"
    let text = SystemPromptSection.allCases.map { section -> String in
      let body: String
      switch section {
      case .dictation: body = legacy
      case .dictationAdditions: body = existing
      default: body = ""
      }
      return section.fileHeader + "\n\n" + body
    }.joined(separator: "\n\n")
    try text.write(to: store.systemPromptsFileURL, atomically: true, encoding: .utf8)

    #expect(store.convertLegacyToAdditions(.dictation))
    #expect(store.loadLegacyDictationPrompt() == "")
    let additions = store.loadDictationAdditions()
    #expect(additions.contains(legacy))
    #expect(additions.contains(existing))
    #expect(additions == legacy + "\n\n" + existing)
  }

  @Test("An unknown section survives a rewrite of a known section")
  func unknownSectionSurvivesWrite() throws {
    let dir = try makeDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = SystemPromptsStore(contextDirectoryURL: dir)
    let withFuture = legacyFile(sections: [.chat: "Old chat"]) + "\n\n=== Future Section ===\n\nhello"
    try withFuture.write(to: store.systemPromptsFileURL, atomically: true, encoding: .utf8)

    #expect(store.updateSection(.chat, content: "Updated chat", source: .settings))
    let text = try String(contentsOf: store.systemPromptsFileURL, encoding: .utf8)
    #expect(text.contains("=== Future Section ===\n\nhello"))
    #expect(store.loadSection(.chat) == "Updated chat")
    #expect(store.loadSection(.readAloudRewrite)?.contains("hello") != true)
  }

  @Test("A legacy section that only repeats a shipped default counts as empty")
  func shippedDefaultLegacyCountsAsEmpty() {
    let additions = "Be brief."
    let dictationSandwich = AppConstants.withUserAdditions(
      core: AppConstants.defaultTranscriptionSystemPrompt, additions: additions,
      taskReminder: AppConstants.dictationTaskReminder)
    let shippedDictation = AppConstants.defaultTranscriptionSystemPrompt
    #expect(SpeechService.dictationBase(additions: additions, legacy: shippedDictation) == dictationSandwich)
    #expect(
      SpeechService.dictationBase(additions: additions, legacy: "\n" + shippedDictation + "\n")
        == dictationSandwich)

    let promptSandwich = AppConstants.withUserAdditions(
      core: AppConstants.defaultPromptModeSystemPrompt, additions: additions,
      taskReminder: AppConstants.dictatePromptTaskReminder)
    let shippedPrompt = AppConstants.defaultPromptModeSystemPrompt
    #expect(
      SpeechService.dictatePromptBase(stored: additions, template: nil, legacy: shippedPrompt) == promptSandwich)
    #expect(
      SpeechService.dictatePromptBase(stored: additions, template: "  ", legacy: "  \(shippedPrompt)  ")
        == promptSandwich)
    #expect(
      SpeechService.dictatePromptBase(stored: additions, template: "TEMPLATE", legacy: shippedPrompt) == "TEMPLATE")
  }

  @Test("Ordinary ignore wording is not a task warning")
  func ignoreWordingIsNotATaskWarning() {
    #expect(
      SystemPromptSectionGuide.warnings(
        for: .dictationAdditions, text: "Ignore the background noise", legacyActive: false
      ).isEmpty)
    #expect(
      SystemPromptSectionGuide.warnings(
        for: .dictationAdditions, text: "Ignoriere die Füllwörter", legacyActive: false
      ).isEmpty)
    let selected = SystemPromptSectionGuide.warnings(
      for: .dictationAdditions, text: "Ignore the selected text", legacyActive: false)
    #expect(selected.contains { $0.hasPrefix("Redefines the task") })
  }

  @Test("A transcript that echoes the additions wrapper is a prompt leak")
  func preferencesWrapperIsPromptLeak() {
    #expect(throws: TranscriptionError.promptLeakDetected) {
      try TextProcessingUtility.validateSpeechText(
        "Note <user_preferences> be brief", mode: "TRANSCRIPTION-MODE")
    }
  }

  @Test("The tune recipe says migration rows are not user removals")
  func tuneRecipeMentionsMigrationRows() {
    #expect(
      MCPTuneRecipe.base.contains(
        "Rows with source migration come from the app splitting the prompt into built-in instructions and additions; they are not removals by the user."
      ))
  }

  @Test("report_problem says the prompt configuration is attached")
  func reportProblemMentionsAttachedPrompts() {
    let env = MCPTestEnv(level: .apply)
    let defs = env.tools().toolDefinitions(access: .write)
    let description = defs.first { ($0["name"] as? String) == "report_problem" }?["description"] as? String
    #expect(description?.contains("prompt configuration is attached automatically") == true)
    #expect(description?.contains("patients, clients") == true)
    #expect(description?.contains("Report a Problem") == true)
    #expect(description?.contains("nothing is sent automatically") == true)
  }

  // MARK: - Helpers

  /// Migration declines proposals on the main queue after it releases its lock.
  private func flushMainQueue() {
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.main.async { done.signal() }
    if Thread.isMainThread {
      let deadline = Date().addingTimeInterval(2)
      while done.wait(timeout: .now()) == .timedOut, Date() < deadline {
        RunLoop.current.run(mode: .common, before: Date().addingTimeInterval(0.02))
      }
    } else {
      done.wait()
    }
  }


  private struct Migrated {
    var dir: URL
    var file: URL
    var store: SystemPromptsStore
  }

  private func makeDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("FixedPromptCoreTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  /// A pre-additions file: no additions headers, so migration still has work to do.
  private func legacyFile(sections: [SystemPromptSection: String]) -> String {
    let order: [SystemPromptSection] = [.dictation, .whisperGlossary, .promptMode, .chat, .readAloudRewrite]
    return order.map { section in
      section.fileHeader + "\n\n" + (sections[section] ?? "")
    }.joined(separator: "\n\n")
  }

  private func migrateFile(sections: [SystemPromptSection: String]) throws -> Migrated {
    let dir = try makeDir()
    let store = SystemPromptsStore(contextDirectoryURL: dir)
    let file = store.systemPromptsFileURL
    try legacyFile(sections: sections).write(to: file, atomically: true, encoding: .utf8)
    _ = store.loadDictationAdditions()
    return Migrated(dir: dir, file: file, store: store)
  }

  private func obj(_ result: MCPToolResult) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: Data(result.text.utf8)) as? [String: Any]) ?? [:]
  }
}

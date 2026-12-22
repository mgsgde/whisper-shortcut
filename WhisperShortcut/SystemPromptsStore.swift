//
//  SystemPromptsStore.swift
//  WhisperShortcut
//
//  Single file storage for all system prompts (Dictation, Dictate Prompt, Chat).
//  Reads/writes UserContext/system-prompts.md with section headers. Migrates from UserDefaults when missing.
//

import Foundation

/// Section identifiers for the unified system-prompts file.
///
/// Additions sections are declared first so they are written at the top of the file. Builds that
/// do not know those headers skip unknown lines until the first header they do know, and therefore
/// never read additions as a whole prompt.
enum SystemPromptSection: String, CaseIterable {
  case dictationAdditions = "dictationAdditions"
  case promptModeAdditions = "promptModeAdditions"
  case dictation = "dictation"
  case whisperGlossary = "whisperGlossary"
  case promptMode = "promptMode"
  case chat = "geminiChat"
  case readAloudRewrite = "readAloudRewrite"

  var fileHeader: String {
    switch self {
    case .dictationAdditions: return "=== Dictation Additions ==="
    case .promptModeAdditions: return "=== Dictate Prompt Additions ==="
    case .dictation: return "=== Dictation (Speech-to-Text) ==="
    case .whisperGlossary: return "=== Whisper Glossary (Offline) ==="
    case .promptMode: return "=== Dictate Prompt ==="
    case .chat: return "=== Chat ==="
    case .readAloudRewrite: return "=== Read Aloud Rewrite ==="
    }
  }

  /// The legacy full-prompt section that pairs with an additions section, if this is one.
  var legacyCounterpart: SystemPromptSection? {
    switch self {
    case .dictationAdditions: return .dictation
    case .promptModeAdditions: return .promptMode
    default: return nil
    }
  }

  /// The additions section that pairs with a legacy full-prompt section, if this is one.
  var additionsCounterpart: SystemPromptSection? {
    switch self {
    case .dictation: return .dictationAdditions
    case .promptMode: return .promptModeAdditions
    default: return nil
    }
  }

  /// Accepts either side of a Dictation or Dictate Prompt pair and returns (legacy, additions).
  var promptPair: (legacy: SystemPromptSection, additions: SystemPromptSection)? {
    switch self {
    case .dictation, .dictationAdditions: return (.dictation, .dictationAdditions)
    case .promptMode, .promptModeAdditions: return (.promptMode, .promptModeAdditions)
    default: return nil
    }
  }

  /// Legacy headers supported for backward compatibility when reading existing files.
  /// Legacy Prompt Read Mode headers are recognized but skipped (section removed).
  private static let legacyHeaders: [String: SystemPromptSection] = [
    "=== Prompt Mode ===": .promptMode,
    "=== Gemini Chat ===": .chat,
  ]

  /// Legacy headers for removed sections; recognized during parsing so their content is skipped cleanly.
  private static let removedHeaders: Set<String> = [
    "=== Prompt Read Mode ===",
    "=== Prompt & Read ===",
    "=== Prompt Voice Mode ===",
  ]

  static func section(forHeader line: String) -> SystemPromptSection? {
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    for section in SystemPromptSection.allCases where trimmed == section.fileHeader {
      return section
    }
    return legacyHeaders[trimmed]
  }

  static func isRemovedHeader(_ line: String) -> Bool {
    removedHeaders.contains(line.trimmingCharacters(in: .whitespacesAndNewlines))
  }

  /// A header line `=== Name ===`, including sections this build does not know.
  /// Body scans stop here so an unknown section is not swallowed into the previous one.
  static func isHeaderLine(_ line: String) -> Bool {
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.hasPrefix("=== "), trimmed.hasSuffix(" ===") else { return false }
    let name = trimmed.dropFirst(4).dropLast(4).trimmingCharacters(in: .whitespacesAndNewlines)
    return !name.isEmpty
  }
}

/// Reads and writes the single system-prompts.md file in UserContext.
///
/// The file holds prompts users write by hand (a practice's whole documentation format can live in
/// the Dictate Prompt section), so the store treats it as user data, not cache:
/// - it never writes defaults over a file that exists but cannot be read (macOS App Data
///   protection answers EPERM when a build is not recognised as the container's owner — see
///   `Docs/data-directories.md`); it records `unreadableReason` and the runtime falls back to the
///   defaults for that launch only, without touching the file;
/// - before a write changes a section the user customized, the previous file is kept as
///   `system-prompts.md.bak` next to it (one rolling copy).
final class SystemPromptsStore {
  static let shared = SystemPromptsStore()
  static let fileName = "system-prompts.md"
  static let backupFileName = "system-prompts.md.bak"

  private let contextDirectoryOverride: URL?
  private var contextDirectoryURL: URL { contextDirectoryOverride ?? AppSupportPaths.userContextURL() }

  private var fileURL: URL {
    contextDirectoryURL.appendingPathComponent(Self.fileName)
  }

  /// URL of the system-prompts file (e.g. for opening in Finder or external editor).
  var systemPromptsFileURL: URL { fileURL }

  var backupFileURL: URL { contextDirectoryURL.appendingPathComponent(Self.backupFileName) }

  private let stateLock = NSLock()
  private var _unreadableReason: String?

  /// Set while the file exists but cannot be read (e.g. "EPERM (Operation not permitted)"). The
  /// prompts in use are then the app defaults, and every write is refused so the file survives.
  var unreadableReason: String? {
    stateLock.lock(); defer { stateLock.unlock() }
    return _unreadableReason
  }

  /// Reason stored on proposals that migration cases 1 and 2 retire.
  static let migrationProposalReason = "superseded by prompt additions migration"

  /// Called after migration cases 1 or 2 with the legacy sections those cases cleared.
  /// The shared store points this at `MCPProposalStore`. Scratch stores leave it nil so tests
  /// never touch the user's proposals; a test that cares about the decline sets it.
  var declineLegacyProposals: ((Set<SystemPromptSection>) -> Void)?

  private init() {
    contextDirectoryOverride = nil
    declineLegacyProposals = { sections in
      MCPProposalStore.shared.declinePending(sections: sections, reason: SystemPromptsStore.migrationProposalReason)
    }
  }

  /// Tests only: a store rooted in a scratch directory instead of the real UserContext.
  init(contextDirectoryURL: URL) { contextDirectoryOverride = contextDirectoryURL }

  // MARK: - Public read

  /// The user's additional dictation instructions. Empty when the section is missing or blank.
  func loadDictationAdditions() -> String {
    loadSection(.dictationAdditions)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
  }

  /// Legacy Dictation prompt, trimmed. Empty when the section is missing or blank.
  /// Whether that text replaces the built-in is `legacyReplacesBuiltIn`, not "non-empty".
  func loadLegacyDictationPrompt() -> String {
    loadSection(.dictation)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
  }

  /// The user's additional Dictate Prompt instructions. Empty when the section is missing or blank.
  func loadDictatePromptAdditions() -> String {
    loadSection(.promptModeAdditions)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
  }

  /// Legacy Dictate Prompt, trimmed. Empty when the section is missing or blank.
  /// Whether that text replaces the built-in is `legacyReplacesBuiltIn`, not "non-empty".
  func loadLegacyDictatePrompt() -> String {
    loadSection(.promptMode)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
  }

  /// A legacy full prompt replaces the built-in core only when it is the user's own text.
  /// Blank text and any wording this app has shipped, including a copy that differs only by
  /// surrounding whitespace, count as empty so the core and the additions apply.
  static func legacyReplacesBuiltIn(_ legacy: String, section: SystemPromptSection) -> Bool {
    let trimmed = legacy.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return false }
    if SystemPromptDefaultsHistory.isShippedDefault(legacy, for: section) { return false }
    if SystemPromptDefaultsHistory.isShippedDefault(trimmed, for: section) { return false }
    return true
  }

  /// The legacy full prompt that replaces the built-in for this additions section, when one is active.
  /// Active means `legacyReplacesBuiltIn` on the paired legacy section (`.dictation` or `.promptMode`).
  func legacyFullPrompt(for additionsSection: SystemPromptSection) -> String? {
    Self.legacyFullPrompt(for: additionsSection, in: loadAllSections() ?? [:])
  }

  /// Same, from sections already read with `loadAllSections`, so a caller that needs several
  /// sections does not read the file once per lookup. Nil when the legacy text is blank or a
  /// shipped default: those do not replace the built-in.
  static func legacyFullPrompt(
    for additionsSection: SystemPromptSection, in sections: [SystemPromptSection: String]
  ) -> String? {
    guard let legacy = additionsSection.promptPair?.legacy else { return nil }
    let text = (sections[legacy] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard legacyReplacesBuiltIn(text, section: legacy) else { return nil }
    return text
  }

  /// Turns a legacy full prompt into additions. Strips a shipped core when every line of some
  /// version is still present; otherwise the whole legacy text becomes the additions. Additions
  /// already stored are kept after the moved text. The legacy section is cleared either way.
  /// History source is `.settings`.
  @discardableResult
  func convertLegacyToAdditions(_ section: SystemPromptSection) -> Bool {
    guard let pair = section.promptPair else { return false }
    if case .unreadable = currentFile() { return false }
    prepareFile()
    guard case .contents(let content) = readFile() else { return false }
    var parsed = parseSections(from: content)
    let before = parsed
    let legacyText = (parsed[pair.legacy] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !legacyText.isEmpty else { return false }
    let sets = SystemPromptDefaultsHistory.shippedLineSets[pair.legacy] ?? []
    let outcome = Self.migrateLegacyPrompt(legacyText, section: pair.legacy, lineSets: sets)
    let moved: String
    switch outcome.caseNumber {
    case 1: moved = ""
    case 2: moved = outcome.additions
    default: moved = Self.strippingAnyShippedLines(legacyText, lineSets: sets)
    }
    let existing = (parsed[pair.additions] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    parsed[pair.legacy] = ""
    if !moved.isEmpty {
      parsed[pair.additions] = existing.isEmpty ? moved : moved + "\n\n" + existing
    }
    guard write(formatContent(parsed), reason: "convert legacy \(pair.legacy.rawValue) to additions") else { return false }
    recordChanges(from: before, source: .settings)
    NotificationCenter.default.post(name: .contextFileDidUpdate, object: nil)
    return true
  }

  /// Chat system prompt. Returns default if section missing or empty.
  func loadChatSystemPrompt() -> String {
    (loadSection(.chat)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
      ?? AppConstants.defaultChatSystemPrompt
  }

  /// Whisper Glossary: short vocabulary list for offline Whisper conditioning. Returns empty string if missing or empty (no conditioning).
  func loadWhisperGlossary() -> String {
    (loadSection(.whisperGlossary)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
      ?? AppConstants.defaultWhisperGlossary
  }

  // MARK: - Glossary Append

  /// What happened when a term was offered to the Glossary. The caller turns this into the popup
  /// the user sees, so every outcome carries the term it is talking about.
  enum GlossaryAppendResult: Equatable {
    case added(String)
    /// Added together with the spelling the engine produced instead (`Term (not "misheard")`).
    case learned(String, misheard: String)
    case duplicate(String)
    /// The selection was not a term: empty, a whole sentence, or an implausible length.
    case notATerm(String)
    /// Adding would push the conditioning text past what Whisper reads (see `glossaryCharBudget`).
    case budgetExceeded(String)

    var termIfAny: String? {
      switch self {
      case .added(let t), .learned(let t, _), .duplicate(let t), .notATerm(let t), .budgetExceeded(let t): return t
      }
    }
  }

  /// Whisper conditions on at most 224 tokens and silently drops the rest, so an unbounded
  /// glossary quietly stops working from somewhere in the middle. ~1200 characters is a
  /// conservative stand-in for that budget (German compounds tokenize badly), and refusing a term
  /// with a message beats appending one that will never be read.
  static let glossaryCharBudget = 1_200

  /// The longest a selection may be and still be a vocabulary entry rather than prose.
  static let maxTermCharacters = 60
  /// Same cap the transcription prompt applies (`GlossaryDocument.maxTermWords`). This used
  /// to be 5 here and 3 in the prompt builder, so a 4- or 5-word term never reached the model.
  static let maxTermWords = GlossaryDocument.maxTermWords

  /// Adds a user-selected spelling to the Glossary, if it is a term and not already there.
  ///
  /// Deliberately dumb: no model, no network, no fuzzy matching of its own. The user has told the app the correct spelling by
  /// selecting it — the app stores it verbatim, which is also what makes this usable in Offline
  /// Mode, where every model-driven learning path is switched off. `misheard`, when the caller
  /// found what the engine heard instead, is stored as `Term (not "misheard")` so the offline
  /// vocabulary guard rewrites it even below its similarity threshold.
  ///
  /// One term through `mergeGlossary`, so the validation, duplicate and budget rules live once.
  func appendToWhisperGlossary(
    _ raw: String, misheard rawMisheard: String? = nil, source: PromptHistorySource
  ) -> GlossaryAppendResult {
    let term = Self.normaliseTerm(raw)
    let line: String
    if term.isEmpty {
      line = raw
    } else if let misheard = Self.acceptedMisheard(rawMisheard, for: term) {
      line = GlossaryLearning.annotatedLine(term: term, rejected: [misheard])
    } else {
      line = term
    }
    return mergeGlossary([line], source: source).first
      ?? .notATerm(term.isEmpty ? raw.trimmingCharacters(in: .whitespacesAndNewlines) : term)
  }

  /// Appends many terms in one locked read of the glossary. Each term is judged on its own
  /// (validation, duplicate, budget); the file is written once, so a second writer cannot
  /// land between the terms and be overwritten.
  ///
  /// A term may be bare or `Term (not "misheard", "misheard2")`. Call `currentFile` /
  /// `prepareFile` before taking `migrationLock`: both can lock, and the lock is not recursive.
  func mergeGlossary(_ terms: [String], source: PromptHistorySource) -> [GlossaryAppendResult] {
    switch currentFile() {
    case .unreadable:
      _ = refuseWrite("merge glossary")
      return Self.applyingGlossaryTerms(terms, to: "").results
    case .missing, .contents:
      break
    }
    prepareFile()
    let (results, changed) = mergeGlossaryWhileLocked(terms, source: source)
    if changed {
      NotificationCenter.default.post(name: .contextFileDidUpdate, object: nil)
    }
    return results
  }

  /// The per-term rules, with no file access, so a proposal can show the same merge the
  /// apply path will write. `glossary` is kept verbatim apart from a trailing trim; terms
  /// already present, including a spelling the user marked wrong, are not added again.
  static func applyingGlossaryTerms(
    _ terms: [String], to glossary: String
  ) -> (glossary: String, results: [GlossaryAppendResult]) {
    var existing = glossary.trimmingCharacters(in: .whitespacesAndNewlines)
    var results: [GlossaryAppendResult] = []
    for raw in terms {
      results.append(applyGlossaryTerm(raw, to: &existing))
    }
    return (existing, results)
  }

  /// Caller holds `migrationLock`.
  private func mergeGlossaryWhileLocked(
    _ terms: [String], source: PromptHistorySource
  ) -> (results: [GlossaryAppendResult], changed: Bool) {
    migrationLock.lock()
    defer { migrationLock.unlock() }
    let parsed: [SystemPromptSection: String]
    switch readFile() {
    case .unreadable:
      return (Self.applyingGlossaryTerms(terms, to: "").results, false)
    case .contents(let existing):
      parsed = parseSections(from: existing)
    case .missing:
      parsed = parseSections(from: defaultFormattedContent())
    }
    var sections = parsed
    let body = sections[.whisperGlossary] ?? ""
    let applied = Self.applyingGlossaryTerms(terms, to: body)
    guard applied.glossary != body else { return (applied.results, false) }
    sections[.whisperGlossary] = applied.glossary
    guard writeAssumingLockHeld(formatContent(sections), reason: "merge glossary") else {
      return (applied.results, false)
    }
    recordChanges(from: parsed, source: source)
    let added = applied.results.reduce(0) { count, result in
      switch result {
      case .added, .learned: return count + 1
      default: return count
      }
    }
    if added > 0 {
      DebugLogger.log("GLOSSARY: Merged \(added) term(s) (\(applied.glossary.count) chars total)")
    }
    return (applied.results, true)
  }

  private static func applyGlossaryTerm(_ raw: String, to existing: inout String) -> GlossaryAppendResult {
    let offer = glossaryOffer(raw)
    let term = offer.term
    guard !term.isEmpty, term.count <= maxTermCharacters,
      term.split(separator: " ").count <= maxTermWords
    else {
      return .notATerm(offer.notATermLabel)
    }
    // A misheard form that is already a correct term teaches the model both spellings.
    let rejected = offer.rejected.filter { !glossaryListsAsTerm($0, in: existing) }
    if glossaryContains(term, in: existing) {
      var updated = existing
      var learned: String?
      for form in rejected {
        guard let next = GlossaryMisheard.addingMisheard(form, for: term, to: updated),
          next.count <= glossaryCharBudget
        else { continue }
        updated = next
        if learned == nil { learned = form }
      }
      if let learned, updated != existing {
        existing = updated
        return .learned(term, misheard: learned)
      }
      return .duplicate(term)
    }
    let entry = rejected.isEmpty
      ? term
      : GlossaryLearning.annotatedLine(term: term, rejected: rejected)
    // `+ 2` is the separator (", " or a newline). Refusing here beats appending a term
    // Whisper will never read.
    guard existing.count + entry.count + 2 <= glossaryCharBudget else {
      return .budgetExceeded(term)
    }
    existing = appendingEntry(entry, to: existing)
    if rejected.count == 1, let only = rejected.first {
      return .learned(term, misheard: only)
    }
    return .added(term)
  }

  /// Bare term, or one annotated line. Anything else is handed to the term-length rules as
  /// a single string, which is what a selection that is not a term must hit.
  private static func glossaryOffer(_ raw: String) -> (term: String, rejected: [String], notATermLabel: String) {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if GlossaryDocument.carriesAnnotation(trimmed) {
      let entries = GlossaryDocument.parse(trimmed).entries
      if entries.count == 1 {
        let term = normaliseTerm(entries[0].term)
        let rejected = entries[0].rejectedSpellings.compactMap { acceptedMisheard($0, for: term) }
        return (term, rejected, term.isEmpty ? trimmed : term)
      }
    }
    let term = normaliseTerm(trimmed)
    return (term, [], term.isEmpty ? trimmed : term)
  }

  /// Same bar `appendToWhisperGlossary` used before the rules moved into the merge: empty,
  /// punctuation that would break the `(not …)` line, or a spelling identical to the term.
  private static func acceptedMisheard(_ raw: String?, for term: String) -> String? {
    guard let misheard = raw.map(normaliseTerm), !misheard.isEmpty,
      !misheard.contains(where: { "\",()".contains($0) }),
      GlossaryDocument.fold(misheard) != GlossaryDocument.fold(term)
    else { return nil }
    return misheard
  }

  private static func acceptedMisheard(_ raw: String, for term: String) -> String? {
    acceptedMisheard(Optional(raw), for: term)
  }

  /// Joins a new entry onto the glossary text. A plain comma list stays comma-joined; a
  /// line-based glossary (any newline, or a last line carrying a `(not …)` annotation) gets the
  /// entry on its own line, because after `Supraspinatus (not "Super Spinatus"), Lasègue` the
  /// parser would hand the new term the previous line's misheard forms.
  static func appendingEntry(_ entry: String, to existing: String) -> String {
    if existing.isEmpty { return entry }
    let trimmed = existing.trimmingCharacters(in: .whitespacesAndNewlines)
    let lastLine = trimmed.components(separatedBy: .newlines).last ?? trimmed
    let lineBased = trimmed.contains("\n") || GlossaryDocument.carriesAnnotation(lastLine)
    return lineBased ? trimmed + "\n" + entry : trimmed + ", " + entry
  }

  /// Trims the selection to what belongs in a vocabulary list: no surrounding whitespace, no
  /// trailing sentence punctuation, no internal line breaks. Everything else is left alone —
  /// capitalisation and internal punctuation are part of the spelling the user is asserting.
  static func normaliseTerm(_ raw: String) -> String {
    let collapsed = raw.components(separatedBy: .whitespacesAndNewlines)
      .filter { !$0.isEmpty }
      .joined(separator: " ")
    return collapsed.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?\"'()[]"))
  }

  /// Membership test for "Add Selection to Glossary". Comma-separated lines and one term per
  /// line are both real; annotations are read, not compared as raw text. Matching is
  /// `GlossaryDocument.fold`, so "Gödde" is the term "Godde" and a rejected spelling inside
  /// `(not …)` — a lowercased split on commas used to miss both.
  static func glossaryContains(_ term: String, in glossary: String) -> Bool {
    let needle = GlossaryDocument.fold(normaliseTerm(term))
    guard !needle.isEmpty else { return false }
    if GlossaryDocument.parse(glossary).entries.contains(where: {
      GlossaryDocument.fold(normaliseTerm($0.term)) == needle
    }) {
      return true
    }
    // Rejected spellings are read off the line, not off the entries: an annotation with
    // no term beside it never becomes an entry, and it is still a spelling the user rejected.
    for line in glossary.components(separatedBy: .newlines) {
      for rejected in GlossaryDocument.rejectedSpellings(on: line)
        where GlossaryDocument.fold(normaliseTerm(rejected)) == needle
      {
        return true
      }
    }
    return false
  }

  /// True when `term` is a correct spelling in `glossary`, not merely a rejected one.
  /// A rejected spelling must not be offered again as the right form (`glossaryContains`),
  /// but it may still be named as the mishearing of a different term.
  private static func glossaryListsAsTerm(_ term: String, in glossary: String) -> Bool {
    let needle = GlossaryDocument.fold(normaliseTerm(term))
    guard !needle.isEmpty else { return false }
    return GlossaryDocument.parse(glossary).entries.contains {
      GlossaryDocument.fold(normaliseTerm($0.term)) == needle
    }
  }

  /// Read Aloud rewrite prompt. Returns default if section missing or empty.
  func loadReadAloudRewritePrompt() -> String {
    (loadSection(.readAloudRewrite)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
      ?? AppConstants.defaultReadAloudRewritePrompt
  }

  /// Load full file content for the editor. Returns default formatted content if the file is missing
  /// (after migration attempt) or unreadable.
  func loadFullContent() -> String {
    guard case .contents = currentFile() else { return defaultFormattedContent() }
    prepareFile()
    guard case .contents(let content) = readFile() else { return defaultFormattedContent() }
    return content
  }

  /// Recreate the system-prompts file with app defaults. Used after "Delete context data".
  func resetSystemPromptsToDefaults() {
    ensureDirectoryExists()
    let before = sectionsOnDisk()
    if write(defaultFormattedContent(), reason: "reset to defaults") {
      recordChanges(from: before, source: .settings)
      NotificationCenter.default.post(name: .contextFileDidUpdate, object: nil)
    }
  }

  /// Save full file content from the editor. Parses sections and rewrites so format is canonical.
  @discardableResult
  func saveFullContent(_ rawContent: String, source: PromptHistorySource) -> Bool {
    if case .unreadable = currentFile() { return refuseWrite("save") }
    prepareFile()
    let before = sectionsOnDisk()
    guard write(formatContent(parseSections(from: rawContent)), reason: "save") else { return false }
    recordChanges(from: before, source: source)
    return true
  }

  /// Sets an additions section and blanks its legacy full prompt in one write. Writing the
  /// additions alone would do nothing while the legacy text replaces them. The old text gets its
  /// own history row first: history rows hold the new text, and the rolling `.bak` is soon
  /// overwritten. False when nothing was written.
  @discardableResult
  func replaceLegacyWithAdditions(
    _ section: SystemPromptSection, content: String, source: PromptHistorySource
  ) -> Bool {
    guard let legacy = section.legacyCounterpart else { return false }
    if case .unreadable = currentFile() {
      return refuseWrite("replace legacy \(legacy.rawValue)")
    }
    // Takes the lock itself, so it runs before the locked read below.
    prepareFile()
    let wrote: Bool = {
      migrationLock.lock()
      defer { migrationLock.unlock() }
      guard case .contents(let existing) = readFile() else { return false }
      var parsed = parseSections(from: existing)
      let before = parsed
      parsed[legacy] = ""
      parsed[section] = content
      guard writeAssumingLockHeld(
        formatContent(parsed), reason: "replace legacy \(legacy.rawValue) with additions")
      else { return false }
      let old = (before[legacy] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      if !old.isEmpty {
        appendHistoryRow(
          UnifiedSystemPromptHistoryEntry(
            ts: UserContextLog.nowString(now()), section: legacy.rawValue, source: source.rawValue,
            previousLength: old.count, newLength: old.count, content: old, model: nil),
          previousContent: old)
      }
      recordChanges(from: before, source: source)
      return true
    }()
    if wrote {
      NotificationCenter.default.post(name: .contextFileDidUpdate, object: nil)
    }
    return wrote
  }

  /// Update a single section (e.g. when the chat tool or an AI app applies a change). Writes the full file.
  /// Returns false — and leaves the file alone — when the file exists but cannot be read, because the
  /// only thing to merge the section into would then be the defaults.
  ///
  /// `source` is required: this is the one place a section's content changes for a user's or a
  /// model's edit, so it is also the one place that appends the history row
  /// (`system-prompts-history.jsonl`) — exactly one when the content changed, none when it did not.
  /// A call site cannot forget it, and none writes it a second time.
  @discardableResult
  func updateSection(_ section: SystemPromptSection, content: String, source: PromptHistorySource) -> Bool {
    switch currentFile() {
    case .unreadable: return refuseWrite("update section \(section.rawValue)")
    case .missing, .contents: break
    }
    // Migration takes the lock itself. Take it only after that returns: NSLock is not
    // recursive, and a read that happens before the lock is what a concurrent glossary
    // merge overwrites.
    prepareFile()
    let wrote = updateSectionWhileLocked(section, content: content, source: source)
    if wrote {
      NotificationCenter.default.post(name: .contextFileDidUpdate, object: nil)
    }
    return wrote
  }

  /// Caller must not hold `migrationLock`. Holds it across read, parse and write.
  /// Does not call `currentFile`, `prepareFile` or `write` (each of those locks).
  private func updateSectionWhileLocked(
    _ section: SystemPromptSection, content: String, source: PromptHistorySource
  ) -> Bool {
    migrationLock.lock()
    defer { migrationLock.unlock() }
    var parsed: [SystemPromptSection: String]
    switch readFile() {
    case .contents(let existing): parsed = parseSections(from: existing)
    case .missing: parsed = parseSections(from: defaultFormattedContent())
    case .unreadable: return refuseWrite("update section \(section.rawValue)")
    }
    let before = parsed
    parsed[section] = content
    guard writeAssumingLockHeld(formatContent(parsed), reason: "update section \(section.rawValue)") else {
      return false
    }
    recordChanges(from: before, source: source)
    return true
  }

  /// Current content for a section (raw, for display or comparison).
  /// Nil when the section is absent or the file cannot be read (see `unreadableReason`).
  func loadSection(_ section: SystemPromptSection) -> String? {
    loadAllSections()?[section]
  }

  /// Every section from one read of the file (plus a second only when the one-time lift or
  /// migration just rewrote it). Nil exactly when `loadSection` would be nil for every section:
  /// the file is missing or unreadable. A caller that needs several sections uses this instead of
  /// calling `loadSection` once per section.
  func loadAllSections() -> [SystemPromptSection: String]? {
    guard case .contents(var content) = currentFile() else { return nil }
    if prepareFile() {
      guard case .contents(let fresh) = readFile() else { return nil }
      content = fresh
    }
    return parseSections(from: content)
  }

  /// One line per section — custom, default or empty, plus a character count — and one for the file
  /// itself. Called once at launch so the next "my prompt is gone" report can be answered from the
  /// log. Never logs prompt content.
  func logStartupSummary() {
    let state = currentFile()
    // The account's real home, not the sandbox's (which is the container itself), so the log shows
    // which physical file was read.
    let home = getpwuid(getuid()).flatMap { String(validatingCString: $0.pointee.pw_dir) }
      ?? FileManager.default.homeDirectoryForCurrentUser.path
    let path = fileURL.path.replacingOccurrences(of: home, with: "~")
    switch state {
    case .missing:
      DebugLogger.logError("SYSTEM-PROMPTS: \(path) missing and could not be created — using defaults")
      return
    case .unreadable(let reason):
      DebugLogger.logError("SYSTEM-PROMPTS: \(path) exists but is unreadable (\(reason)) — using defaults, file left untouched")
      return
    case .contents:
      break
    }
    prepareFile()
    guard case .contents(let content) = readFile() else { return }
    let hasBackup = FileManager.default.fileExists(atPath: backupFileURL.path)
    DebugLogger.log("SYSTEM-PROMPTS: \(path) readable (\(content.count) chars, backup \(hasBackup ? "present" : "none"))")
    let parsed = parseSections(from: content)
    for section in SystemPromptSection.allCases {
      DebugLogger.log("SYSTEM-PROMPTS: section \(section.rawValue) = \(Self.describe(parsed[section], for: section))")
    }
  }

  /// "custom (1234 chars)", "legacy full prompt (1234 chars)", "additions (80 chars)",
  /// "empty (built-in)", "empty" or "missing". Never the prompt text.
  static func describe(_ body: String?, for section: SystemPromptSection) -> String {
    guard let body else { return "missing" }
    let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
    switch section {
    case .dictation, .promptMode:
      return trimmed.isEmpty ? "empty (built-in)" : "legacy full prompt (\(trimmed.count) chars)"
    case .dictationAdditions, .promptModeAdditions:
      return trimmed.isEmpty ? "empty" : "additions (\(trimmed.count) chars)"
    default:
      if trimmed.isEmpty { return "empty" }
      let kind = isCustomized(trimmed, for: section) ? "custom" : "default"
      return "\(kind) (\(trimmed.count) chars)"
    }
  }

  /// True when the section holds text the user wrote: non-empty and not any default the app shipped.
  static func isCustomized(_ body: String, for section: SystemPromptSection) -> Bool {
    let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
    return !trimmed.isEmpty && !SystemPromptDefaultsHistory.isShippedDefault(trimmed, for: section)
  }

  /// True when going from `old` to `new` changes at least one section the user had customized —
  /// the writes worth a backup.
  func changesCustomizedSection(from old: String, to new: String) -> Bool {
    let before = parseSections(from: old)
    let after = parseSections(from: new)
    return SystemPromptSection.allCases.contains { section in
      guard let previous = before[section], Self.isCustomized(previous, for: section) else { return false }
      return SystemPromptDefaultsHistory.normalized(previous)
        != SystemPromptDefaultsHistory.normalized(after[section] ?? "")
    }
  }

  /// Serialises the one-time lift and additions migration. `loadSection` runs on the main
  /// thread and on the loopback server queue; without this, both can pass the flags and a
  /// write can land between the read and the migration write. `write` takes the same lock.
  /// Not held while declining proposals or posting `contextFileDidUpdate` (observers call
  /// back into the store).
  private let migrationLock = NSLock()
  private var didLiftUnchangedDefaults = false
  private var didMigrateAdditions = false

  /// Outcome of one additions migration pass. `wrote` is true only when the file changed.
  private struct AdditionsMigrationResult {
    var wrote = false
    var superseded = Set<SystemPromptSection>()
  }

  /// Lift unchanged shipped defaults, then migrate legacy full prompts into additions.
  /// Migration runs after the lift so a section that is still a shipped default is on the
  /// current wording before it is classified. The whole pass, including its writes, holds
  /// `migrationLock` so it runs once and no other write interleaves. Proposal decline is
  /// scheduled on the main queue after the lock is released, never via `main.sync`.
  /// Returns whether the lift or migration rewrote the file.
  @discardableResult
  private func prepareFile() -> Bool {
    migrationLock.lock()
    let liftWrote = liftUnchangedDefaultsOnce()
    let migration = migrateAdditionsOnce()
    migrationLock.unlock()
    if liftWrote || migration.wrote {
      NotificationCenter.default.post(name: .contextFileDidUpdate, object: nil)
    }
    let wrote = liftWrote || migration.wrote
    guard !migration.superseded.isEmpty else { return wrote }
    let sections = migration.superseded
    let decline = declineLegacyProposals
    DispatchQueue.main.async {
      decline?(sections)
    }
    return wrote
  }

  /// Once per launch: sections the user never edited — still equal to some default this app has
  /// shipped before — are rewritten to the current default. Without this, a default that changes
  /// in an update stays frozen at whatever wording was materialised on first launch (see
  /// `SystemPromptDefaultsHistory`). Edited sections are never touched.
  /// Caller holds `migrationLock`. Returns whether the file was written.
  private func liftUnchangedDefaultsOnce() -> Bool {
    guard !didLiftUnchangedDefaults else { return false }
    guard case .contents(let content) = readFile() else { return false }
    didLiftUnchangedDefaults = true
    var parsed = parseSections(from: content)
    let upgrades = SystemPromptDefaultsHistory.upgrades(for: parsed)
    guard !upgrades.isEmpty else { return false }
    for (section, current) in upgrades { parsed[section] = current }
    let names = upgrades.keys.map(\.rawValue).sorted().joined(separator: ", ")
    return writeAssumingLockHeld(formatContent(parsed), reason: "lift unedited default(s): \(names)")
  }

  /// Outcome of classifying one legacy full prompt. `legacy` and `additions` are what to store.
  struct LegacyPromptMigration: Equatable {
    var caseNumber: Int
    var legacy: String
    var additions: String
  }

  /// Classifies one legacy section. Case 1 clears a shipped or empty prompt. Case 2 keeps only
  /// the lines that are not a single shipped core. Case 3 leaves a prompt that is the user's own,
  /// or a shipped core with paragraphs deleted or edited.
  ///
  /// A stripped remainder that still contains a line from some other shipped core is case 3:
  /// that shape is a damaged default, not a core plus the user's own rules. `lineSets` overrides
  /// the generated history in tests.
  static func migrateLegacyPrompt(
    _ raw: String, section: SystemPromptSection, lineSets: [Set<String>]? = nil
  ) -> LegacyPromptMigration {
    let legacy = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if legacy.isEmpty || SystemPromptDefaultsHistory.isShippedDefault(legacy, for: section) {
      return LegacyPromptMigration(caseNumber: 1, legacy: "", additions: "")
    }
    let sets = lineSets ?? SystemPromptDefaultsHistory.shippedLineSets[section] ?? []
    if let stripped = strippingShippedCore(legacy, lineSets: sets),
      !remainderContainsShippedLine(stripped, lineSets: sets)
    {
      return LegacyPromptMigration(caseNumber: 2, legacy: "", additions: stripped)
    }
    return LegacyPromptMigration(caseNumber: 3, legacy: legacy, additions: "")
  }

  /// Lines of `text` minus one shipped core, when `text` contains every line of some version.
  /// Keeps the order and original text of the remaining lines. Drops a header that ends with ":"
  /// when the line under it was dropped. Collapses runs of 3 or more newlines and trims.
  /// Nil when no version is fully contained.
  static func strippingShippedCore(_ text: String, lineSets: [Set<String>]) -> String? {
    let lines = text.components(separatedBy: "\n")
    var present = Set<String>()
    for line in lines {
      let norm = SystemPromptDefaultsHistory.normalized(line)
      guard !norm.isEmpty else { continue }
      present.insert(SystemPromptDefaultsHistory.fingerprint(line))
    }
    let matches = lineSets.filter { !$0.isEmpty && $0.isSubset(of: present) }
    guard let best = matches.max(by: { $0.count < $1.count }) else { return nil }
    return dropping(best, from: text)
  }

  /// Lines of `text` minus every line that appears in any shipped core. Same header, newline
  /// and trim rules as `strippingShippedCore`.
  static func strippingAnyShippedLines(_ text: String, lineSets: [Set<String>]) -> String {
    dropping(Set(lineSets.joined()), from: text)
  }

  /// Drops lines whose fingerprint is in `fingerprints` (empty-normalised lines stay), then a
  /// ":" header whose next line was dropped. Collapses runs of 3 or more newlines and trims.
  private static func dropping(_ fingerprints: Set<String>, from text: String) -> String {
    let lines = text.components(separatedBy: "\n")
    var drop = Array(repeating: false, count: lines.count)
    for (index, line) in lines.enumerated() {
      let norm = SystemPromptDefaultsHistory.normalized(line)
      if !norm.isEmpty, fingerprints.contains(SystemPromptDefaultsHistory.fingerprint(line)) {
        drop[index] = true
      }
    }
    if lines.count >= 2 {
      for index in stride(from: lines.count - 2, through: 0, by: -1) {
        let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
        if !drop[index], trimmed.hasSuffix(":"), drop[index + 1] {
          drop[index] = true
        }
      }
    }
    var joined = lines.enumerated().filter { !drop[$0.offset] }.map(\.element).joined(separator: "\n")
    while joined.contains("\n\n\n") {
      joined = joined.replacingOccurrences(of: "\n\n\n", with: "\n\n")
    }
    return joined.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func remainderContainsShippedLine(_ remainder: String, lineSets: [Set<String>]) -> Bool {
    guard !remainder.isEmpty else { return false }
    let shipped = Set(lineSets.joined())
    for line in remainder.components(separatedBy: "\n") {
      let norm = SystemPromptDefaultsHistory.normalized(line)
      guard !norm.isEmpty else { continue }
      if shipped.contains(SystemPromptDefaultsHistory.fingerprint(line)) { return true }
    }
    return false
  }

  /// Once per launch, after `liftUnchangedDefaultsOnce`. For each legacy section whose additions
  /// header is not in the file yet: case 1 clears a shipped or empty prompt, case 2 keeps only
  /// the user's extra lines, case 3 leaves the text as a full replacement. Writing the additions
  /// header, even with an empty body, marks that section done. One log line per section, counts
  /// only. Cases 1 and 2 decline pending proposals that still target the legacy section.
  /// Caller holds `migrationLock`. Does not decline proposals or post notifications.
  private func migrateAdditionsOnce() -> AdditionsMigrationResult {
    guard !didMigrateAdditions else { return AdditionsMigrationResult() }
    guard case .contents(let content) = readFile() else { return AdditionsMigrationResult() }
    didMigrateAdditions = true
    var parsed = parseSections(from: content)
    let pairs: [(SystemPromptSection, SystemPromptSection)] = [
      (.dictation, .dictationAdditions),
      (.promptMode, .promptModeAdditions),
    ]
    var changed = false
    var superseded = Set<SystemPromptSection>()
    for (legacy, additions) in pairs {
      guard parsed[additions] == nil else { continue }
      let body = parsed[legacy] ?? ""
      let outcome = Self.migrateLegacyPrompt(body, section: legacy)
      parsed[legacy] = outcome.legacy
      parsed[additions] = outcome.additions
      changed = true
      let legacyCount = body.trimmingCharacters(in: .whitespacesAndNewlines).count
      DebugLogger.log(
        "SYSTEM-PROMPTS: migration \(legacy.rawValue) case \(outcome.caseNumber) (legacy \(legacyCount) chars, additions \(outcome.additions.count) chars)")
      if outcome.caseNumber == 1 || outcome.caseNumber == 2 {
        superseded.insert(legacy)
      }
    }
    guard changed else { return AdditionsMigrationResult() }
    let before = parseSections(from: content)
    guard writeAssumingLockHeld(formatContent(parsed), reason: "migrate prompt additions") else {
      return AdditionsMigrationResult()
    }
    recordChanges(from: before, source: .migration)
    return AdditionsMigrationResult(wrote: true, superseded: superseded)
  }

  // MARK: - Change history

  /// Where history rows go: `system-prompts-history.jsonl` next to the prompts file, so a store
  /// rooted in a scratch directory (tests) keeps its history there and never in the real log.
  var historyFileURL: URL { contextDirectoryURL.appendingPathComponent(Self.historyFileName) }
  static let historyFileName = "system-prompts-history.jsonl"
  private let historyLock = NSLock()

  /// Sections as they are on disk now (trimmed bodies), for comparing before and after a write.
  /// An absent file reads as the defaults it is about to be created with.
  private func sectionsOnDisk() -> [SystemPromptSection: String] {
    switch readFile() {
    case .contents(let text): return parseSections(from: text)
    case .missing, .unreadable: return parseSections(from: defaultFormattedContent())
    }
  }

  /// Appends one history row for every section whose content differs from `before`. Not part of
  /// the "Save usage data" switch: this is the record of changes to the app's own configuration,
  /// the thing that lets the user (and a model) see why behaviour changed.
  private func recordChanges(from before: [SystemPromptSection: String], source: PromptHistorySource) {
    let after = sectionsOnDisk()
    for section in SystemPromptSection.allCases {
      let old = (before[section] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let new = (after[section] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      guard old != new else { continue }
      appendHistoryRow(
        UnifiedSystemPromptHistoryEntry(
          ts: UserContextLog.nowString(now()), section: section.rawValue, source: source.rawValue,
          previousLength: old.count, newLength: new.count, content: new, model: nil),
        previousContent: old)
    }
  }

  /// Settings autosaves on every typing pause; one edit would otherwise write dozens of rows and
  /// push older, meaningful ones out of the 500-line file.
  static let settingsCoalesceWindow: TimeInterval = 10 * 60
  /// Injectable clock, for tests.
  var now: () -> Date = Date.init
  /// What each section held when the current Settings editing session began (in memory, set when a
  /// session's first row is appended), to recognise an edit that was typed back to where it began.
  private var settingsSessionStart: [String: String] = [:]

  /// Appends `entry`, except that a Settings edit continues the previous row when that row is the
  /// last line of the file, is also a Settings edit of the same section and is under ten minutes
  /// old: the row is replaced, keeping its `previousLength` (the length before the session began).
  /// If the section is then back to what it held before the session, the row is dropped.
  private func appendHistoryRow(_ entry: UnifiedSystemPromptHistoryEntry, previousContent: String) {
    historyLock.lock()
    defer { historyLock.unlock() }
    do {
      let decoder = JSONDecoder()
      let existing = (try? String(contentsOf: historyFileURL, encoding: .utf8)) ?? ""
      var lines = existing.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
      let rows = lines.map { $0.data(using: .utf8).flatMap { try? decoder.decode(UnifiedSystemPromptHistoryEntry.self, from: $0) } }
      if entry.source == PromptHistorySource.settings.rawValue,
        let lastRow = rows.last ?? nil, lastRow.section == entry.section,
        lastRow.source == PromptHistorySource.settings.rawValue,
        let lastDate = UserContextLog.timestamp(lastRow.ts), now().timeIntervalSince(lastDate) < Self.settingsCoalesceWindow
      {
        let beforeSession = rows.dropLast().reversed().compactMap { $0 }.first { $0.section == entry.section }?.content
          ?? settingsSessionStart[entry.section]
        lines.removeLast()
        if let beforeSession,
          beforeSession.trimmingCharacters(in: .whitespacesAndNewlines) == entry.content
        {
          settingsSessionStart[entry.section] = nil
          DebugLogger.log("SYSTEM-PROMPTS: Settings edit of \(entry.section) reverted, history row dropped")
        } else {
          let merged = UnifiedSystemPromptHistoryEntry(
            ts: entry.ts, section: entry.section, source: entry.source,
            previousLength: lastRow.previousLength, newLength: entry.newLength,
            content: entry.content, model: nil)
          lines.append(String(decoding: try JSONEncoder().encode(merged), as: UTF8.self))
          DebugLogger.log("SYSTEM-PROMPTS: Coalesced Settings history row (\(entry.section))")
        }
        try (lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n"))
          .write(to: historyFileURL, atomically: true, encoding: .utf8)
        return
      }
      if entry.source == PromptHistorySource.settings.rawValue {
        settingsSessionStart[entry.section] = previousContent
      }
      let data = try JSONEncoder().encode(entry)
      try UserContextLog.appendLine(data, to: historyFileURL)
      DebugLogger.log("SYSTEM-PROMPTS: Appended history row (\(entry.section), \(entry.source))")
    } catch {
      DebugLogger.logError("SYSTEM-PROMPTS: Failed to append history row: \(error.logDescription)")
    }
  }

  // MARK: - File access

  enum FileState: Equatable {
    case missing
    case contents(String)
    /// The file exists (or its directory cannot be entered) but reading failed; carries the errno.
    case unreadable(String)
  }

  /// Reads the file, migrating defaults in only when it is genuinely absent (ENOENT). Records or
  /// clears `unreadableReason` and logs the transition into the unreadable state once.
  private func currentFile() -> FileState {
    ensureDirectoryExists()
    var state = readFile()
    if state == .missing {
      performMigration()
      state = readFile()
    }
    let reason: String? = { if case .unreadable(let r) = state { return r } else { return nil } }()
    stateLock.lock()
    let changed = reason != _unreadableReason
    _unreadableReason = reason
    stateLock.unlock()
    if changed, let reason {
      DebugLogger.logError("SYSTEM-PROMPTS: \(Self.fileName) exists but cannot be read: \(reason). Using defaults; the file will not be overwritten.")
    } else if changed {
      DebugLogger.log("SYSTEM-PROMPTS: \(Self.fileName) readable again")
    }
    return state
  }

  /// `stat` first, so "no such file" (migrate) is told apart from "not allowed to look" (EPERM /
  /// EACCES from App Data protection or permissions — never migrate, never overwrite).
  func readFile() -> FileState {
    var info = stat()
    if stat(fileURL.path, &info) != 0 {
      let code = errno
      return code == ENOENT ? .missing : .unreadable(Self.describeErrno(code))
    }
    do {
      let data = try Data(contentsOf: fileURL)
      guard let text = String(data: data, encoding: .utf8) else { return .unreadable("not valid UTF-8") }
      return .contents(text)
    } catch {
      let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
      if let underlying, underlying.domain == NSPOSIXErrorDomain {
        return .unreadable(Self.describeErrno(Int32(underlying.code)))
      }
      return .unreadable("read failed: \(error.localizedDescription)")
    }
  }

  private static func describeErrno(_ code: Int32) -> String {
    let name: String
    switch code {
    case EPERM: name = "EPERM"
    case EACCES: name = "EACCES"
    case ENOTDIR: name = "ENOTDIR"
    case EIO: name = "EIO"
    default: name = "errno \(code)"
    }
    return "\(name) (\(String(cString: strerror(code))))"
  }

  /// The editor autosaves every typing pause. Overwriting `.bak` on each of those saves would replace
  /// the original prompt with half-typed text seconds after the user started over-typing it, so a
  /// backup younger than this window is kept: it already holds the file from before the burst.
  static let backupBurstWindow: TimeInterval = 15 * 60

  private func backupIsFromCurrentEditBurst() -> Bool {
    guard let modified = (try? FileManager.default.attributesOfItem(atPath: backupFileURL.path))?[.modificationDate] as? Date
    else { return false }
    return Date().timeIntervalSince(modified) < Self.backupBurstWindow
  }

  /// Writes the whole file. If the write changes a section the user customized, the current file is
  /// first copied to `system-prompts.md.bak`; when that copy fails the write is abandoned.
  /// Takes `migrationLock` so the write cannot land in the middle of lift or migration.
  @discardableResult
  private func write(_ content: String, reason: String) -> Bool {
    migrationLock.lock()
    defer { migrationLock.unlock() }
    return writeAssumingLockHeld(content, reason: reason)
  }

  /// Caller holds `migrationLock`. Copies forward any `=== Name ===` block this build does not
  /// know, so a newer app's section is not dropped when this build rewrites the file.
  private func writeAssumingLockHeld(_ content: String, reason: String) -> Bool {
    var content = content
    if case .contents(let existing) = readFile() {
      content = preservingUnknownSections(from: existing, into: content)
      if existing == content { return true }
      if changesCustomizedSection(from: existing, to: content), !backupIsFromCurrentEditBurst() {
        do {
          try existing.write(to: backupFileURL, atomically: true, encoding: .utf8)
        } catch {
          DebugLogger.logError("SYSTEM-PROMPTS: Backup before \(reason) failed, not writing: \(error.logDescription)")
          return false
        }
      }
    }
    do {
      try content.write(to: fileURL, atomically: true, encoding: .utf8)
      DebugLogger.log("SYSTEM-PROMPTS: Wrote \(Self.fileName) (\(reason))")
      return true
    } catch {
      DebugLogger.logError("SYSTEM-PROMPTS: Failed to write (\(reason)): \(error.logDescription)")
      return false
    }
  }

  /// Header plus body, up to the next header, for every `=== Name ===` block that is neither a
  /// known section nor a removed header and that the new content does not already contain.
  private func preservingUnknownSections(from existing: String, into content: String) -> String {
    let lines = existing.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    var preserved: [String] = []
    var index = 0
    while index < lines.count {
      let trimmed = lines[index].trimmingCharacters(in: .whitespacesAndNewlines)
      guard SystemPromptSection.isHeaderLine(lines[index]) else {
        index += 1
        continue
      }
      let start = index
      index += 1
      while index < lines.count, !SystemPromptSection.isHeaderLine(lines[index]) {
        index += 1
      }
      let unknown = SystemPromptSection.section(forHeader: trimmed) == nil
        && !SystemPromptSection.isRemovedHeader(trimmed)
      guard unknown, !Self.containsHeader(trimmed, in: content) else { continue }
      preserved.append(lines[start..<index].joined(separator: "\n"))
    }
    guard !preserved.isEmpty else { return content }
    var result = content
    for block in preserved {
      if result.hasSuffix("\n\n") {
        result += block
      } else if result.hasSuffix("\n") {
        result += "\n" + block
      } else {
        result += "\n\n" + block
      }
    }
    return result
  }

  private static func containsHeader(_ header: String, in content: String) -> Bool {
    content.split(separator: "\n", omittingEmptySubsequences: false).contains {
      $0.trimmingCharacters(in: .whitespacesAndNewlines) == header
    }
  }

  private func refuseWrite(_ action: String) -> Bool {
    DebugLogger.logError("SYSTEM-PROMPTS: Refused to \(action): \(Self.fileName) exists but cannot be read (\(unreadableReason ?? "unknown"))")
    return false
  }

  // MARK: - Private

  private func ensureDirectoryExists() {
    AppSupportPaths.ensureDirectoryExists(contextDirectoryURL)
  }

  private func defaultFormattedContent() -> String {
    formatContent([
      .dictationAdditions: AppConstants.defaultDictationAdditions,
      .promptModeAdditions: AppConstants.defaultPromptModeAdditions,
      .dictation: "",
      .whisperGlossary: AppConstants.defaultWhisperGlossary,
      .promptMode: "",
      .chat: AppConstants.defaultChatSystemPrompt,
      .readAloudRewrite: AppConstants.defaultReadAloudRewritePrompt,
    ])
  }

  /// Additions sections are omitted when the key is absent, so a lift of an old file does not
  /// write their headers before migration has classified the legacy text. A present key, even
  /// with an empty body, is written and marks migration done.
  private func formatContent(_ sections: [SystemPromptSection: String]) -> String {
    SystemPromptSection.allCases.compactMap { section -> String? in
      if section.legacyCounterpart != nil, sections[section] == nil {
        return nil
      }
      let body = sections[section] ?? ""
      return section.fileHeader + "\n\n" + body
    }.joined(separator: "\n\n")
  }

  private func parseSections(from content: String) -> [SystemPromptSection: String] {
    var result: [SystemPromptSection: String] = [:]
    let lines = content.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    var i = 0
    while i < lines.count {
      let line = lines[i]
      if let section = SystemPromptSection.section(forHeader: line) {
        var bodyLines: [String] = []
        i += 1
        while i < lines.count {
          if SystemPromptSection.isHeaderLine(lines[i]) { break }
          bodyLines.append(lines[i])
          i += 1
        }
        let body = bodyLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        result[section] = body
      } else if SystemPromptSection.isRemovedHeader(line) {
        i += 1
        while i < lines.count {
          if SystemPromptSection.isHeaderLine(lines[i]) { break }
          i += 1
        }
      } else {
        i += 1
      }
    }
    return result
  }

  /// First launch only: writes the defaults (or the pre-file UserDefaults prompts). Uses
  /// `.withoutOverwriting` (O_EXCL), so even a racing or mis-detected "missing" cannot replace an
  /// existing file.
  private func performMigration() {
    let dictation = UserDefaults.standard.string(forKey: UserDefaultsKeys.customPromptText) ?? ""
    let promptMode = UserDefaults.standard.string(forKey: UserDefaultsKeys.promptModeSystemPrompt) ?? ""
    // Additions headers are omitted on purpose. The next read classifies these legacy bodies.
    let content = formatContent([
      .dictation: dictation,
      .whisperGlossary: AppConstants.defaultWhisperGlossary,
      .promptMode: promptMode,
      .chat: AppConstants.defaultChatSystemPrompt,
      .readAloudRewrite: AppConstants.defaultReadAloudRewritePrompt,
    ])
    do {
      try Data(content.utf8).write(to: fileURL, options: .withoutOverwriting)
      DebugLogger.log("SYSTEM-PROMPTS: Created \(Self.fileName) (migrated from UserDefaults / defaults)")
    } catch {
      DebugLogger.logError("SYSTEM-PROMPTS: Creating \(Self.fileName) failed: \(error.logDescription)")
    }
  }
}

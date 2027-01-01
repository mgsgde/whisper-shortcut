//
//  QuickActionStore.swift
//  WhisperShortcut
//
//  Dictate Prompt quick actions for ⌘2. Usage over the last 30 days decides which
//  of the user's own prompts appear; learned entries only fill free rows. Position
//  stays fixed — Settings order for own prompts, then learned order — and stable
//  slots when there are no own prompts. The log is read off the main thread and
//  cached; the ⌘2 path only touches the cache and UserDefaults.
//

import Foundation

/// Coarse intent of a Dictate Prompt instruction, derived from its normalized key.
/// Drives the SF Symbol shown in front of an entry and cross-language de-duplication.
enum QuickActionKind: Equatable {
  case correct, rewrite, shorten, format, translate, other

  /// SF Symbol shown in front of the entry.
  var symbolName: String {
    switch self {
    case .correct: return "checkmark.circle"
    case .rewrite: return "pencil"
    case .shorten: return "arrow.down.right.and.arrow.up.left"
    case .format: return "list.bullet"
    case .translate: return "globe"
    case .other: return "text.bubble"
    }
  }

  /// Classifies a normalized key (output of `QuickActionStore.normalizeKey`) by substring
  /// match, first match wins. Order matters: shorten is checked before format before correct
  /// before rewrite, so e.g. "formatiere neu" doesn't fall through to rewrite and
  /// "formuliere neu kürzer" lands on shorten, not rewrite.
  static func classify(_ key: String) -> QuickActionKind {
    let lowered = key.lowercased()
    // Whole-word matching (R217): a token must start a word, so "information" is not "format"
    // and "comfortable" is not "table". Tokens are stems ("kürz" → "kürzer"), so the word may
    // continue — except for the few words that merely begin with a token.
    let words = lowered
      .split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "-") })
      .map(String.init)
    let notVerbs = ["shortcut", "shortage", "tablet", "fixture", "bulletin", "formation"]
    func hasToken(_ tokens: [String]) -> Bool {
      words.contains { word in
        !notVerbs.contains(where: { word.hasPrefix($0) }) && tokens.contains(where: { word.hasPrefix($0) })
      }
    }

    let shortenTokens = ["kürz", "kurz", "short", "concise", "condense", "raccourc", "acorta"]
    if hasToken(shortenTokens) { return .shorten }

    let translateTokens = ["übersetz", "translat", "tradui", "tradu"]
    if hasToken(translateTokens) { return .translate }

    let formatTokens = [
      "format", "to-do", "todo", "bullet", "aufzähl", "markdown", "tabelle", "table",
    ]
    if hasToken(formatTokens) { return .format }

    let correctTokens = [
      "korrig", "corrig", "correct", "fix", "grammat", "grammar", "rechtschreib", "spelling",
      "tippfehler", "typo", "proofread",
    ]
    if hasToken(correctTokens) { return .correct }

    let rewriteTokens = [
      "formulier", "rewrite", "rephrase", "reword", "umschreib", "reformul", "klarer", "clearer",
    ]
    if hasToken(rewriteTokens) { return .rewrite }

    return .other
  }
}

struct QuickAction: Equatable, Identifiable {
  var id: String { key }
  /// Normalized grouping key. Not shown.
  let key: String
  /// What the list shows and what the model receives.
  let text: String
  /// Derived from `key`; drives the icon and de-duplication.
  var kind: QuickActionKind { QuickActionKind.classify(key) }
  /// True for the built-in defaults (`QuickActionStore.fallbackTexts`) only.
  var isBuiltIn = false
  /// Needs a selection to act on: a built-in default, or text that is only an edit verb
  /// ("Korrigiere") — the same rule `refusesEditWithoutSelection` applies. `kind` is a substring
  /// guess that drives the icon, so it must not decide that "Write a short reply" is an edit.
  var isEdit: Bool { isBuiltIn || DictatePromptSelectionDecision.isBareEditCommand(text) }
}

/// Dictate Prompt quick actions for ⌘2.
///
/// Usage over the last 30 days decides which of the user's own prompts the card shows.
/// Own prompts always come first; learned ones only fill free rows. The ones that make
/// the card then keep a fixed position: own prompts in their Settings order, then
/// learned entries in learned order. Without own prompts the card uses stable slots
/// instead of recency order. Built-in defaults fill the list only when the user has
/// none of their own: when logging is off, Offline Mode is on, or fewer than three
/// learned instructions clear the bar.
final class QuickActionStore {

  static let shared = QuickActionStore()

  static let lookbackDays = 30
  static let maxEntries = 5
  /// Own prompts kept in Settings. The ⌘2 card shows the `cardEntries` most-used of them.
  static let maxCustomEntries = 9
  /// How many prompts the ⌘2 card shows above the text field. Own prompts fill those rows first.
  static let cardEntries = 3
  static let minimumCount = 2
  static let maxKeyLength = 60
  /// Below this many learned entries the built-in defaults fill the rest of the list.
  static let minimumLearnedToSkipDefaults = 3

  static let fallbackTexts = [
    "Fix grammar and spelling",
    "Rewrite more clearly",
    "Make it shorter",
    "Format as a to-do",
    "Translate to English",
  ]

  private static let fillerTokens: Set<String> = ["ähm", "äh", "ehm", "um", "uh"]
  private static let edgePunctuation = CharacterSet(charactersIn: ".,!?;:")

  private let cacheLock = NSLock()
  /// Learned entries only, no built-in defaults. Combined with the user's prompts in `current()`.
  private var cachedLearned: [QuickAction]
  private var cachedForceFallback: Bool
  /// Normalized key → uses in the last `lookbackDays`. Every key, including a single use.
  private var cachedCounts: [String: Int]

  private let defaults: UserDefaults
  private let savingUsageData: () -> Bool
  private let instructions: () -> [String]

  /// The parameters are test seams; the app uses `shared`.
  init(
    defaults: UserDefaults = .standard,
    savingUsageData: @escaping () -> Bool = { ContextLoggingPreference.storedFlag },
    instructions: (() -> [String])? = nil
  ) {
    self.defaults = defaults
    self.savingUsageData = savingUsageData
    self.instructions = instructions ?? { Self.promptInstructions(lastDays: Self.lookbackDays) }
    cachedLearned = []
    cachedForceFallback = false
    cachedCounts = [:]
  }

  /// Cache and UserDefaults only. Safe on the ⌘2 path — never reads the log.
  func current() -> [QuickAction] {
    let saving = savingUsageData()
    cacheLock.lock()
    defer { cacheLock.unlock() }
    return Self.combined(
      custom: Self.storedCustomTexts(in: defaults),
      // The cache can predate switching "Save usage data" off: learned prompts are usage data
      // and may name people, so they are checked at display time, not only at refresh.
      learned: saving ? cachedLearned : [],
      forceFallback: cachedForceFallback,
      includeLearned: Self.learnedEnabled(in: defaults),
      counts: cachedCounts)
  }

  /// Forgets everything derived from usage: the learned cache and the prompts last run from the
  /// card. The user's own prompts stay. Call after the usage data was deleted.
  func clear() {
    cacheLock.lock()
    cachedLearned = []
    cachedCounts = [:]
    cacheLock.unlock()
    defaults.removeObject(forKey: UserDefaultsKeys.dictatePromptRecentQuickActions)
    defaults.removeObject(forKey: UserDefaultsKeys.dictatePromptQuickActionSlots)
    defaults.removeObject(forKey: UserDefaultsKeys.dictatePromptPreselectRecent)
  }

  /// What the ⌘2 card lists, and which entry it opens on. Cache and UserDefaults only.
  func forCard() -> (actions: [QuickAction], preselectIndex: Int?) {
    Self.card(
      custom: Self.storedCustomTexts(), recent: Self.storedRecentTexts(), ranked: current(),
      preselect: Self.preselectsRecent, slots: Self.storedSlotTexts())
  }

  /// With prompts of the user's own, the card lists the prompts in `ranked` (Settings order,
  /// then learned order) and shows `cardEntries` rows. The last one run is highlighted where
  /// it stands when that prompt is still on the card.
  /// Without, it lists the fixed slots (`cardList`; the recent list when `slots` is empty)
  /// and highlights the last-run entry where it stands.
  static func card(
    custom: [String], recent: [String], ranked: [QuickAction], preselect: Bool,
    slots: [String]
  ) -> (actions: [QuickAction], preselectIndex: Int?) {
    let list: [QuickAction]
    if customActions(from: custom).isEmpty {
      list = cardList(recent: slots.isEmpty ? recent : slots, ranked: ranked)
    } else {
      list = Array(ranked.prefix(cardEntries))
    }
    guard preselect, let last = recent.first else { return (list, nil) }
    let key = normalizeKey(last.trimmingCharacters(in: .whitespacesAndNewlines))
    return (list, list.firstIndex { $0.key == key })
  }

  /// Texts in the order given — the fixed slots, or the recent list when none are stored yet
  /// (an entry that also ranks keeps its flags, so a built-in default stays an edit), then
  /// ranked entries not already listed, capped at `cardEntries`.
  static func cardList(recent: [String], ranked: [QuickAction]) -> [QuickAction] {
    var result: [QuickAction] = []
    var seen: Set<String> = []
    let rankedByKey = Dictionary(ranked.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
    for raw in recent {
      let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      let key = normalizeKey(text)
      if key.isEmpty || seen.contains(key) { continue }
      seen.insert(key)
      result.append(rankedByKey[key] ?? QuickAction(key: key, text: text))
    }
    for action in ranked where !seen.contains(action.key) {
      seen.insert(action.key)
      result.append(action)
    }
    return Array(result.prefix(cardEntries))
  }

  /// Instructions last run from the card, most recent first.
  static func storedRecentTexts() -> [String] {
    UserDefaults.standard.stringArray(forKey: UserDefaultsKeys.dictatePromptRecentQuickActions) ?? []
  }

  /// Display order of the card when the user has no prompts of their own.
  static func storedSlotTexts() -> [String] {
    UserDefaults.standard.stringArray(forKey: UserDefaultsKeys.dictatePromptQuickActionSlots) ?? []
  }

  /// Whether the card opens on the last-run entry: the last run picked an entry.
  static var preselectsRecent: Bool {
    UserDefaults.standard.bool(forKey: UserDefaultsKeys.dictatePromptPreselectRecent)
  }

  /// Records what a Dictate Prompt run used. `text`: the entry or typed instruction, moved to
  /// the front of the recent list (typed text longer than `maxKeyLength` is not kept — it is a
  /// one-off, not a prompt to repeat; a picked entry is kept at any length) and folded into the
  /// slot list. nil: the spoken instruction. `fromEntry`: an entry was picked, so the next card
  /// opens on it.
  static func recordUse(text: String?, fromEntry: Bool) {
    let defaults = UserDefaults.standard
    defaults.set(fromEntry, forKey: UserDefaultsKeys.dictatePromptPreselectRecent)
    guard let text else { return }
    let newRecent = updatedRecent(storedRecentTexts(), using: text, fromEntry: fromEntry)
    defaults.set(newRecent, forKey: UserDefaultsKeys.dictatePromptRecentQuickActions)
    defaults.set(
      updatedSlots(storedSlotTexts(), recent: newRecent),
      forKey: UserDefaultsKeys.dictatePromptQuickActionSlots)
  }

  /// `text` in front, earlier entries with the same key dropped, capped at `cardEntries`.
  /// Empty keys are rejected. The `maxKeyLength` limit applies to typed text only; a picked
  /// entry (`fromEntry: true`) is kept at any length.
  static func updatedRecent(_ recent: [String], using text: String, fromEntry: Bool = false)
    -> [String]
  {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let key = normalizeKey(trimmed)
    guard !key.isEmpty, fromEntry || key.count <= maxKeyLength else { return recent }
    let rest = recent.filter { normalizeKey($0) != key }
    return Array(([trimmed] + rest).prefix(cardEntries))
  }

  /// Fixed display order for the card when the user has no prompts of their own.
  /// A slot stays put while its key is still in `recent`; one that has dropped out becomes
  /// a hole, filled top to bottom with `recent` entries not already placed (in `recent`
  /// order). Leftover holes are dropped, anything still unplaced is appended, and the
  /// result is capped at `cardEntries`. A kept slot keeps its own spelling. Empty `slots`
  /// returns `recent` (capped), so the first run matches the list already stored.
  static func updatedSlots(_ slots: [String], recent: [String]) -> [String] {
    var recentKeys = Set<String>()
    for raw in recent {
      let key = normalizeKey(raw)
      if !key.isEmpty { recentKeys.insert(key) }
    }

    var placed: [String?] = []
    var keptKeys = Set<String>()
    for raw in slots {
      let key = normalizeKey(raw)
      if !key.isEmpty, recentKeys.contains(key), keptKeys.insert(key).inserted {
        placed.append(raw)
      } else {
        placed.append(nil)
      }
    }

    var incoming: [String] = []
    var seen = keptKeys
    for raw in recent {
      let key = normalizeKey(raw)
      if key.isEmpty || !seen.insert(key).inserted { continue }
      incoming.append(raw)
    }

    var result: [String] = []
    var next = 0
    for entry in placed {
      if let entry {
        result.append(entry)
      } else if next < incoming.count {
        result.append(incoming[next])
        next += 1
      }
    }
    if next < incoming.count {
      result.append(contentsOf: incoming[next...])
    }
    return Array(result.prefix(cardEntries))
  }

  /// Re-reads the interaction log and replaces the cached learned list. Call off the main thread.
  func refresh() {
    let instructions = self.instructions()
    let forceFallback = !ContextLoggingPreference.isEnabled || OfflineMode.isEnabled
    let learned = Self.rankLearned(from: instructions)
    let counts = Self.usageCounts(from: instructions)
    cacheLock.lock()
    cachedLearned = learned
    cachedForceFallback = forceFallback
    cachedCounts = counts
    cacheLock.unlock()
    DebugLogger.log(
      "QUICK-ACTIONS: Cached \(learned.count) entries from \(instructions.count) prompt logs")
  }

  /// Also show prompts learned from usage. Unset → true.
  static var learnedEnabled: Bool { learnedEnabled(in: .standard) }

  private static func learnedEnabled(in defaults: UserDefaults) -> Bool {
    defaults.object(
      forKey: UserDefaultsKeys.dictatePromptLearnedQuickActionsEnabled) as? Bool ?? true
  }

  /// The user's own quick prompts in display order. May include blanks still being edited.
  static func storedCustomTexts(in defaults: UserDefaults = .standard) -> [String] {
    defaults.stringArray(forKey: UserDefaultsKeys.dictatePromptCustomQuickActions) ?? []
  }

  /// Groups prompt instructions, drops same-kind single-word duplicates across languages
  /// (e.g. "Korrigiere" / "Corriger"), and, when asked or when fewer than three qualify,
  /// pads with the built-in defaults. Learned entries stay in front.
  static func ranked(from instructions: [String], forceFallback: Bool) -> [QuickAction] {
    applyingFallback(to: rankLearned(from: instructions), forceFallback: forceFallback)
  }

  /// Learned entries, padded with built-in defaults when asked or when fewer than
  /// `minimumLearnedToSkipDefaults` qualify.
  private static func applyingFallback(
    to learned: [QuickAction], forceFallback: Bool
  ) -> [QuickAction] {
    let fill = forceFallback || learned.count < minimumLearnedToSkipDefaults
    guard fill else { return learned }
    return padding(learned)
  }

  /// With own prompts, usage over the last 30 days ranks those prompts alone by
  /// `counts` (a missing key counts as 0; ties keep Settings order) and the first
  /// `cardEntries` of them always come first. Learned entries only fill the rows left
  /// free, in `learned` order: a key already owned is skipped, and so is a learned
  /// entry whose kind matches one already taken by a selected own prompt or an earlier
  /// selected learned entry (`.other` is not compared). The result is the selected own
  /// prompts in Settings order, then the selected learned entries in `learned` order.
  /// Usage decides which own prompts show, never where, and a learned entry never
  /// displaces an own prompt.
  /// Own prompts are capped at `maxCustomEntries` before ranking; learning off returns
  /// them in their own order, still capped at `cardEntries`.
  /// With no own prompts, learning on returns the same list as `ranked`; learning off
  /// returns nothing. Built-in defaults are never appended once the user has prompts
  /// of their own.
  static func combined(
    custom: [String], learned: [QuickAction], forceFallback: Bool, includeLearned: Bool,
    counts: [String: Int] = [:]
  ) -> [QuickAction] {
    let own = customActions(from: custom)
    if own.isEmpty {
      guard includeLearned else { return [] }
      return applyingFallback(to: learned, forceFallback: forceFallback)
    }
    guard includeLearned else { return Array(own.prefix(cardEntries)) }

    let ownRanked = own.enumerated().sorted { lhs, rhs in
      let left = counts[lhs.element.key] ?? 0
      let right = counts[rhs.element.key] ?? 0
      if left != right { return left > right }
      return lhs.offset < rhs.offset
    }.map(\.element)
    let ownSelectedKeys = Set(ownRanked.prefix(cardEntries).map(\.key))
    let ownOnCard = own.filter { ownSelectedKeys.contains($0.key) }

    var takenKinds = Set(ownOnCard.map(\.kind).filter { $0 != .other })
    let ownKeys = Set(own.map(\.key))
    var learnedOnCard: [QuickAction] = []
    for action in learned {
      if learnedOnCard.count >= cardEntries - ownOnCard.count { break }
      if ownKeys.contains(action.key) { continue }
      if action.kind != .other, takenKinds.contains(action.kind) { continue }
      learnedOnCard.append(action)
      if action.kind != .other { takenKinds.insert(action.kind) }
    }
    return ownOnCard + learnedOnCard
  }

  /// One row per own prompt and per cached learned entry, most used first. `on_card` is
  /// whether that key is in `current()`. `current()` runs before the lock: NSLock does not re-enter.
  func usageSummary() -> [[String: Any]] {
    let onCard = Set(current().map(\.key))
    let saving = savingUsageData()
    cacheLock.lock()
    let learned = saving ? cachedLearned : []
    let counts = cachedCounts
    cacheLock.unlock()

    struct Row {
      let text: String
      let uses: Int
      let own: Bool
      let onCard: Bool
      let index: Int
    }
    var rows: [Row] = []
    var seen = Set<String>()
    func append(_ action: QuickAction, own: Bool) {
      if seen.contains(action.key) { return }
      seen.insert(action.key)
      rows.append(Row(
        text: action.text, uses: counts[action.key] ?? 0, own: own,
        onCard: onCard.contains(action.key), index: rows.count))
    }
    for action in Self.customActions(from: Self.storedCustomTexts(in: defaults)) { append(action, own: true) }
    for action in learned { append(action, own: false) }
    rows.sort { lhs, rhs in
      if lhs.uses != rhs.uses { return lhs.uses > rhs.uses }
      return lhs.index < rhs.index
    }
    return rows.map { row in
      [
        "text": row.text, "uses_30d": row.uses, "own": row.own, "on_card": row.onCard,
      ] as [String: Any]
    }
  }

  /// Trimmed custom prompts in order. Blanks, empty keys, and later duplicate keys are
  /// dropped; text is kept as typed.
  private static func customActions(from texts: [String]) -> [QuickAction] {
    var result: [QuickAction] = []
    var seen: Set<String> = []
    for raw in texts {
      if result.count >= maxCustomEntries { break }
      let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      if text.isEmpty { continue }
      let key = normalizeKey(text)
      if key.isEmpty || seen.contains(key) { continue }
      seen.insert(key)
      result.append(QuickAction(key: key, text: text))
    }
    return result
  }

  // MARK: - Ranking

  /// Uses per normalized key. Every key counts, including a single use. Empty keys and the
  /// voice-instruction placeholder are skipped.
  static func usageCounts(from instructions: [String]) -> [String: Int] {
    let placeholder = normalizeKey(SpeechService.voiceInstructionPlaceholder)
    var counts: [String: Int] = [:]
    for raw in instructions {
      let key = normalizeKey(raw)
      if key.isEmpty || key == placeholder { continue }
      counts[key, default: 0] += 1
    }
    return counts
  }

  /// Groups prompt instructions and drops same-kind single-word duplicates across
  /// languages. No built-in defaults; `ranked` adds those.
  static func rankLearned(from instructions: [String]) -> [QuickAction] {
    let placeholder = normalizeKey(SpeechService.voiceInstructionPlaceholder)
    var buckets: [String: Bucket] = [:]

    for (index, raw) in instructions.enumerated() {
      let key = normalizeKey(raw)
      if key.isEmpty || key.count > maxKeyLength || key == placeholder { continue }
      var bucket = buckets[key] ?? Bucket(firstIndex: index)
      bucket.count += 1
      let spelling = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      if bucket.spellingCounts[spelling] == nil {
        bucket.spellingOrder.append(spelling)
      }
      bucket.spellingCounts[spelling, default: 0] += 1
      buckets[key] = bucket
    }

    let sorted = buckets
      .filter { $0.value.count >= minimumCount }
      .sorted { lhs, rhs in
        if lhs.value.count != rhs.value.count { return lhs.value.count > rhs.value.count }
        return lhs.value.firstIndex < rhs.value.firstIndex
      }
      .map { key, bucket in
        QuickAction(key: key, text: displayText(from: bucket.winningSpelling))
      }

    // Drop single-word entries whose kind duplicates an earlier, also single-word entry
    // (e.g. "korrigiere" and "corriger" are the same intent in two languages). Multi-word
    // entries are kept even when their kind repeats, since they carry more specific intent
    // (e.g. "formuliere neu" and "formuliere neu kürzer" both survive). Done before
    // `.prefix(maxEntries)` so the list still fills up to five.
    var keptSingleWordKinds: Set<QuickActionKind> = []
    var deduped: [QuickAction] = []
    for action in sorted {
      let isSingleWord = !action.key.contains(" ")
      if action.kind != .other, isSingleWord, keptSingleWordKinds.contains(action.kind) {
        continue
      }
      if action.kind != .other, isSingleWord {
        keptSingleWordKinds.insert(action.kind)
      }
      deduped.append(action)
    }

    return Array(deduped.prefix(maxEntries))
  }

  /// Fills the list up to `maxEntries` with built-in defaults, skipping a default whose key
  /// already appears and a default whose kind (other than `.other`) a learned entry already
  /// covers (e.g. learned "Korrigiere" skips the "Fix grammar and spelling" fallback).
  private static func padding(_ learned: [QuickAction]) -> [QuickAction] {
    var result = learned
    var seen = Set(learned.map(\.key))
    var seenKinds = Set(learned.map(\.kind).filter { $0 != .other })
    for text in fallbackTexts {
      if result.count >= maxEntries { break }
      let key = normalizeKey(text)
      if key.isEmpty || seen.contains(key) { continue }
      let kind = QuickActionKind.classify(key)
      if kind != .other, seenKinds.contains(kind) { continue }
      seen.insert(key)
      if kind != .other { seenKinds.insert(kind) }
      result.append(QuickAction(key: key, text: text, isBuiltIn: true))
    }
    return result
  }

  /// Lowercase, trim, strip leading/trailing punctuation, drop filler tokens, collapse whitespace.
  static func normalizeKey(_ raw: String) -> String {
    let stripped = stripEdgePunctuation(
      raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines))
    let tokens = stripped.split(whereSeparator: { $0.isWhitespace }).compactMap { token -> String? in
      let cleaned = stripEdgePunctuation(String(token))
      if cleaned.isEmpty || fillerTokens.contains(cleaned) { return nil }
      return cleaned
    }
    return tokens.joined(separator: " ")
  }

  /// Most-frequent raw spelling, trimmed, one trailing period removed, first letter uppercased.
  static func displayText(from spelling: String) -> String {
    var text = spelling.trimmingCharacters(in: .whitespacesAndNewlines)
    if text.hasSuffix(".") {
      text.removeLast()
      text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    guard let first = text.first else { return text }
    return String(first).uppercased() + text.dropFirst()
  }

  private static func stripEdgePunctuation(_ value: String) -> String {
    var text = value
    while let last = text.unicodeScalars.last, edgePunctuation.contains(last) {
      text.unicodeScalars.removeLast()
    }
    while let first = text.unicodeScalars.first, edgePunctuation.contains(first) {
      text.unicodeScalars.removeFirst()
    }
    return text
  }

  private static func promptInstructions(lastDays: Int) -> [String] {
    UserContextLog.interactions(lastDays: lastDays, mode: .prompt).compactMap(\.userInstruction)
  }

  private struct Bucket {
    var count = 0
    var firstIndex: Int
    var spellingOrder: [String] = []
    var spellingCounts: [String: Int] = [:]

    var winningSpelling: String {
      var best = spellingOrder.first ?? ""
      var bestCount = 0
      for spelling in spellingOrder {
        let seen = spellingCounts[spelling] ?? 0
        if seen > bestCount {
          best = spelling
          bestCount = seen
        }
      }
      return best
    }
  }
}

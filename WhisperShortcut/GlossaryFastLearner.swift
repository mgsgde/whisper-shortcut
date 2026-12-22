//
//  GlossaryFastLearner.swift
//  WhisperShortcut
//
//  Typed chat text is treated as ground-truth spelling.
//  Capitalized typed words are fuzzy-matched against recently dictated transcripts; when a
//  transcript contains a same-sounding but differently spelled word, the transcript word is
//  the machine's misspelling of what the user just typed — the typed spelling is added to
//  the Whisper Glossary immediately, so the very next dictation is conditioned with it.
//  A single typed occurrence is enough evidence.
//
//  False-positive guard: a matched pair is only accepted when at least one side is unknown
//  to the system spell checker. Two ordinary dictionary words that happen to sound alike
//  ("Woche"/"Wache") are both known and are rejected; a real dictation misspelling is
//  almost always a non-word ("Görde"). The typed side must NOT be required to be unknown —
//  names like the user's own surname are often "known" via Contacts integration.
//  The dictated word must also be unknown in German and English: when the machine wrote a
//  correct word and the user typed a near-miss of it, the typed one is the typo. Without
//  both dictionaries that cannot be told, so nothing is learned. For the same reason a
//  dictated spelling already listed in the glossary is never "corrected".
//

import AppKit
import Foundation

final class GlossaryFastLearner {

  static let shared = GlossaryFastLearner()

  private let queue = DispatchQueue(label: "com.whisper-shortcut.glossaryfastlearner", qos: .utility)

  /// How far back dictation transcripts are scanned for phonetic near-misses.
  private let transcriptWindowDays = 14
  /// Cap per typed message so a pasted document can never flood the glossary.
  private let maxAdditionsPerMessage = 3
  private let minTokenLength = 4
  private let maxCandidatesPerMessage = 12
  /// A 2-edit fuzzy match is only trusted when the shorter word is at least this long. Below it,
  /// two edits are enough to turn one real word into an unrelated one ("Kimika"→"Kimi",
  /// "Margen"→"Machen"), which is how junk enters the glossary. Genuine ASR name-mishearings are
  /// almost always a SINGLE edit ("Gödde"→"Göde", "Nebius"→"Nebbius", "Groq"→"Grok"), so short
  /// words require an exact single-edit near-miss.
  private static let minLengthForTwoEdits = 8

  /// The glossary file. Tests pass a scratch store; the shared learner uses the real one.
  private let store: SystemPromptsStore

  init(store: SystemPromptsStore = .shared) {
    self.store = store
  }

  /// Follows the same "Save usage data" toggle as ContextLogger: the transcripts this
  /// feature matches against only exist when interaction logging is enabled.
  private var isEnabled: Bool { ContextLoggingPreference.isEnabled }

  /// Entry point. Call with text the user typed themselves (chat composer).
  /// Safe to call from any thread; all work is deferred off the caller.
  func learnFromTypedText(_ text: String) {
    guard isEnabled else { return }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.count >= minTokenLength else { return }
    queue.async { [weak self] in
      guard let self else { return }
      let candidates = self.capitalizedTokens(in: trimmed).prefix(self.maxCandidatesPerMessage)
      guard !candidates.isEmpty else { return }
      let pairs = self.findMatches(
        candidates: Array(candidates), transcripts: self.recentTranscriptionResults)
      guard !pairs.isEmpty else { return }
      // NSSpellChecker is not thread-safe — filter the (few) matched pairs on main.
      DispatchQueue.main.async {
        let dictionariesAvailable = Self.dictationDictionariesAvailable()
        let accepted = pairs.filter {
          Self.acceptsLearnedPair(
            typed: $0.typed, transcript: $0.transcript,
            dictionariesAvailable: dictionariesAvailable,
            isKnownWord: Self.isKnownWord,
            isKnownWordInDictationLanguages: Self.isKnownWordInDictationLanguages)
        }
        guard !accepted.isEmpty else { return }
        self.queue.async { self.commit(pairs: accepted) }
      }
    }
  }

  /// The spell-check guard from the file header. Lookups are passed in so tests need no
  /// NSSpellChecker.
  static func acceptsLearnedPair(
    typed: String, transcript: String, dictionariesAvailable: Bool,
    isKnownWord: (String) -> Bool,
    isKnownWordInDictationLanguages: (String) -> Bool
  ) -> Bool {
    guard dictionariesAvailable else { return false }
    guard !isKnownWord(typed) || !isKnownWord(transcript) else { return false }
    return !isKnownWordInDictationLanguages(transcript)
  }

  /// Explicit correction via the chat tool `remember_dictation_term`: appends the term to the
  /// Whisper Glossary immediately, optionally with the misheard variant as a negative example
  /// (the glossary is free text in the transcription prompt, so `Grok (not "Grog")` steers the
  /// model away from that specific error). Returns the functionResponse payload for the model.
  /// Unlike passive learning this is user intent, so it is not gated on the logging toggle.
  func rememberTerm(_ term: String, misheardAs: String?) -> [String: Any] {
    // Drop the misheard spelling first. Leaving "Kimmi" in the glossary hands the model both
    // spellings as correct, so the new correction has no effect. Runs even when the right
    // spelling is already listed, which is where a repeated correction lands.
    var glossary = store.loadWhisperGlossary()
    var prunedWrongSpelling = false
    if let wrong = misheardAs, !wrong.isEmpty {
      let cleaned = removingSpelling(wrong, from: glossary)
      if cleaned != glossary {
        glossary = cleaned
        prunedWrongSpelling = true
        store.updateSection(.whisperGlossary, content: glossary, source: .chat)
        DebugLogger.log("GLOSSARY-LEARN: chat tool removed competing spelling \(DebugLogger.redacted(wrong))")
      }
    }

    let glossaryTokens = Set(tokenize(glossary).map(fold))
    let termTokens = tokenize(term).map(fold)
    if !termTokens.isEmpty, termTokens.allSatisfy({ glossaryTokens.contains($0) }) {
      DebugLogger.log("GLOSSARY-LEARN: chat tool — term \(DebugLogger.redacted(term)) already in glossary")
      return [
        "ok": true, "status": prunedWrongSpelling ? "cleaned_up" : "already_in_glossary",
        "term": term,
        "note": prunedWrongSpelling
          ? "The term was already listed, but the competing spelling was still in the glossary and has now been removed."
          : "Already listed — no change needed.",
      ]
    }
    // The chat tool receives the term as the model spelled it, often all lowercase. The
    // casing already used in the user's transcripts ("Bachata") is the one worth storing,
    // so the glossary does not grow a second copy that differs only by case.
    let spelled = GlossaryLearning.applyingMajorityCasing(
      to: term, keepingLinesOf: "", transcripts: recentTranscriptionResults())
    let entry = misheardAs.map { "\(spelled) (not \"\($0)\")" } ?? spelled
    // The store's budget and separator decide. This used to keep its own 2,000-character
    // cap and always join with a newline, so it could outgrow what Whisper reads.
    let result = store.mergeGlossary([entry], source: .chat).first
    switch result {
    case .added, .learned:
      DebugLogger.log("GLOSSARY-LEARN: chat tool added \(DebugLogger.redacted(entry)) to glossary")
      return [
        "ok": true, "status": "added", "glossary_entry": entry,
        "note": "Saved. All future dictations are conditioned with this term.",
      ]
    case .budgetExceeded:
      return [
        "error":
          "The glossary is already very large. Ask the user to prune it in Settings → Dictate before adding more terms."
      ]
    case .duplicate:
      return [
        "ok": true, "status": prunedWrongSpelling ? "cleaned_up" : "already_in_glossary",
        "term": term,
        "note": prunedWrongSpelling
          ? "The term was already listed, but the competing spelling was still in the glossary and has now been removed."
          : "Already listed — no change needed.",
      ]
    case .notATerm, .none:
      return ["error": "That is not a glossary term."]
    }
  }

  /// Removes a misheard spelling from the glossary text, in both shapes it can appear in: a bare
  /// line written by this learner, and a member of a comma-separated `Terms: A, B, C` list.
  /// Lines carrying a `(not "…")` annotation are left untouched — those already encode the right
  /// answer, and the wrong form inside them is filtered at prompt-build time.
  private func removingSpelling(_ wrong: String, from glossary: String) -> String {
    let target = fold(wrong.trimmingCharacters(in: .whitespaces))
    guard !target.isEmpty else { return glossary }

    let kept = glossary.components(separatedBy: .newlines).compactMap { line -> String? in
      // Annotated lines already say which spelling is wrong. The check used to be a shorter
      // regex than the one the prompt parses, so a broken annotation was protected here and
      // ignored everywhere else.
      if GlossaryDocument.carriesAnnotation(line) { return line }
      // Preserve a leading `Terms:` label so the list keeps its shape when a member is dropped.
      let label = GlossaryDocument.termsLabel(on: line)
      let body = String(line.dropFirst(label.count))

      let members = body.components(separatedBy: ",")
      let survivors = members.filter { fold($0.trimmingCharacters(in: .whitespaces)) != target }
      if survivors.count == members.count { return line }

      let rebuilt = survivors
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }
        .joined(separator: ", ")
      return rebuilt.isEmpty ? nil : label + rebuilt
    }
    return kept.joined(separator: "\n")
  }

  // MARK: - Pipeline stages

  /// Capitalized words of useful length, deduped, in order of appearance.
  private func capitalizedTokens(in text: String) -> [String] {
    var seen = Set<String>()
    return tokenize(text).filter {
      $0.count >= minTokenLength && $0.first?.isUppercase == true && seen.insert($0).inserted
    }
  }

  /// Fuzzy-matches typed candidates against recent transcript words (utility queue).
  func findMatches(
    candidates: [String], transcripts loadTranscripts: () -> [String]
  ) -> [(typed: String, transcript: String)] {
    let glossary = store.loadWhisperGlossary()
    // The merge refuses anything past `glossaryCharBudget`. Scanning past that only
    // produces terms commit cannot write.
    guard glossary.count < SystemPromptsStore.glossaryCharBudget else {
      DebugLogger.log("GLOSSARY-LEARN: skip — glossary at the store budget (\(glossary.count) chars)")
      return []
    }
    let glossaryTokens = Set(tokenize(glossary).map(fold))

    let transcripts = loadTranscripts()
    guard !transcripts.isEmpty else { return [] }
    // How many distinct transcripts contain each token, exact spelling.
    var transcriptCounts: [String: Int] = [:]
    var properTranscriptTokens: [(original: String, folded: String)] = []
    var seenProper = Set<String>()
    for result in transcripts {
      for token in Set(tokenize(result)) {
        transcriptCounts[token, default: 0] += 1
        if token.count >= minTokenLength, token.first?.isUppercase == true,
           seenProper.insert(token).inserted {
          properTranscriptTokens.append((original: token, folded: fold(token)))
        }
      }
    }

    var pairs: [(typed: String, transcript: String)] = []
    var addedFolded = Set<String>()
    var decisions: [String] = []
    for candidate in candidates {
      guard pairs.count < maxAdditionsPerMessage else { break }
      let foldedCandidate = fold(candidate)
      // Already in the glossary, or a case/diacritic variant was accepted earlier in this
      // same message ("Grok" then "GROK!!!") → nothing to learn.
      guard !glossaryTokens.contains(foldedCandidate), !addedFolded.contains(foldedCandidate) else {
        decisions.append("\(candidate):in-glossary")
        continue
      }
      // Same-sounding, differently spelled transcript words are potential machine
      // misspellings of what the user typed. Distance 0 after folding = pure
      // case/diacritic correction.
      let variants = properTranscriptTokens.filter { transcript in
        // A listed spelling is a correct term, so the typed near-miss is the typo.
        guard transcript.original != candidate,
              !glossaryTokens.contains(transcript.folded),
              transcript.folded.first == foldedCandidate.first
        else { return false }
        // Trust a 2-edit gap only for long words; short words must be a single-edit near-miss,
        // otherwise distance-2 matches bridge two genuinely different words ("Kimika"↔"Kimi",
        // "Margen"↔"Machen") and poison the glossary. Distance 0 (case/diacritic-only) still passes.
        let shorterLen = min(foldedCandidate.count, transcript.folded.count)
        let allowedDistance = shorterLen >= Self.minLengthForTwoEdits ? 2 : 1
        return Self.levenshtein(foldedCandidate, transcript.folded, limit: allowedDistance) != nil
          // Reject grammatical inflections (e.g. "Hauptanwendungsfall" vs "Hauptanwendungsfälle"):
          // the transcript word is not a misspelling but the plural/genitive of the same common
          // word, so learning it just injects a dictionary word that echoes into transcripts.
          && !Self.isInflectionalVariant(foldedCandidate, transcript.folded)
      }
      guard let best = variants.max(by: {
        transcriptCounts[$0.original, default: 0] < transcriptCounts[$1.original, default: 0]
      }) else { continue }
      // The human correction is the spelling the machine produces RARELY; the machine's
      // misspelling is the frequent one. This also rejects pasted dictation output: there
      // the "typed" word is itself the frequent transcript spelling.
      let candidateCount = transcriptCounts[candidate, default: 0]
      let variantCount = transcriptCounts[best.original, default: 0]
      if candidateCount < variantCount {
        pairs.append((typed: candidate, transcript: best.original))
        addedFolded.insert(foldedCandidate)
        decisions.append("\(candidate)←\(best.original)(\(candidateCount)vs\(variantCount))")
      } else {
        decisions.append("\(candidate):not-rarer-than-\(best.original)(\(candidateCount)vs\(variantCount))")
      }
    }
    if !decisions.isEmpty {
      DebugLogger.log("GLOSSARY-LEARN: run candidates=\(candidates.count) transcripts=\(transcripts.count) decisions=[\(decisions.joined(separator: ", "))]")
    }
    return pairs
  }

  /// Appends accepted spellings to the glossary (utility queue).
  /// History rows are marked `.glossaryLearned`, so passive learning can be told apart from
  /// what the user asked Chat to remember.
  func commit(pairs: [(typed: String, transcript: String)]) {
    let terms = pairs.map(\.typed)
    guard !terms.isEmpty else { return }
    let results = store.mergeGlossary(terms, source: .glossaryLearned)
    let added = results.reduce(0) { count, result in
      switch result {
      case .added, .learned: return count + 1
      default: return count
      }
    }
    guard added > 0 else { return }
    DebugLogger.log("GLOSSARY-LEARN: added \(added) term(s) from typed chat text")
  }

  /// Internal so the chat tool can reuse the same transcript window
  /// when they pick a majority spelling. The scan is file IO; callers are already off the UI path.
  func recentTranscriptionResults() -> [String] {
    UserContextLog.interactions(lastDays: transcriptWindowDays, mode: .transcription).compactMap(\.result)
  }

  // MARK: - Text helpers

  /// True when the system spell checker (all active languages, plus learned/Contacts
  /// vocabulary) accepts the word. Main thread only.
  static func isKnownWord(_ word: String) -> Bool {
    let checker = NSSpellChecker.shared
    checker.automaticallyIdentifiesLanguages = true
    return checker.checkSpelling(of: word, startingAt: 0).location == NSNotFound
  }

  /// True only when the word is correct in German OR English, the languages dictated here. The
  /// auto-detecting `isKnownWord` accepts "Laseg" and "Lasek" as words of some foreign language
  /// (Lasek is Polish), which made every non-word rule a no-op. Language and auto flag are set
  /// per call and restored afterwards. Main thread only.
  /// True when NSSpellChecker has both the German and the English dictionary. Without them
  /// `isKnownWordInDictationLanguages` calls every word unknown, so the non-word rewrite rules
  /// must stay off. Main thread only.
  static func dictationDictionariesAvailable() -> Bool {
    let languages = Set(NSSpellChecker.shared.availableLanguages.map { $0.lowercased() })
    func has(_ code: String) -> Bool {
      languages.contains { $0 == code || $0.hasPrefix(code + "_") || $0.hasPrefix(code + "-") }
    }
    return has("de") && has("en")
  }

  static func isKnownWordInDictationLanguages(_ word: String) -> Bool {
    let checker = NSSpellChecker.shared
    let previousAuto = checker.automaticallyIdentifiesLanguages
    let previousLanguage = checker.language()
    defer {
      checker.setLanguage(previousLanguage)
      checker.automaticallyIdentifiesLanguages = previousAuto
    }
    checker.automaticallyIdentifiesLanguages = false
    for language in ["de", "en"] {
      guard checker.setLanguage(language) else { continue }
      if checker.checkSpelling(of: word, startingAt: 0).location == NSNotFound { return true }
    }
    return false
  }

  private func tokenize(_ text: String) -> [String] {
    text.split(whereSeparator: { !$0.isLetter }).map(String.init)
  }

  /// Case- and diacritic-insensitive form used for phonetic-ish comparison
  /// ("Gödde" and "godde" fold to the same string). POSIX, via `GlossaryDocument.fold`,
  /// so a Turkish locale does not give this learner a different key than the prompt.
  private func fold(_ word: String) -> String {
    GlossaryDocument.fold(word)
  }

  /// German/English inflectional endings a longer word may add to a shorter stem
  /// (plural, genitive, feminine plural). Kept short so only genuine grammatical
  /// tails match — not arbitrary spelling differences.
  private static let inflectionalEndings: Set<String> = ["e", "n", "en", "s", "es", "er", "ern", "nen"]

  /// True when `a` and `b` (already case/diacritic-folded) are the SAME stem differing only by a
  /// trailing inflectional ending — a grammatical variant, not a machine misspelling. This is what
  /// slips a common dictionary word into the glossary: the user types the singular ("Hauptanwendungsfall")
  /// while transcripts hold the plural ("Hauptanwendungsfälle"), a levenshtein-≤2 near-miss that the
  /// spell-check guard misses because long German compounds are unknown to NSSpellChecker.
  /// Genuine name misspellings diverge INSIDE the word ("Gödde"→"Göde", "Nebius"→"Nebbius", "Groq"→"Grok")
  /// and are therefore not prefix-related, so they pass.
  /// Internal so near-miss mining applies the same inflection tail list instead of a second copy.
  static func isInflectionalVariant(_ a: String, _ b: String) -> Bool {
    guard a != b else { return false }
    let (shorter, longer) = a.count <= b.count ? (a, b) : (b, a)
    guard longer.hasPrefix(shorter) else { return false }
    return inflectionalEndings.contains(String(longer.dropFirst(shorter.count)))
  }

  /// Edit distance if it is ≤ `limit`, else nil. Internal so near-miss mining and the fast
  /// learner accept the same pairs.
  static func levenshtein(_ a: String, _ b: String, limit: Int) -> Int? {
    let aChars = Array(a), bChars = Array(b)
    guard abs(aChars.count - bChars.count) <= limit else { return nil }
    guard !aChars.isEmpty, !bChars.isEmpty else {
      let distance = max(aChars.count, bChars.count)
      return distance <= limit ? distance : nil
    }
    var previous = Array(0...bChars.count)
    var current = [Int](repeating: 0, count: bChars.count + 1)
    for i in 1...aChars.count {
      current[0] = i
      var rowMin = current[0]
      for j in 1...bChars.count {
        let cost = aChars[i - 1] == bChars[j - 1] ? 0 : 1
        current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + cost)
        rowMin = min(rowMin, current[j])
      }
      guard rowMin <= limit else { return nil }
      swap(&previous, &current)
    }
    let distance = previous[bChars.count]
    return distance <= limit ? distance : nil
  }
}

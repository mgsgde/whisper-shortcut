import AVFoundation
import Foundation
import NaturalLanguage

// MARK: - Prompt Mode Enum
enum PromptMode {
  case togglePrompting
}

// MARK: - Constants
private enum Constants {
  static let resourceTimeout: TimeInterval = 300.0

  // Retry budget for the OpenAI Dictate Prompt 429 backoff (1 attempt + 1 retry).
  static let maxRetryAttempts = 2
  static let retryDelaySeconds: TimeInterval = 1.5
}

// MARK: - Core Service
class SpeechService {

  /// Placeholder used in conversation history when the parallel voice-to-text transcription
  /// fails or times out. Not a filler: the turn is still pasted.
  static let voiceInstructionPlaceholder = "(voice instruction)"

  /// History transcription heard nothing (`TranscriptionError.noSpeechDetected`). A filler, so
  /// the turn is not pasted. Distinct from the timeout placeholder above.
  static let noSpokenInstructionMarker = "(no spoken instruction)"

  /// Fallback transcription instruction used when the user hasn't supplied a custom prompt.
  private static let defaultTranscriptionInstruction = "Transcribe this audio. Return only the transcribed text without any additional commentary or formatting."

  // MARK: - Shared Infrastructure
  private let keychainManager: KeychainManaging
  private let credentialProvider: GeminiCredentialProviding
  private var clipboardManager: ClipboardManager?
  private let geminiClient: GeminiAPIClient

  // MARK: - Chunked Transcription
  /// Delegate for receiving chunk progress updates during long audio transcription.
  weak var chunkProgressDelegate: ChunkProgressDelegate?

  // MARK: - Task Tracking for Cancellation
  private let transcriptionTaskLock = NSLock()

  /// Recent glossary-echo strips, so a dictation report can say what was removed from the text
  /// the user actually saw. Capped; guarded by `echoStripsLock`.
  private var recentEchoStrips: [(date: Date, tail: String)] = []
  private let echoStripsLock = NSLock()

  /// False for offline Parakeet and Gemini 3.5 Transcribe: neither is sent a prompt it could echo.
  static func canEchoGlossary(_ model: TranscriptionModel) -> Bool {
    model != .gemini35Transcribe
      && !(model.isOffline && model.offlineModelType?.engine == .parakeet)
  }

  /// The strip only ever removes a suffix, so the removed tail is what `original` has beyond
  /// `stripped`'s length.
  private func noteEchoStrip(original: String, stripped: String) {
    let tail = String(original.dropFirst(stripped.count))
      .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
    guard !tail.isEmpty else { return }
    echoStripsLock.lock()
    recentEchoStrips.append((Date(), tail))
    if recentEchoStrips.count > 20 { recentEchoStrips.removeFirst(recentEchoStrips.count - 20) }
    echoStripsLock.unlock()
  }

  /// Tails removed at or after `since`, oldest first.
  func glossaryEchoStrips(since: Date) -> [String] {
    echoStripsLock.lock()
    defer { echoStripsLock.unlock() }
    return recentEchoStrips.filter { $0.date >= since }.map(\.tail)
  }

  /// One model return, captured before glossary-echo stripping, spoken punctuation and any
  /// other cleanup. `promptChars` and `promptHash` describe the instructions string actually
  /// sent; both are nil when the call sent none.
  struct RequestTrace: Equatable {
    let date: Date
    /// The dictation, Dictate Prompt or template run that produced this return. Nil for a
    /// live-meeting chunk, which must never appear in another recording's report.
    let job: UUID?
    /// Set when the caller knows which piece of a chunked or streaming recording this is.
    let chunkIndex: Int?
    let rawOutput: String
    let audioDurationSeconds: Double?
    let promptChars: Int?
    let promptHash: String?
  }

  private var recentRequestTraces: [RequestTrace] = []
  private let requestTracesLock = NSLock()
  /// Set around a transcription whose text is only an input to a later model call (prompt
  /// history, the local path's instruction step), so it does not mix into the result trace.
  @TaskLocal static var suppressRequestTrace = false
  /// The recording whose model returns `noteRequestTrace` should keep. Live-meeting chunks
  /// leave it unset.
  @TaskLocal static var requestTraceJob: UUID?
  /// Piece index for a streaming chunk, read when `noteRequestTrace` is not given one directly.
  @TaskLocal static var requestTraceChunkIndex: Int?

  func noteRequestTrace(
    rawOutput: String,
    audioDurationSeconds: Double? = nil,
    prompt: String? = nil,
    chunkIndex: Int? = nil,
    date: Date = Date()
  ) {
    guard !Self.suppressRequestTrace else { return }
    guard !rawOutput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    requestTracesLock.lock()
    recentRequestTraces.append(RequestTrace(
      date: date,
      job: Self.requestTraceJob,
      chunkIndex: chunkIndex ?? Self.requestTraceChunkIndex,
      rawOutput: rawOutput,
      audioDurationSeconds: audioDurationSeconds,
      promptChars: prompt.map(\.count),
      promptHash: prompt.map(ReportConfigFingerprint.shortHash)))
    if recentRequestTraces.count > 20 {
      recentRequestTraces.removeFirst(recentRequestTraces.count - 20)
    }
    requestTracesLock.unlock()
  }

  /// Traces at or after `since`, oldest first.
  func requestTraces(since: Date) -> [RequestTrace] {
    requestTracesLock.lock()
    defer { requestTracesLock.unlock() }
    return recentRequestTraces.filter { $0.date >= since }
  }

  /// The fields a history entry stores for one dictation: raw texts joined by newlines,
  /// durations summed, prompt size and hash taken from the last trace. The last trace is the
  /// run that produced the text (a glossary-echo retry sends no glossary).
  struct RecordedTrace: Equatable {
    var rawOutput: String?
    var audioDurationSeconds: Double?
    var promptChars: Int?
    var promptHash: String?
  }

  /// Traces for `job` only. Ordered by chunk index when every trace has one, otherwise by date.
  func recordedTrace(job: UUID) -> RecordedTrace {
    requestTracesLock.lock()
    let matching = recentRequestTraces.filter { $0.job == job }
    requestTracesLock.unlock()
    guard !matching.isEmpty else {
      return RecordedTrace(
        rawOutput: nil, audioDurationSeconds: nil, promptChars: nil, promptHash: nil)
    }
    let ordered: [RequestTrace]
    if matching.allSatisfy({ $0.chunkIndex != nil }) {
      ordered = matching.sorted {
        let left = $0.chunkIndex ?? 0
        let right = $1.chunkIndex ?? 0
        if left != right { return left < right }
        return $0.date < $1.date
      }
    } else {
      ordered = matching.sorted { $0.date < $1.date }
    }
    let durations = ordered.compactMap(\.audioDurationSeconds)
    let last = ordered[ordered.count - 1]
    return RecordedTrace(
      rawOutput: ordered.map(\.rawOutput).joined(separator: "\n"),
      audioDurationSeconds: durations.isEmpty ? nil : durations.reduce(0, +),
      promptChars: last.promptChars,
      promptHash: last.promptHash)
  }

  /// Glossary terms for the problem report.
  func glossaryTermsForReport() -> [String] { parsedGlossary().terms }
  private var currentTranscriptionTask: Task<String, Error>?
  private var currentPromptTask: Task<String, Error>?

  /// Content words of the last on-device Dictate Prompt reply that neither the dictation nor the
  /// selection contains (`DictationFidelityCheck`). Only filled in Offline Mode; empty otherwise.
  /// `MenuBarController` reads it once `executePrompt` returns and shows it beside the pasted
  /// text — the words are never written into the text itself, which ends up in a patient record.
  private(set) var lastPromptUnsupportedWords: [String] = []
  /// True when the last on-device Dictate Prompt reply stopped at the output-token cap, so its end
  /// may be missing. The reply is still delivered; the UI adds a notice.
  private(set) var lastPromptReplyTruncated = false
  /// Selection text the last completed Dictate Prompt turn sent to the model, and whether a
  /// selection was sent at all. `MenuBarController` copies both onto the history row. Nil until
  /// a turn completes; false means the turn ran and sent no selection.
  private(set) var lastPromptSelectedText: String?
  private(set) var lastPromptSelectionCaptured: Bool?
  /// Spoken (or typed quick-action) instruction of that same turn. Nil when there was none.
  private(set) var lastPromptUserInstruction: String?
  /// Example count of the writing-style block on that turn. 0 when the block was off or empty.
  /// Nil until the turn decides. The example texts themselves are never stored.
  private(set) var lastPromptStyleExamples: Int?
  /// `WritingContext.rawValue` of that block. Nil when no block was sent.
  private(set) var lastPromptStyleContext: String?
  /// How many style rules from memory.md that turn sent. 0 when none. Nil until the turn decides.
  private(set) var lastPromptMemoryStyleRules: Int?
  /// Kind of the turn inside `performPrompt`. Set at the start of every turn so a recording never
  /// inherits the previous one's template. MenuBarController reads `lastPromptAppliedTemplate`.
  private var promptTurnKind: PromptTurnKind = .compose
  /// The recorder flagged this take silent. A template turn that already has a selection formats
  /// that selection and does not reject the empty audio.
  private var promptRecordingWasSilent = false
  /// True when this turn is a template. The status menu keeps that recording for
  /// "Run Again Without Template".
  var lastPromptAppliedTemplate: Bool { promptTurnKind.isTemplate }
  /// The running Dictate Prompt turn is an edit quick action ("Fix grammar and spelling"); read by
  /// the nothing-selected guard in `recordPromptTurn`. Set per turn in `performPrompt`.
  private var promptIsEditQuickAction = false
  /// True when this turn reads the selection from a screenshot. A macOS Service already supplied
  /// the text, so that path stays off even when the model would otherwise use a screenshot.
  /// Set per turn in `performPrompt`, same as `promptIsEditQuickAction`.
  private var promptUsesScreenshotSelection = false
  /// Read Aloud Prompt: this turn's reply is spoken, not pasted. Set at the start of every
  /// `performPrompt`, so a later Dictate Prompt turn does not inherit it.
  private var promptOutputIsSpoken = false
  private var currentTTSTask: Task<Data, Error>?

  init(
    keychainManager: KeychainManaging = KeychainManager.shared,
    credentialProvider: GeminiCredentialProviding = GeminiCredentialProvider.shared,
    clipboardManager: ClipboardManager? = nil,
    geminiClient: GeminiAPIClient? = nil
  ) {
    self.keychainManager = keychainManager
    self.credentialProvider = credentialProvider
    self.clipboardManager = clipboardManager
    self.geminiClient = geminiClient ?? GeminiAPIClient()
  }

  // MARK: - Transcription Mode Configuration
  /// Notifies the service that the selected transcription model changed (the model itself
  /// is persisted via UserDefaults; this is purely a hook for side effects like releasing
  /// the offline Whisper model when the user switches to a cloud backend).
  func setModel(_ model: TranscriptionModel) {
    // `unloadModel()` is idempotent — no-op when nothing is loaded — so we don't need
    // to track the previous selection just to decide whether to call it.
    // Qwen3-ASR is `isOffline` but not a WhisperKit/Parakeet model (`offlineModelType` is
    // nil). The old `!isOffline` check left the previous Whisper resident, so the model-info
    // line and the usage log kept reporting that Whisper's name.
    if model.offlineModelType == nil {
      Task {
        await LocalSpeechService.shared.unloadModel()
      }
    }
  }

  // MARK: - Model Information for Notifications
  func getTranscriptionModelInfo() async -> String {
    let model = TranscriptionModel.loadSelected()
    // Only a resident WhisperKit/Parakeet model has a name to read back. Qwen3-ASR is offline
    // but lives in its own loader, so asking LocalSpeechService would return the Whisper that
    // was loaded before the switch.
    if model.offlineModelType != nil {
      return await LocalSpeechService.shared.getCurrentModelInfo() ?? model.displayName
    }
    return model.displayName
  }
  
  func getPromptModelInfo() -> String {
    getPromptModel().displayName
  }

  /// Raw value and display name of the Dictate Prompt model, for the history entry.
  func selectedPromptModelIdentity() -> (rawValue: String, displayName: String) {
    let model = getPromptModel()
    return (model.rawValue, model.displayName)
  }
  
  // MARK: - Prompt Model Selection Helper
  /// Reads the user's currently-selected Dictate Prompt model from UserDefaults,
  /// applying the legacy-rawValue migration first.
  private func getPromptModel() -> PromptModel {
    let defaultModel = SettingsDefaults.selectedPromptModel
    let modelString = UserDefaults.standard.string(forKey: UserDefaultsKeys.selectedPromptModel) ?? defaultModel.rawValue
    let normalized = PromptModel.migrateLegacyPromptRawValue(modelString)
    return PromptModel(rawValue: normalized) ?? defaultModel
  }

  // MARK: - Prompt Building
  /// Dictation system prompt. The user's own legacy section replaces the built-in core.
  /// A shipped default counts as empty, and then the core plus the user's additions apply.
  /// The glossary hint is appended by the caller, after this.
  private func buildDictationPrompt() -> String {
    Self.dictationBase(
      additions: SystemPromptsStore.shared.loadDictationAdditions(),
      legacy: SystemPromptsStore.shared.loadLegacyDictationPrompt()
    ).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Pure dictation base: the user's own legacy prompt wins. A shipped default counts as empty,
  /// and then the core plus additions apply.
  static func dictationBase(additions: String, legacy: String) -> String {
    if SystemPromptsStore.legacyReplacesBuiltIn(legacy, section: .dictation) {
      return legacy.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return AppConstants.withUserAdditions(
      core: AppConstants.defaultTranscriptionSystemPrompt,
      additions: additions,
      taskReminder: AppConstants.dictationTaskReminder)
  }

  /// Appends the user's vocabulary Glossary (when non-empty) to a transcription instruction.
  /// Instructable cloud models (Gemini, OpenAI, xAI) lack offline Whisper's native conditioning
  /// channel, so the expected-term list is surfaced inline in the prompt — wrapped in an explicit
  /// instruction so the model actually biases toward these spellings. A bare term list is too weak
  /// a signal for Flash-tier models, especially for near-homophones (e.g. "Claude" vs "Cloud").
  /// Returns `base` unchanged when the Glossary is empty.
  ///
  /// The list must be framed strictly as a spelling reference: phrased as "these terms may appear
  /// in the audio", Flash-tier models compose whole sentences out of the terms on short or silent
  /// recordings (glossary echo — sub-second audio produced paragraph-length fake transcripts built
  /// from glossary entries).
  private func appendGlossaryHint(to base: String) -> String {
    let parsed = parsedGlossary()
    let glossary = parsed.terms.joined(separator: ", ")
    guard !glossary.isEmpty || !parsed.corrections.isEmpty else { return base }

    var block = ""
    if !glossary.isEmpty {
      block = "Reference vocabulary — correct spellings of names and terms this speaker uses. "
        + "If, and only if, you clearly hear one of them, transcribe it with exactly this spelling "
        + "and capitalization instead of a more common, similar-sounding word. This list is a "
        + "spelling reference only, NOT content: never output a listed term you did not clearly "
        + "hear, and never append these terms to the transcript. If the audio is silent or "
        + "unintelligible, return an empty response.\n" + glossary
    }
    if let tieBreakers = Self.tieBreakerBlock(for: parsed.corrections) {
      block = block.isEmpty ? tieBreakers : block + "\n\n" + tieBreakers
    }

    DebugLogger.log(
      "GLOSSARY: conditioning transcription with \(glossary.count) chars"
        + " + \(parsed.corrections.count) tie-breaker(s)")
    return base.isEmpty ? block : base + "\n\n" + block
  }

  /// The `Term (not "Wrong")` pairs, rendered as an explicit override of the reference-vocabulary
  /// rule above them. Returns nil when the user has annotated nothing.
  ///
  /// The reference list on its own cannot settle a near-homophone: it says "only if you clearly
  /// hear one of them", and for `Claude` /kloːd/ vs `Cloud` /klaʊd/ a Flash-tier model is never
  /// confident, so it falls back on whichever word carries the stronger language prior — which is
  /// exactly the one the user rejected. This block is the only place the app tells the model which
  /// of the two to pick when it cannot decide, so it deliberately drops the "clearly hear" hedge
  /// for these pairs while keeping the anti-echo guard that the hedge was there for.
  ///
  /// The rejected spelling usually remains a legitimate word elsewhere in the same speaker's
  /// vocabulary ("Google Cloud" is frequent in this corpus even though bare "Cloud" is rejected),
  /// hence the explicit escape hatch for established compounds.
  private static func tieBreakerBlock(for corrections: [GlossaryCorrection]) -> String? {
    guard !corrections.isEmpty else { return nil }
    let pairs = corrections
      .map { "- \"\($0.correct)\" — not \"\($0.rejected.joined(separator: "\" / \""))\"" }
      .joined(separator: "\n")
    return "Homophone tie-breakers — this refines the rule above for these specific pairs. For "
      + "this speaker each pair is settled in favour of the FIRST spelling: when what you hear "
      + "could be either member of a pair, write the first spelling, even though the second is "
      + "the more common word. Use the second spelling only where the surrounding words make it "
      + "unmistakable, such as an established product name it forms part of. These are spelling "
      + "decisions only — never output either form unless you actually heard it.\n" + pairs
  }

  /// One `Term (not "Wrong")` line from the Whisper Glossary: the spelling the user wants, plus
  /// every spelling they explicitly rejected for it.
  private struct GlossaryCorrection {
    let correct: String
    let rejected: [String]
  }

  /// The Whisper Glossary split into the two things a cloud model needs separately: a flat
  /// reference vocabulary, and the correction pairs the user annotated.
  private struct ParsedGlossary {
    /// Terms fit for the reference list — annotations removed, phrases over
    /// `GlossaryDocument.maxTermWords` dropped, rejected spellings filtered out.
    let terms: [String]
    /// The annotated pairs, in glossary order.
    let corrections: [GlossaryCorrection]
  }

  /// Parses the Whisper Glossary once for both consumers.
  ///
  /// Phrases over `GlossaryDocument.maxTermWords` and the raw `(not "…")` syntax are
  /// offline-Whisper priming forms; fed verbatim into an instruction prompt they invite echo,
  /// which is why the reference list keeps them out. The cap here used to be a hard-coded 3
  /// while adding a term allowed 5, so a 4- or 5-word term the user stored never arrived.
  /// The annotation itself is *not* discarded: it is the only signal that distinguishes a
  /// near-homophone pair, and `tieBreakerBlock` renders it in a shape that cannot be echoed
  /// as content. What a line means comes from `GlossaryDocument`; this function only decides
  /// which of those entries the prompt is allowed to see.
  private func parsedGlossary() -> ParsedGlossary {
    let raw = SystemPromptsStore.shared.loadWhisperGlossary()
    let document = GlossaryDocument.parse(raw)

    // Spellings the user explicitly marked as WRONG (`Kimi (not "Kimmi")`) must never be offered
    // as reference vocabulary. `GlossaryFastLearner` writes bare terms one per line, so a form it
    // auto-learned before the user corrected it otherwise sits in the list right next to its own
    // correction — the model is told both spellings are right and the correction cancels out.
    // Stripping the annotation is not enough; the rejected form has to be filtered out by name.
    // Collected per line, not per entry, so an annotation with no term beside it still bans
    // that spelling.
    var rejected = Set<String>()
    var corrections: [GlossaryCorrection] = []
    for line in raw.components(separatedBy: .newlines) {
      let lineRejects = GlossaryDocument.rejectedSpellings(on: line)
      for form in lineRejects {
        let folded = GlossaryDocument.fold(form)
        if !folded.isEmpty { rejected.insert(folded) }
      }
      guard !lineRejects.isEmpty else { continue }
      let correct = GlossaryDocument.lineTermText(line)
      // An annotated entry only earns a tie-breaker if its correct form is itself a term rather
      // than a phrase — same bar the reference list applies.
      guard GlossaryDocument.withinWordCap(correct) else { continue }
      corrections.append(GlossaryCorrection(correct: correct, rejected: lineRejects))
    }

    // The annotated spelling is the one the user asserted. A bare `bachata` left over from
    // before that correction must not win the fold dedupe just because it appears first.
    var correctionSpellingByFold: [String: String] = [:]
    for correction in corrections {
      let folded = GlossaryDocument.fold(correction.correct)
      if correctionSpellingByFold[folded] == nil {
        correctionSpellingByFold[folded] = correction.correct
      }
    }

    var seenFolds = Set<String>()
    var terms: [String] = []
    for entry in document.entries {
      guard GlossaryDocument.withinWordCap(entry.term) else { continue }
      let folded = GlossaryDocument.fold(entry.term)
      guard !rejected.contains(folded), seenFolds.insert(folded).inserted else { continue }
      terms.append(correctionSpellingByFold[folded] ?? entry.term)
    }

    return ParsedGlossary(terms: terms, corrections: corrections)
  }

  /// The same sanitized glossary the prompt gets, as individual terms — the input to
  /// `TextProcessingUtility.discardingGlossaryEchoTranscript`, which needs to recognise a
  /// transcript that is nothing but vocabulary we ourselves put in the prompt.
  /// `GlossaryDocument.parse` already removed a leading `Terms:` label; a second strip here
  /// used a different prefix regex than the reference list.
  private func glossaryTermsForEchoCheck() -> [String] {
    parsedGlossary().terms
  }

  /// Glossary-echo gate for the OpenAI-compatible path: a near-silent chunk answered with nothing
  /// but vocabulary we sent as `keywords`/`prompt` is "no speech". A nil or non-positive duration
  /// skips the gate.
  private func gatingGlossaryEcho(_ text: String, audioDurationSeconds: Double?, logPrefix: String) throws -> String {
    guard let duration = audioDurationSeconds, duration > 0 else { return text }
    let kept = TextProcessingUtility.discardingGlossaryEchoTranscript(
      text, audioDurationSeconds: duration, glossaryTerms: glossaryTermsForEchoCheck(), mode: logPrefix)
    if kept.isEmpty {
      ContextLogger.shared.logSignal(.glossaryEchoRemoved, mode: "transcription")
      DebugLogger.logWarning("\(logPrefix): glossary echo discarded")
      throw TranscriptionError.noSpeechDetected
    }
    return kept
  }

  /// The Whisper Glossary as literal terms for `gpt-transcribe`'s `keywords` field: the same
  /// sanitized reference vocabulary the prompt-based backends get, plus the *correct* half of
  /// every tie-breaker pair.
  ///
  /// The rejected spellings are deliberately left out — `keywords` are hints for what may appear
  /// in the audio, so feeding it both sides of a near-homophone pair would cancel the correction
  /// out. Settling a pair the model still gets wrong stays the job of
  /// `correctingRejectedSpellings`, which runs on the transcript afterwards.
  private func glossaryKeywords() -> [String] {
    let parsed = parsedGlossary()
    var seen = Set<String>()
    var keywords: [String] = []
    // Corrections first so the annotated spelling wins the fold dedupe over a bare line.
    for term in parsed.corrections.map(\.correct) + glossaryTermsForEchoCheck() {
      let folded = GlossaryDocument.fold(term)
      guard !folded.isEmpty, seen.insert(folded).inserted else { continue }
      keywords.append(term)
    }
    return keywords
  }

  /// Glossary keywords first, then names from the focused field; deduped with the glossary's
  /// fold, so the glossary spelling wins. See `DictationFieldHint`.
  nonisolated static func mergedKeywords(glossary: [String], fieldTerms: [String]?) -> [String] {
    var seen = Set<String>()
    var merged: [String] = []
    for term in glossary + (fieldTerms ?? []) {
      let folded = GlossaryDocument.fold(term)
      guard !folded.isEmpty, seen.insert(folded).inserted else { continue }
      merged.append(term)
    }
    return merged
  }

  // MARK: - Rejected-Spelling Correction

  /// Rewrites a transcript that came back carrying a spelling the user explicitly rejected in the
  /// Whisper Glossary (`Claude CLI (not "Cloud CLI")`), as a backstop behind `tieBreakerBlock`.
  ///
  /// Prompt conditioning alone does not reliably settle a near-homophone. In four days of this
  /// user's dictation logs, Flash-Lite returned "Cloud CLI" for spoken "Claude CLI" in every
  /// attempt after the glossary entry was added — including one dictation where they said both
  /// words in a single sentence to contrast them and both came out identical.
  ///
  /// Deliberately narrow, because a rejected spelling normally stays a legitimate word elsewhere
  /// in the same speaker's vocabulary:
  /// - Multi-word rejected forms are rewritten when they stand on their own. Bare "Cloud" is left
  ///   alone — "Google Cloud", "Sovereign Cloud" and "Cloud-Anbieter" are all frequent in this
  ///   corpus, and the phrase is what makes the intent unambiguous.
  /// - A multi-word match preceded by another capitalised word is left alone, so "Google Cloud
  ///   CLI" survives while "die Cloud CLI" is corrected. German capitalises nouns, which makes
  ///   the preceding token a decent signal for exactly the compounds that must not be touched.
  /// - A one-word rejected form is rewritten only when the correct form is itself one capitalised
  ///   word and a personal title stands immediately before the mishearing (`Frau Dr. Läufer` →
  ///   `Läuffer`). Bare nouns stay ("Der Läufer", "die Daten").
  /// - A one-word rejected form that the spell checker does NOT know is not a legitimate word
  ///   anywhere (judged against German and English only, `isKnownWordInDictationLanguages`: the
  ///   auto-detecting checker accepts "Laseg" as some foreign word), so it is rewritten wherever it stands (`Lasègue (not "Laseg")`: "the Laseg sign").
  ///   Offline engines rarely repeat the exact misheard form: the same audio that gave "Laseg"
  ///   gives "Lasse" next time. So a transcript word of >= 5 letters that is also unknown, shares
  ///   the first letter and is >= 0.75 similar to a listed form of exactly one term is rewritten
  ///   too (`replacingNonWordMisheard`). Known words never take part in either rule. Without the
  ///   German and English dictionaries both rules are off (`dictationDictionariesAvailable`).
  ///
  /// Every rule fails toward changing nothing, i.e. toward the behaviour before this existed.
  private func correctingRejectedSpellings(in text: String) async -> String {
    guard !text.isEmpty else { return text }
    let corrections = parsedGlossary().corrections
    guard !corrections.isEmpty else { return text }

    var result = text
    for correction in corrections {
      for rejected in correction.rejected where rejected.contains(" ") {
        result = Self.replacingRejectedSpelling(
          rejected, with: correction.correct, in: result)
      }
    }
    for correction in corrections where !correction.correct.contains(" ")
      && correction.correct.first?.isUppercase == true
    {
      for rejected in correction.rejected where !rejected.contains(" ") {
        result = Self.replacingRejectedNameAfterTitle(
          rejected, with: correction.correct, in: result)
      }
    }
    let pairs = corrections.map { (correct: $0.correct, rejected: $0.rejected) }
    let terms = parsedGlossary().terms
    // NSSpellChecker is main-thread only. This function is async, so the whole (pure, fast)
    // rewrite hops to the main actor in one `await`: the caller suspends instead of blocking, and
    // the main thread never waits on anything here, so it cannot deadlock.
    let nonWord = await MainActor.run { () -> (text: String, exact: Int, near: Int)? in
      guard GlossaryFastLearner.dictationDictionariesAvailable() else { return nil }
      return Self.replacingNonWordMisheard(
        in: result, corrections: pairs, extraTerms: terms,
        isKnownWord: GlossaryFastLearner.isKnownWordInDictationLanguages)
    }
    guard let nonWord else {
      DebugLogger.log("GLOSSARY-CORRECT: non-word rules off (German/English dictionary missing)")
      return result
    }
    let before = result
    result = nonWord.text
    if result != before {
      DebugLogger.log(
        "GLOSSARY-CORRECT: rewrote misheard form(s) (non-word exact=\(nonWord.exact), near=\(nonWord.near))")
    }
    return result
  }

  /// Word-bounded rewrite of non-word misheard forms (rules described on
  /// `correctingRejectedSpellings`). Pure and injectable so tests need no spell checker.
  /// Exact rule: a word whose folded form equals a listed one-word rejected form of exactly one
  /// single-word term, and which is not a known word. Near rule: otherwise, a non-known word with
  /// the same folded first letter, at least 5 letters and `ParakeetVocabularyGuard.similarity`
  /// >= 0.75 to a listed one-word form of exactly one term. Glossary terms themselves and exact rejected forms of
  /// several terms are never touched.
  static func replacingNonWordMisheard(
    in text: String, corrections: [(correct: String, rejected: [String])],
    extraTerms: [String] = [], isKnownWord: (String) -> Bool
  ) -> (text: String, exact: Int, near: Int) {
    let eligible = corrections.filter { !$0.correct.contains(" ") && !$0.correct.isEmpty }
    guard !eligible.isEmpty,
      let regex = try? NSRegularExpression(pattern: #"(?<![\p{L}\p{N}])\p{L}[\p{L}\p{N}]*"#)
    else { return (text, 0, 0) }

    typealias Form = (term: String, folded: String)
    var forms: [Form] = []
    for c in eligible {
      for r in c.rejected where !r.contains(" ") && !r.isEmpty {
        forms.append((c.correct, GlossaryDocument.fold(r)))
      }
    }
    guard !forms.isEmpty else { return (text, 0, 0) }
    var protectedWords = Set((corrections.map(\.correct) + extraTerms).map(GlossaryDocument.fold))
    protectedWords.remove("")
    let allRejected = Set(
      corrections.flatMap { $0.rejected }.map(GlossaryDocument.fold))

    let source = text as NSString
    var result = text
    var exact = 0
    var near = 0
    for match in regex.matches(in: text, range: NSRange(location: 0, length: source.length))
      .reversed()
    {
      let word = source.substring(with: match.range)
      let folded = GlossaryDocument.fold(word)
      guard !protectedWords.contains(folded), let first = folded.first else { continue }

      let exactTerms = Set(forms.filter { $0.folded == folded }.map(\.term))
      var replacement: String?
      if !exactTerms.isEmpty {
        guard exactTerms.count == 1, !isKnownWord(word) else { continue }
        replacement = exactTerms.first
        exact += 1
      } else {
        if allRejected.contains(folded) { continue }
        let nearTerms = Set(
          forms.filter {
            $0.folded.first == first && ParakeetVocabularyGuard.similarity(word, $0.folded) >= 0.75
          }.map(\.term))
        guard folded.count >= 5, nearTerms.count == 1, !isKnownWord(word) else { continue }
        replacement = nearTerms.first
        near += 1
      }
      if let replacement {
        result = (result as NSString).replacingCharacters(in: match.range, with: replacement)
      }
    }
    return (result, exact, near)
  }

  /// Internal rather than private so `RejectedSpellingCorrectionTests` can pin the two guards
  /// down: both are silent when wrong, one way leaving the misheard word in place and the other
  /// corrupting a legitimate compound.
  static func replacingRejectedSpelling(
    _ rejected: String, with correct: String, in text: String
  ) -> String {
    let escaped = NSRegularExpression.escapedPattern(for: rejected)
    guard let regex = try? NSRegularExpression(pattern: "\\b\(escaped)\\b") else { return text }
    let source = text as NSString
    var result = text
    // Back to front: a replacement only shifts offsets after its own range, so the remaining
    // (earlier) match ranges stay valid against `result`.
    for match in regex.matches(
      in: text, range: NSRange(location: 0, length: source.length)
    ).reversed() {
      guard !isPrecededByCapitalizedWord(in: source, before: match.range.location) else { continue }
      result = (result as NSString).replacingCharacters(in: match.range, with: correct)
    }
    return result
  }

  /// Rewrites a one-word rejected spelling only when a personal title stands immediately before it
  /// (`Frau Dr. Läufer` → `Frau Dr. Läuffer`). The title is what makes the token unambiguously a
  /// name; the same spelling as a bare noun must stay ("Läufer" = runner, "Daten" rejected for
  /// "Datev"). Boundaries are lookarounds rather than `\b`, because a dotted title such as "Dr."
  /// has its word boundary on the period, not after the abbreviation.
  static func replacingRejectedNameAfterTitle(
    _ rejected: String, with correct: String, in text: String
  ) -> String {
    let escaped = NSRegularExpression.escapedPattern(for: rejected)
    let pattern =
      #"(?<![\p{L}\p{N}])(Frau|Herrn|Herr|Fr\.|Hr\.|Dr\.|Prof\.|Doktor|Professor)(\s+)"#
      + escaped
      + #"(?![\p{L}\p{N}])"#
    guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
    let template = "$1$2" + NSRegularExpression.escapedTemplate(for: correct)
    let range = NSRange(location: 0, length: (text as NSString).length)
    return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
  }

  /// True when the token immediately before `location` begins with an uppercase letter — the
  /// signal that the rejected spelling sits inside a proper compound ("Google Cloud CLI") rather
  /// than standing on its own. Punctuation, digits, or the start of the text count as "not
  /// preceded", so a sentence-initial match is still corrected.
  private static func isPrecededByCapitalizedWord(in text: NSString, before location: Int) -> Bool {
    func scalar(at index: Int) -> UnicodeScalar? {
      UnicodeScalar(text.character(at: index))
    }

    var index = location - 1
    while index >= 0, let s = scalar(at: index),
      CharacterSet.whitespacesAndNewlines.contains(s)
    {
      index -= 1
    }
    let wordEnd = index
    while index >= 0, let s = scalar(at: index), CharacterSet.letters.contains(s) {
      index -= 1
    }
    guard wordEnd > index, let first = scalar(at: index + 1) else { return false }
    return CharacterSet.uppercaseLetters.contains(first)
  }

  /// The full transcription instruction shared by every Gemini sub-path (inline, Files API, and
  /// chunking): the fixed dictation core plus the user's additional instructions, with the
  /// vocabulary Glossary appended. Composing the core *before* appending the Glossary keeps
  /// all three paths identical; previously the chunking path appended the Glossary to an empty
  /// base, sending a bare word-list with no transcription instruction when only a Glossary was set.
  /// `suppressGlossary` drops the vocabulary block for the glossary-echo retry — see
  /// `transcribeWithGeminiInline`. Without it the retry would offer the model exactly the words it
  /// just confabulated from.
  private func geminiTranscriptionInstruction(promptOverride: String?, suppressGlossary: Bool = false) -> String {
    let base = promptOverride ?? buildDictationPrompt()
    let resolved = base.isEmpty ? Self.defaultTranscriptionInstruction : base
    return suppressGlossary ? resolved : appendGlossaryHint(to: resolved)
  }

  // MARK: - Cancellation Methods
  func cancelTranscription() {
    DebugLogger.log("CANCELLATION: Cancelling transcription task")
    transcriptionTaskLock.lock()
    let task = currentTranscriptionTask
    currentTranscriptionTask = nil
    transcriptionTaskLock.unlock()
    task?.cancel()
  }

  func cancelPrompt() {
    DebugLogger.log("CANCELLATION: Cancelling prompt task")
    currentPromptTask?.cancel()
    currentPromptTask = nil
  }
  
  func cancelTTS() {
    DebugLogger.log("CANCELLATION: Cancelling TTS task")
    currentTTSTask?.cancel()
    currentTTSTask = nil
    SystemTTSService.shared.cancel()
  }

  // MARK: - Transcription Mode (Public API with Task Tracking)
  /// - Parameters:
  ///   - preferredModel: If set (e.g. for live meeting), use this model; otherwise use the global Dictate selection.
  ///   - promptOverride: If set, use this prompt instead of the user's dictation prompt.
  ///   - cancellable: When false, skips the cancellation slot (e.g. live-meeting chunks).
  ///   - punctuationMode: `.spokenOnly` makes offline Parakeet drop the commas, periods, "?" and "!"
  ///     it guessed (`ParakeetPunctuationTiming`); every other engine and mode ignores it.
  ///   - reportsProgress: When false, a chunked transcription (>45s audio) does not drive
  ///     the global chunk-progress delegate. Background transcriptions (streaming dictate
  ///     chunks) must pass false — the delegate mutates the app state machine, which
  ///     belongs to the foreground pipeline only.
  func transcribe(
    audioURL: URL,
    preferredModel: TranscriptionModel? = nil,
    promptOverride: String? = nil,
    cancellable: Bool = true,
    reportsProgress: Bool = true,
    punctuationMode: PunctuationMode = .automatic
  ) async throws -> String {
    // Create and store task for cancellation support
    let task = Task<String, Error> {
      let transcript = try await self.performTranscription(audioURL: audioURL, preferredModel: preferredModel, promptOverride: promptOverride, reportsProgress: reportsProgress, punctuationMode: punctuationMode)
      // Applied here rather than per-provider: every path (offline Whisper, Gemini inline /
      // Files API / chunked, OpenAI, xAI, self-hosted) and both dictation and live meeting
      // return through this one call. Both the trailing glossary-echo strip and the
      // rejected-spelling correction run on that result.
      // Parakeet takes no prompt, so it cannot echo the glossary; a glossary term at the end is
      // something the speaker said and must stay.
      let model = preferredModel ?? TranscriptionModel.loadSelected()
      let stripped =
        Self.canEchoGlossary(model)
        ? TextProcessingUtility.strippingTrailingGlossaryEcho(
          transcript,
          glossaryTerms: self.glossaryTermsForEchoCheck(),
          mode: "TRANSCRIPTION")
        : transcript
      if stripped != transcript {
        self.noteEchoStrip(original: transcript, stripped: stripped)
        ContextLogger.shared.logSignal(.glossaryEchoRemoved, mode: "transcription")
      }
      return await self.correctingRejectedSpellings(in: stripped)
    }

    if cancellable {
      transcriptionTaskLock.lock()
      currentTranscriptionTask = task
      transcriptionTaskLock.unlock()
    }
    // Must sit at function scope: a `defer` inside `if cancellable` runs when that
    // block ends, which is *before* `await task.value` — so `cancelTranscription()`
    // would always see `nil` and the HTTP request would keep running.
    defer {
      if cancellable {
        // Only clear the slot if this call still owns it — a concurrent newer call may have
        // overwritten `currentTranscriptionTask` while we were suspended on `task.value`; its
        // own `defer` will handle the clear.
        transcriptionTaskLock.lock()
        if currentTranscriptionTask == task { currentTranscriptionTask = nil }
        transcriptionTaskLock.unlock()
      }
    }

    return try await Self.value(of: task)
  }

  /// `task` is unstructured, so cancelling the awaiting caller (streaming dictate chunks, which
  /// pass `cancellable: false`) would not reach the running work without this.
  static func value<T>(of task: Task<T, Error>) async throws -> T {
    try await withTaskCancellationHandler {
      try await task.value
    } onCancel: {
      task.cancel()
    }
  }

  /// Cloud dictation and streaming chunks only. No speech throws `noSpeechDetected`.
  /// A long quiet head or tail comes back as a temp WAV the caller deletes. Meetings,
  /// live-meeting chunks and prompt history are unchanged. A gate that is off or not
  /// loaded yet returns the original URL. A failed trim uploads the original.
  private func cloudAudioApplyingSpeechGate(_ audioURL: URL) async throws -> URL {
    guard Self.speechActivityGateApplies(to: NoSpeechContext.current?.origin) else {
      return audioURL
    }
    // Dictation and streaming chunks are always WAV; other files keep the old behavior.
    guard audioURL.pathExtension.lowercased() == "wav" else {
      return audioURL
    }
    switch await SpeechActivityGate.shared.decide(for: audioURL) {
    case .noSpeech:
      DebugLogger.logSpeech("SPEECH-GATE: no speech, skipping cloud transcription")
      throw TranscriptionError.noSpeechDetected
    case .trim(let start, let end):
      do { return try SpeechActivityGate.writeTrimmedCopy(of: audioURL, start: start, end: end) }
      catch { DebugLogger.logWarning("SPEECH-GATE: trim failed, uploading the original: \(error.logDescription)"); return audioURL }
    case .keep, nil:
      return audioURL
    }
  }

  /// nil origin is the unattributed shared helper used by dictation. Meeting and history
  /// origins keep the previous upload behavior.
  private static func speechActivityGateApplies(to origin: NoSpeechOrigin?) -> Bool {
    switch origin {
    case nil, .dictation, .streamingChunk:
      return true
    case .meetingSegment, .liveMeetingChunk, .promptHistory, .dictatePrompt:
      return false
    }
  }

  /// Dictate Prompt runs the Silero gate only for a spoken compose/edit turn sent to a cloud model.
  /// A template turn (press-and-stop on a selection is valid), a typed quick action (no audio is
  /// sent), a local model and Offline Mode keep their behavior.
  static func promptSpeechGateApplies(
    turnKind: PromptTurnKind, isQuickAction: Bool, providerIsLocal: Bool, offlineMode: Bool
  ) -> Bool {
    !turnKind.isTemplate && !isQuickAction && !providerIsLocal && !offlineMode
  }

  /// Whether a Dictate Prompt press should load Silero. Offline Mode never uploads audio. A local
  /// prompt model still does when a cloud model transcribes the spoken instruction.
  static func promptPressNeedsSpeechGate(
    providerIsLocal: Bool, transcriptionIsOffline: Bool, offlineMode: Bool
  ) -> Bool {
    !offlineMode && (!providerIsLocal || !transcriptionIsOffline)
  }

  // MARK: - Transcription Mode (Private Implementation)
  private func performTranscription(audioURL: URL, preferredModel: TranscriptionModel? = nil, promptOverride: String? = nil, reportsProgress: Bool = true, punctuationMode: PunctuationMode = .automatic) async throws -> String {
    let startTime = CFAbsoluteTimeGetCurrent()
    let model = preferredModel ?? TranscriptionModel.loadSelected()

    // Check if using offline model
    if model.isOffline {
      // Qwen3-ASR is on-device but not a WhisperKit/Parakeet engine, so it has no
      // `OfflineModelType` and cannot go through `LocalSpeechService`. Same contract as the
      // Whisper branch below: download and load on demand rather than throwing the recording away.
      if model == .qwen3ASR {
        try validateAudioFileFormat(at: audioURL)
        try Task.checkCancellation()

        let showsLoadingUI = reportsProgress
        defer {
          if showsLoadingUI {
            Task { @MainActor in PopupNotificationWindow.dismissProcessing() }
          }
        }
        if !Qwen3ModelManager.shared.isModelAvailable(.asr) {
          try await Qwen3ModelManager.shared.ensureReady(.asr) { status in
            guard showsLoadingUI else { return }
            PopupNotificationWindow.showOrUpdateProcessing(verbatim: status, title: "Offline Dictation")
          }
        }
        try Task.checkCancellation()

        let savedLanguageString = UserDefaults.standard.string(forKey: UserDefaultsKeys.whisperLanguage)
        let savedLanguage = WhisperLanguage(rawValue: savedLanguageString ?? WhisperLanguage.auto.rawValue) ?? WhisperLanguage.auto
        // The Glossary as a term list in the model's context slot — the same list Parakeet and
        // `gpt-transcribe` get. Live-meeting chunks carry none (loud system audio gets answered
        // with the keywords themselves). Capped so a long Glossary cannot swamp the prompt.
        let glossaryContext = Self.shouldSendGlossaryKeywords(origin: NoSpeechContext.current?.origin)
          ? String(glossaryKeywords().joined(separator: ", ").prefix(1500)) : ""
        let result = try await Qwen3ASRService.shared.transcribe(
          audioURL: audioURL, language: savedLanguage.qwen3LanguageName, context: glossaryContext)
        noteRequestTrace(
          rawOutput: result,
          audioDurationSeconds: getAudioDuration(url: audioURL),
          prompt: glossaryContext.isEmpty ? nil : glossaryContext)
        let elapsedTime = CFAbsoluteTimeGetCurrent() - startTime
        DebugLogger.logSpeech("SPEED: Qwen3-ASR transcription completed in \(String(format: "%.3f", elapsedTime))s (\(String(format: "%.0f", elapsedTime * 1000))ms)")
        return result
      }

      // For offline models, use LocalSpeechService
      guard let offlineModelType = model.offlineModelType else {
        throw TranscriptionError.networkError(String(localized: "Invalid offline model type"))
      }

      // Make the model usable rather than refusing the dictation: download it if it is missing,
      // then load it. The recording is already captured at this point, so waiting costs the user
      // nothing but time — whereas the old "Model Not Downloaded" error threw the recording away
      // and sent them to Settings to press a button.
      if await !LocalSpeechService.shared.isLoaded(modelType: offlineModelType) {
        // The weights were cold although the recording is already over, so every millisecond
        // spent here is wait the user sees. `ConnectionPrewarmer.warmOfflineModel` exists to
        // make this branch never run; this log is how we find out whether it worked.
        //
        // Unless this *is* a streaming chunk (`reportsProgress: false`), in which case the
        // recording is emphatically not over — the user is still talking. Since slice 4 an
        // in-flight chunk can be what first finds the weights cold, and a modal "Loading model…"
        // popup thrown over the screen mid-sentence would be a worse bug than the wait it
        // describes. Background chunks therefore load in silence; the popup belongs to the
        // foreground transcription the user is actually waiting on.
        let loadStart = CFAbsoluteTimeGetCurrent()
        let showsLoadingUI = reportsProgress
        defer {
          if showsLoadingUI {
            Task { @MainActor in PopupNotificationWindow.dismissProcessing() }
          }
        }
        try await ModelManager.shared.ensureReady(offlineModelType) { status in
          guard showsLoadingUI else { return }
          PopupNotificationWindow.showOrUpdateProcessing(verbatim: status, title: "Offline Dictation")
        }
        DebugLogger.logSpeech(
          "SPEED: LOCAL-SPEECH coldStart model=\(offlineModelType.rawValue) "
            + "waitMs=\(String(format: "%.0f", (CFAbsoluteTimeGetCurrent() - loadStart) * 1000)) "
            + "(prewarm missed; includes a download if the model was absent)")
      } else {
        DebugLogger.logSpeech(
          "SPEED: LOCAL-SPEECH warmStart model=\(offlineModelType.rawValue) waitMs=0")
      }
      try Task.checkCancellation()

      // Validate format
      try validateAudioFileFormat(at: audioURL)
      try Task.checkCancellation()

      // Get language setting for Whisper (defaults to auto-detect)
      let savedLanguageString = UserDefaults.standard.string(forKey: UserDefaultsKeys.whisperLanguage)
      let savedLanguage = WhisperLanguage(rawValue: savedLanguageString ?? WhisperLanguage.auto.rawValue) ?? WhisperLanguage.auto
      let languageString = savedLanguage.languageCode // Returns nil for .auto, which enables auto-detect

      if savedLanguage == .auto {
        DebugLogger.log("LOCAL-SPEECH: Using auto-detect language (default)")
      } else {
        DebugLogger.log("LOCAL-SPEECH: Using language setting: \(savedLanguage.displayName) (\(savedLanguage.rawValue))")
      }

      // The Glossary, in the form each engine takes: Whisper conditions on the raw text (nil when
      // empty), Parakeet boosts the parsed terms — the same list `gpt-transcribe` gets as keywords.
      let whisperGlossary = SystemPromptsStore.shared.loadWhisperGlossary().trimmingCharacters(in: .whitespacesAndNewlines)
      let whisperPrompt: String? = whisperGlossary.isEmpty ? nil : whisperGlossary
      let vocabulary = model.offlineModelType?.engine == .parakeet ? glossaryKeywords() : []

      // Transcribe using local service
      let result = try await LocalSpeechService.shared.transcribe(
        audioURL: audioURL, language: languageString, prompt: whisperPrompt, vocabulary: vocabulary,
        spokenMarksOnly: punctuationMode == .spokenOnly)
      let sentPrompt: String? = {
        if model.offlineModelType?.engine == .parakeet {
          let joined = vocabulary.joined(separator: "\n")
          return joined.isEmpty ? nil : joined
        }
        return whisperPrompt
      }()
      noteRequestTrace(
        rawOutput: result,
        audioDurationSeconds: getAudioDuration(url: audioURL),
        prompt: sentPrompt)
      let elapsedTime = CFAbsoluteTimeGetCurrent() - startTime
      DebugLogger.logSpeech("SPEED: Whisper transcription completed in \(String(format: "%.3f", elapsedTime))s (\(String(format: "%.0f", elapsedTime * 1000))ms)")
      return result
    }

    // Cloud models only. The offline branches above returned already. `uploadURL` is the
    // original file, or a trimmed copy when the speech gate cut a long quiet head or tail.
    let uploadURL = try await cloudAudioApplyingSpeechGate(audioURL)
    let trimmedCopy = uploadURL.path == audioURL.path ? nil : uploadURL
    defer {
      if let trimmedCopy {
        try? FileManager.default.removeItem(at: trimmedCopy)
      }
    }

    // Check if using Gemini model
    if model.isGemini {
      // For Gemini, validate format but not size (Gemini supports up to 9.5 hours)
      try validateAudioFileFormat(at: uploadURL)
      let result = try await transcribeWithGemini(audioURL: uploadURL, model: model, promptOverride: promptOverride, reportsProgress: reportsProgress)
      let elapsedTime = CFAbsoluteTimeGetCurrent() - startTime
      DebugLogger.logSpeech("SPEED: [\(model.displayName)] transcription completed in \(String(format: "%.3f", elapsedTime))s (\(String(format: "%.0f", elapsedTime * 1000))ms)")
      return result
    }

    // OpenAI cloud transcription (gpt-transcribe / gpt-4o-transcribe / gpt-4o-mini-transcribe)
    if model.isOpenAI, let openAIModelID = model.openAIAPIModelID {
      try validateAudioFileFormat(at: uploadURL)
      // gpt-4o-transcribe family accepts a full GPT-4o-style instruction via the `prompt`
      // multipart field — pass the user's dictation prompt so OpenAI behaves like Gemini.
      // `gpt-transcribe` ignores instructions and is fed keywords instead; the shared multipart
      // helper drops this hint for it.
      let dictationHint = (promptOverride ?? buildDictationPrompt()).trimmingCharacters(in: .whitespacesAndNewlines)
      let result = try await transcribeWithOpenAI(
        audioURL: uploadURL,
        modelID: openAIModelID,
        dictationHint: dictationHint.isEmpty ? nil : dictationHint
      )
      let elapsedTime = CFAbsoluteTimeGetCurrent() - startTime
      DebugLogger.logSpeech("SPEED: [\(model.displayName)] transcription completed in \(String(format: "%.3f", elapsedTime))s (\(String(format: "%.0f", elapsedTime * 1000))ms)")
      return result
    }

    // xAI Grok hosted transcription (/v1/stt)
    if model.isXAI {
      try validateAudioFileFormat(at: uploadURL)
      let dictationHint = (promptOverride ?? buildDictationPrompt()).trimmingCharacters(in: .whitespacesAndNewlines)
      let result = try await transcribeWithXAI(
        audioURL: uploadURL,
        dictationHint: dictationHint.isEmpty ? nil : dictationHint
      )
      let elapsedTime = CFAbsoluteTimeGetCurrent() - startTime
      DebugLogger.logSpeech("SPEED: [\(model.displayName)] transcription completed in \(String(format: "%.3f", elapsedTime))s (\(String(format: "%.0f", elapsedTime * 1000))ms)")
      return result
    }

    // OpenRouter (audio as a chat-completion content part)
    if model == .openRouterTranscription {
      try validateAudioFileFormat(at: uploadURL)
      let openRouterDuration = try? await AudioDuration.avURLAssetSeconds(uploadURL)
      let result = try await transcribeWithOpenRouter(
        audioURL: uploadURL, promptOverride: promptOverride, audioDurationSeconds: openRouterDuration)
      let elapsedTime = CFAbsoluteTimeGetCurrent() - startTime
      DebugLogger.logSpeech("SPEED: [OpenRouter] transcription completed in \(String(format: "%.3f", elapsedTime))s (\(String(format: "%.0f", elapsedTime * 1000))ms)")
      return result
    }

    // Self-hosted OpenAI-compatible endpoint
    if model == .selfHostedTranscription {
      try validateAudioFileFormat(at: uploadURL)
      let result = try await transcribeWithSelfHostedEndpoint(audioURL: uploadURL)
      let elapsedTime = CFAbsoluteTimeGetCurrent() - startTime
      DebugLogger.logSpeech("SPEED: [Self-hosted Transcription] completed in \(String(format: "%.3f", elapsedTime))s (\(String(format: "%.0f", elapsedTime * 1000))ms)")
      return result
    }

    // Should never reach here
    throw TranscriptionError.networkError(String(localized: "Unsupported transcription model"))
  }
  

  // MARK: - Prompt Modes (Public API with Task Tracking)
  func executePrompt(
    audioURL: URL,
    mode: PromptMode = .togglePrompting,
    instruction: String? = nil,
    isEditQuickAction: Bool = false,
    templateInstruction: String? = nil,
    templateName: String? = nil,
    selectedText: String? = nil,
    recordingWasSilent: Bool = false,
    selectionIsFromService: Bool = false,
    fieldContext: FocusedFieldSnapshot? = nil,
    fieldAllowsWindowImage: Bool = true,
    outputIsSpoken: Bool = false
  ) async throws -> String {
    // Create and store task for cancellation support
    let task = Task<String, Error> {
      try await self.performPrompt(
        audioURL: audioURL, mode: mode, instruction: instruction,
        isEditQuickAction: isEditQuickAction, templateInstruction: templateInstruction,
        templateName: templateName, selectedText: selectedText,
        recordingWasSilent: recordingWasSilent,
        selectionIsFromService: selectionIsFromService,
        fieldContext: fieldContext,
        fieldAllowsWindowImage: fieldAllowsWindowImage,
        outputIsSpoken: outputIsSpoken)
    }

    currentPromptTask = task
    // See `transcribe` for the identity-check rationale.
    defer { if currentPromptTask == task { currentPromptTask = nil } }

    return try await task.value
  }

  // MARK: - Async Helpers

  /// Awaits `task.value` but gives up after `timeoutSeconds`, returning `nil` instead
  /// of blocking the caller. Used by the Dictate Prompt paths so the secondary
  /// transcription-for-history call never holds up the user-visible response.
  /// On timeout the wrapped `task` is also cancelled so it does not keep running
  /// in the background after the user-visible response has already returned.
  ///
  /// Caveat: if `T` is itself an `Optional`, a real `nil` result from `task` is
  /// indistinguishable from a timeout. All current callers use `T = String`, so
  /// this is latent; tighten the type constraint before reusing for optional Ts.
  private func awaitWithTimeout<T>(_ task: Task<T, Never>, timeoutSeconds: Double) async -> T? {
    await withTaskGroup(of: Optional<T>.self, returning: T?.self) { group in
      group.addTask { await task.value }
      group.addTask {
        try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
        return nil
      }
      let first = await group.next() ?? nil
      group.cancelAll()
      if first == nil {
        task.cancel()
      }
      return first
    }
  }

  // MARK: - Prompt Modes (Private Implementation)

  /// One dictation-template recording: the instructions that replace the system prompt, and the
  /// name shown on the card and in the usage log.
  struct DictationTemplateTurn: Equatable {
    var instructions: String
    var displayName: String
  }

  /// What this recording is. Decided once at the start of `performPrompt`. A template that was
  /// passed is always `.template`: a selection, a screenshot-selection model, or a typed
  /// instruction does not turn it into an edit or a compose turn.
  enum PromptTurnKind: Equatable {
    case edit
    case compose
    case template(DictationTemplateTurn)

    var isTemplate: Bool {
      if case .template = self { return true }
      return false
    }

    /// Name written on the usage-log row. Nil for Dictate Prompt, and when the template has no name.
    var templateLogName: String? {
      guard case .template(let turn) = self else { return nil }
      let name = turn.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
      return name.isEmpty ? nil : name
    }
  }

  /// Introduces the selection on a template turn: content to put into the format, not text to edit.
  static let templateSelectionHeader = "Content to put into the format (the user selected it):"
  /// Introduces a non-empty transcript on a template turn that also has a selection.
  static let templateDictationHeader = "Additional content the user dictated:"

  /// A blank template is no template. `textInstruction` is part of the decision so a typed or
  /// quick instruction is visible at this site; it never changes the kind.
  static func decidePromptTurnKind(
    templateInstruction: String?,
    templateName: String?,
    usesScreenshotSelection: Bool,
    selectedText: String?,
    textInstruction _: String?
  ) -> PromptTurnKind {
    let trimmedTemplate = templateInstruction?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if !trimmedTemplate.isEmpty {
      let name = templateName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      return .template(DictationTemplateTurn(instructions: trimmedTemplate, displayName: name))
    }
    if isComposeTurn(usesScreenshotSelection: usesScreenshotSelection, selectedText: selectedText) {
      return .compose
    }
    return .edit
  }

  /// Appends the spoken-output rule when the reply will be read aloud. Pure, so the order
  /// (rule last, and only when spoken) can be tested without a recording.
  static func spokenOutputSystemPrompt(_ base: String, outputIsSpoken: Bool) -> String {
    guard outputIsSpoken else { return base }
    return base + AppConstants.readAloudPromptSpokenOutputRule
  }

  /// Template system prompt: the template instructions and the output rule. No stored prompt,
  /// no writing-style block, no memory style block.
  static func templateTurnSystemPrompt(instructions: String) -> String {
    instructions + AppConstants.promptModeOutputRule
  }

  /// The selection block for this turn. Dictate Prompt keeps today's header and compose marker.
  /// A template with a selection introduces that selection as content for the format.
  static func promptSelectionBlock(
    turnKind: PromptTurnKind, clipboardContext: String?, isComposeTurn: Bool
  ) -> String? {
    if case .template = turnKind, let context = clipboardContext, !context.isEmpty {
      return "\(templateSelectionHeader)\n\n\(context)"
    }
    if let context = clipboardContext, !context.isEmpty {
      return "\(AppConstants.clipboardSelectionHeader)\n\n\(context)"
    }
    if isComposeTurn { return AppConstants.dictatePromptComposeMarker }
    return nil
  }

  /// Header for dictated words that accompany a selection on a template turn. Nil for Dictate
  /// Prompt, and for a template turn that has no selection (that one still says VOICE INSTRUCTION,
  /// which the compose marker names).
  static func additionalDictationHeader(turnKind: PromptTurnKind, hasSelection: Bool) -> String? {
    guard turnKind.isTemplate, hasSelection else { return nil }
    return templateDictationHeader
  }

  /// A template turn may format a selection with no speech. Every other empty transcript is a miss.
  static func acceptsEmptyTranscript(turnKind: PromptTurnKind, selection: String?) -> Bool {
    if case .template = turnKind,
       let selection = selection?.trimmingCharacters(in: .whitespacesAndNewlines),
       !selection.isEmpty { return true }
    return false
  }

  /// Whether earlier turns are sent with this one. A template turn never sends them. Dictate
  /// Prompt keeps today's rule: none on a compose turn, and none in Offline Mode.
  static func includesPromptHistory(
    turnKind: PromptTurnKind, isComposeTurn: Bool, offlineMode: Bool
  ) -> Bool {
    if turnKind.isTemplate { return false }
    return !isComposeTurn && !offlineMode
  }

  /// Whether this turn is appended to Dictate Prompt history. A template turn never is.
  /// Offline Mode still records nothing; a compose turn still records, as it does today.
  /// A spoken Read Aloud Prompt turn is not a paste, so it is not history for the next edit.
  static func recordsPromptHistory(
    turnKind: PromptTurnKind, offlineMode: Bool, outputIsSpoken: Bool = false
  ) -> Bool {
    if outputIsSpoken || turnKind.isTemplate { return false }
    return !offlineMode
  }

  /// Tools for this turn. A template turn gets none, including shared-folder tools.
  static func agentTools<T>(_ tools: [T], for turnKind: PromptTurnKind) -> [T] {
    if turnKind.isTemplate { return [] }
    return tools
  }

  /// Dash backstop. A template turn is returned unchanged, before any memory preference is applied.
  static func applyingDashBackstop(
    _ text: String, selection: String?, turnKind: PromptTurnKind, prefersShortDashes: Bool
  ) -> String {
    if turnKind.isTemplate { return text }
    guard prefersShortDashes else { return text }
    return DashBackstop.apply(to: text, selection: selection)
  }

  /// Whether a Dictate Prompt turn has nothing to edit. Screenshot-selection runs never compose:
  /// there the selection lives in the screenshot, so having no text selection is the normal case.
  static func isComposeTurn(usesScreenshotSelection: Bool, selectedText: String?) -> Bool {
    !usesScreenshotSelection && selectedText == nil
  }

  /// Screenshot-selection mode follows the model, unless a macOS Service already handed over the
  /// selected text. That text is the selection; a screenshot would discard it.
  static func usesScreenshotSelection(
    modelUsesScreenshotSelection: Bool, selectionIsFromService: Bool
  ) -> Bool {
    modelUsesScreenshotSelection && !selectionIsFromService
  }

  /// Request knobs for the on-device Dictate Prompt path. In Offline Mode — where a practice
  /// dictates clinical notes — decoding is greedy (temperature 0), so a note is reordered, not
  /// sampled; outside it the model keeps its default temperature, which reads better for free
  /// writing.
  static func localPromptOptions(offlineMode: Bool) -> ChatRequestOptions {
    var options = ChatRequestOptions.textTransform
    if offlineMode { options.temperature = 0 }
    return options
  }

  /// Interaction-log `provider`. MLX is logged as "mlx"; the other Dictate Prompt providers
  /// match `ChatModelProvider.rawValue`.
  private static func promptLogProvider(_ provider: ChatModelProvider) -> String {
    switch provider {
    case .gemini: return "gemini"
    case .openai: return "openai"
    case .local: return "local"
    case .localMLX: return "mlx"
    case .grok: return "grok"
    case .anthropic: return "anthropic"
    case .customOpenAI: return "customOpenAI"
    case .openRouter: return "openRouter"
    case .chatGPTPlan: return "chatGPTPlan"
    }
  }

  private static func milliseconds(since start: ContinuousClock.Instant) -> Int {
    let ms = start.duration(to: ContinuousClock.now) / .milliseconds(1)
    return Int(ms.rounded())
  }

  /// `selectedText` is the selection captured for THIS recording (`DictatePromptSelectionCapture`),
  /// never a fresh clipboard read — the clipboard can hold something copied long ago.
  private func performPrompt(
    audioURL: URL, mode: PromptMode, instruction: String? = nil, isEditQuickAction: Bool,
    templateInstruction: String? = nil, templateName: String? = nil, selectedText: String?,
    recordingWasSilent: Bool = false,
    selectionIsFromService: Bool = false,
    fieldContext: FocusedFieldSnapshot? = nil,
    fieldAllowsWindowImage: Bool = true,
    outputIsSpoken: Bool = false
  ) async throws -> String {
    let promptStarted = ContinuousClock.now
    lastPromptUnsupportedWords = []
    lastPromptReplyTruncated = false
    lastPromptSelectedText = nil
    lastPromptSelectionCaptured = nil
    lastPromptUserInstruction = nil
    lastPromptStyleExamples = nil
    lastPromptStyleContext = nil
    lastPromptMemoryStyleRules = nil
    promptTurnKind = .compose
    promptOutputIsSpoken = outputIsSpoken
    promptRecordingWasSilent = recordingWasSilent
    promptIsEditQuickAction = false
    // Which model runs decides where the selection comes from, so it has to be known first: a
    // local text model takes the copied text even in the App Store build, because a screenshot
    // reaches it as nothing at all. A selection from a macOS Service is already text.
    let selectedPromptModel = getPromptModel()
    promptUsesScreenshotSelection = Self.usesScreenshotSelection(
      modelUsesScreenshotSelection: selectedPromptModel.dictatePromptUsesScreenshotSelection,
      selectionIsFromService: selectionIsFromService)

    // In screenshot-selection mode the copied text is ignored so the model relies solely on the
    // highlighted region in the screenshot. Sent as captured, only trimmed: `cleanText` caps
    // character runs at 3 ("20000" -> "2000") and strips URL query strings, which silently
    // corrupts the text the user asked to edit. A template turn does not use that mode; the
    // selection captured for a non-screenshot model is still the text it formats.
    let clipboardContext: String? = promptUsesScreenshotSelection
      ? nil
      : DictatePromptSelectionDecision.selectionText(from: selectedText)

    let trimmedInstruction = instruction?.trimmingCharacters(in: .whitespacesAndNewlines)
    var textInstruction = (trimmedInstruction?.isEmpty == false) ? trimmedInstruction : nil
    // One decision for the whole turn. A template that was passed stays a template: it is not
    // dropped because text is selected, because the model reads a screenshot, or because a typed
    // instruction arrived with it.
    promptTurnKind = Self.decidePromptTurnKind(
      templateInstruction: templateInstruction, templateName: templateName,
      usesScreenshotSelection: promptUsesScreenshotSelection, selectedText: clipboardContext,
      textInstruction: textInstruction)
    promptIsEditQuickAction = isEditQuickAction && !promptTurnKind.isTemplate
    if case .template(let turn) = promptTurnKind {
      DebugLogger.log(
        "PROMPT-MODE: Template \(turn.displayName) (\(turn.instructions.count) chars) for this turn")
      if let ignored = textInstruction {
        DebugLogger.log(
          "PROMPT-MODE: Typed or quick-prompt instruction ignored — this turn stays a template (\(ignored.count) chars)")
        textInstruction = nil
      }
    }

    // Silero speech gate, as plain Dictate has it: a recording of room noise (typing, a fan) passes
    // the peak-level gate, and the audio model then rewrites the selection on its own.
    if Self.promptSpeechGateApplies(
      turnKind: promptTurnKind, isQuickAction: textInstruction != nil,
      providerIsLocal: selectedPromptModel.provider.isLocal, offlineMode: OfflineMode.isEnabled),
      audioURL.pathExtension.lowercased() == "wav",
      case .noSpeech = await SpeechActivityGate.shared.decide(for: audioURL, waitForLoad: 1.0)
    {
      DebugLogger.logSpeech("SPEECH-GATE: no speech, skipping Dictate Prompt")
      ContextLogger.shared.logNoSpeechDetected(
        source: "speechGate", peakDb: "n/a",
        durationMs: AudioDuration.milliseconds(audioURL).map { "\($0)" } ?? "n/a",
        logPrefix: "PROMPT", origin: .dictatePrompt)
      throw TranscriptionError.noSpeechDetected
    }

    // Nothing selected used to be refused (`TranscriptionError.noSelectedText`): the model, told to
    // edit a selection that wasn't there, "edited" the instruction instead — a user who said
    // "formuliere Antwort, mein Geburtsdatum ist 15.08.91" got back that same sentence, tidied up.
    // Now it is a compose turn: the request carries an explicit NO SELECTED TEXT marker, and the
    // output rule tells the model to carry out the spoken request and write the requested text
    // (pasted at the cursor) rather than echo it. That is what dictating a note into an empty
    // field needs. Compose turns send no earlier turns as history — those may belong to a
    // different document (in a practice: a different patient). A template turn is not a compose
    // turn, even with nothing selected.
    if case .compose = promptTurnKind {
      DebugLogger.log("PROMPT-MODE: No selection captured for this recording — compose turn, no history")
      ContextLogger.shared.logSignal(
        .promptNoSelection, mode: InteractionMode.prompt.rawValue,
        detail: ["reason": "composeTurn", "model": selectedPromptModel.rawValue])
    }

    // The selected text is user-curated ground-truth spelling (unlike the voice instruction,
    // which is machine transcription) — feed it to the same instant glossary learning as
    // typed chat text. Independent of whether the prompt call below succeeds.
    if let clipboardContext {
      GlossaryFastLearner.shared.learnFromTypedText(clipboardContext)
    }

    guard selectedPromptModel.supportsDictatePrompt else {
      throw TranscriptionError.networkError(String(localized: "Selected Dictate Prompt model does not accept direct audio input. Pick a Gemini model or OpenAI's GPT-4o Audio."))
    }

    if let textInstruction {
      DebugLogger.log(
        "PROMPT-MODE: Quick action — text instruction (\(textInstruction.count) chars), audio not sent")
    } else {
      try validateAudioFileFormat(at: audioURL)
    }

    let providerLabel = Self.promptLogProvider(selectedPromptModel.provider)
    switch selectedPromptModel.provider {
    case .gemini:
      return try await executePromptWithGemini(
        audioURL: audioURL, clipboardContext: clipboardContext, mode: mode,
        model: selectedPromptModel, textInstruction: textInstruction,
        promptStarted: promptStarted, providerLabel: providerLabel,
        fieldContext: fieldContext, fieldAllowsWindowImage: fieldAllowsWindowImage)
    case .openai:
      return try await executePromptWithOpenAI(
        audioURL: audioURL, clipboardContext: clipboardContext, mode: mode,
        model: selectedPromptModel, textInstruction: textInstruction,
        promptStarted: promptStarted, providerLabel: providerLabel,
        fieldContext: fieldContext, fieldAllowsWindowImage: fieldAllowsWindowImage)
    // Text-only providers share `executePromptWithLocal`. The model id, the transcription
    // step and the provider tag are decided inside.
    case .local, .localMLX, .customOpenAI:
      return try await executePromptWithLocal(
        audioURL: audioURL, clipboardContext: clipboardContext, mode: mode,
        model: selectedPromptModel, textInstruction: textInstruction,
        promptStarted: promptStarted, providerLabel: providerLabel,
        // Small on-device models over-apply field context and were never tested with it.
        fieldContext: selectedPromptModel.provider == .customOpenAI ? fieldContext : nil,
        fieldAllowsWindowImage: fieldAllowsWindowImage)
    case .grok:
      // Defensive: the supportsDictatePrompt guard above already excludes Grok, but throw
      // rather than crash the menu-bar app if a future model/provider change reaches here.
      throw TranscriptionError.networkError(String(localized: "Grok can't process audio directly. Pick a Gemini model or OpenAI's GPT-4o Audio for Dictate Prompt."))
    case .anthropic:
      throw TranscriptionError.networkError(String(localized: "Claude can't process audio directly. Pick a Gemini, OpenAI GPT-Audio, or local model for Dictate Prompt."))
    case .openRouter:
      throw TranscriptionError.networkError(String(localized: "OpenRouter chat models are for Chat only. Pick a Gemini, OpenAI GPT-Audio, or local model for Dictate Prompt."))
    case .chatGPTPlan:
      throw TranscriptionError.networkError(String(localized: "ChatGPT plan models are for Chat only for now. Pick a Gemini, OpenAI GPT-Audio, or local model for Dictate Prompt."))
    }
  }

  /// A local model sometimes copies a spoken "Doppelpunkt" into its reply even though the instruction
  /// it received already had ":" — from the system prompt's own example ("Befund Doppelpunkt …"), or
  /// because the engine wrote the command in a form the transcript pass missed (pilot report
  /// 2026-10-19). The same deterministic pass on the reply removes it. Only when the instruction was
  /// spoken to an offline engine: a typed quick action or a cloud transcript never carried the word.
  static func applyingSpokenLayout(_ reply: String, when spokenOffline: Bool) -> String {
    guard spokenOffline else { return reply }
    let fixed = SpokenPunctuation.apply(to: reply)
    if fixed != reply {
      DebugLogger.log("PROMPT-MODE-LOCAL: Converted spoken layout command(s) left in the reply")
    }
    return fixed
  }

  // MARK: - Gemini Dictate Prompt Helpers

  /// Dictate Prompt system prompt: the fixed core plus the user's additional instructions,
  /// then the strict output rule. A non-blank template replaces that base for this one turn.
  /// All Dictate Prompt paths (Gemini, OpenAI, text) use this composition.
  /// Static because the prewarmer needs it too: priming a local server's prompt cache means
  /// sending the exact system prompt the real request will send, and that has to be reachable
  /// without a `SpeechService` instance or a recording in flight.
  /// `usesScreenshotSelection` comes from the model, not the build: a local text model reads the
  /// clipboard even in the App Store build, and telling it to read a highlighted region of a
  /// screenshot it never receives is how it ends up "editing" the instruction instead.
  /// `styleBlock` (the learned writing style) goes before the output rule, so that rule stays last.
  /// Screenshot-selection mode ignores the stored additions and the template: the selection lives
  /// in the image, and that prompt stays as it is.
  static func buildDictatePromptSystemPrompt(
    logPrefix: String, usesScreenshotSelection: Bool, styleBlock: String = "",
    template: String? = nil
  ) -> String {
    // Screenshot-selection mode: use the screenshot-based prompt (edit the highlighted region).
    // The stored prompt is not read: this mode never uses it.
    if usesScreenshotSelection {
      DebugLogger.log("\(logPrefix): [SCREENSHOT-SELECTION] Using screenshot-based system prompt")
      return buildDictatePromptSystemPrompt(
        usesScreenshotSelection: true, styleBlock: styleBlock, template: template, stored: "")
    }
    let stored = SystemPromptsStore.shared.loadDictatePromptAdditions()
    let legacy = SystemPromptsStore.shared.loadLegacyDictatePrompt()
    let trimmedTemplate = template?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if !trimmedTemplate.isEmpty {
      DebugLogger.log("\(logPrefix): Using dictation template")
    } else if SystemPromptsStore.legacyReplacesBuiltIn(legacy, section: .promptMode) {
      DebugLogger.log("\(logPrefix): Using legacy full prompt")
    } else if stored.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      DebugLogger.log("\(logPrefix): Using base system prompt")
    } else {
      DebugLogger.log("\(logPrefix): Using core + user additions")
    }
    return buildDictatePromptSystemPrompt(
      usesScreenshotSelection: false, styleBlock: styleBlock, template: template, stored: stored,
      legacy: legacy)
  }

  /// Same composition as `buildDictatePromptSystemPrompt`, with the stored additions passed in.
  /// Pure: no store read and no logging, so tests can pin the exact string user additions,
  /// the fixed core, and screenshot-selection mode produce.
  static func buildDictatePromptSystemPrompt(
    usesScreenshotSelection: Bool, styleBlock: String = "", template: String? = nil, stored: String,
    legacy: String = ""
  ) -> String {
    if usesScreenshotSelection {
      return AppConstants.dictatePromptScreenshotSelectionSystemPrompt + styleBlock
        + AppConstants.promptModeOutputRule
    }
    let base = dictatePromptBase(stored: stored, template: template, legacy: legacy)
    return base + styleBlock + AppConstants.promptModeOutputRule
  }

  /// The base of the Dictate Prompt system prompt. A non-empty template replaces the base for
  /// this turn. Otherwise the user's own legacy prompt replaces the built-in core. A shipped
  /// default counts as empty, and then the core plus the user's additions (`stored`) apply.
  /// Pure, so tests can feed it what a store read.
  static func dictatePromptBase(stored: String, template: String?, legacy: String = "") -> String {
    let trimmedTemplate = template?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if !trimmedTemplate.isEmpty { return trimmedTemplate }
    if SystemPromptsStore.legacyReplacesBuiltIn(legacy, section: .promptMode) {
      return legacy.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return AppConstants.withUserAdditions(
      core: AppConstants.defaultPromptModeSystemPrompt,
      additions: stored,
      taskReminder: AppConstants.dictatePromptTaskReminder)
  }

  /// Shown when screenshot-selection mode (App Store build) has no screenshot to send. Shared by
  /// the Gemini and OpenAI paths: the situation is identical, and only the Gemini copy of this
  /// check existed — the OpenAI path used to send a screenshot-mode system prompt with no image,
  /// which is exactly the "edit the highlighted region" instruction with nothing to look at.
  private static let screenshotSelectionCaptureFailedMessage =
    String(localized: "Could not capture a screenshot of the current screen. Check Screen Recording permission in System Settings, then try again.")

  /// One prior Dictate Prompt turn, flattened to text and stripped of any provider's message shape.
  struct PromptHistoryTurn {
    let isUser: Bool
    let text: String
  }

  /// The provider-independent content of one Dictate Prompt turn.
  ///
  /// The three provider paths each used to decide, in their own words, whether to attach a
  /// screenshot, what to label it, how to introduce the clipboard selection, and how to flatten the
  /// conversation history. Those decisions are identical — only the wire format differs. Deciding
  /// once here and rendering per provider is what stops the next screenshot-mode guard from landing
  /// in one path only, which is exactly what happened before (see R18: OpenAI shipped without the
  /// capture-failed check and sent "edit the highlighted region" with no image).
  ///
  /// Audio is deliberately **not** part of this. It is the one ingredient the providers genuinely
  /// disagree about: Gemini falls back to the Files API above 20 MB and uploads AAC, OpenAI can only
  /// inline wav/mp3 and must reject oversized input, and the local path never sends audio at all.
  struct DictatePromptEnvelope {
    /// Captured JPEG, or nil when no screenshot belongs in this request.
    let screenshot: Data?
    /// Introduces the screenshot. Only meaningful when `screenshot` is non-nil.
    let screenshotLabel: String
    /// Focused-field context for a compose turn. Request-only: conversation history stores the
    /// selection, never this block.
    let fieldBlock: String?
    /// Characters of field text in `fieldBlock`; 0 when `fieldBlock` is nil. For the usage log.
    let fieldContextChars: Int
    /// The selection with its header, or — on a compose turn — the NO SELECTED TEXT marker. Nil only
    /// in screenshot-selection mode, where the selection is the highlighted region of the image.
    let selectionBlock: String?
    let history: [PromptHistoryTurn]
    /// Earlier turns sent as conversation history. Two `history` entries are one turn.
    var historyTurns: Int { history.count / 2 }
    let systemPrompt: String

    var hadScreenshot: Bool { screenshot != nil }
  }

  /// Builds the envelope, applying every guard that used to be copied per provider.
  ///
  /// Throws when screenshot-selection mode can't produce a screenshot — in that mode the screenshot
  /// is the *only* source of the selected text, so a request without one carries an instruction to
  /// edit a highlight that isn't there, and the model invents one.
  private func buildPromptEnvelope(
    mode: PromptMode,
    clipboardContext: String?,
    modelAcceptsImages: Bool,
    supportsScreenshot: Bool,
    usesScreenshotSelection: Bool,
    fieldContext: FocusedFieldSnapshot? = nil,
    fieldAllowsWindowImage: Bool = true,
    logPrefix: String
  ) async throws -> DictatePromptEnvelope {
    // A template turn never captures or sends a screenshot, and never uses the screenshot-selection
    // system prompt.
    let screenshotSelectionMode = usesScreenshotSelection && !promptTurnKind.isTemplate
    let isComposeTurn = Self.isComposeTurn(
      usesScreenshotSelection: screenshotSelectionMode, selectedText: clipboardContext)

    // An audio-only model can't receive the screenshot at all, so in screenshot-selection mode the
    // request would carry neither the selection nor an image. Reject with something actionable.
    if screenshotSelectionMode && supportsScreenshot && !modelAcceptsImages {
      DebugLogger.logError("\(logPrefix): model can't accept images — incompatible with screenshot-selection Dictate Prompt")
      throw TranscriptionError.networkError(
        String(localized: "This Dictate Prompt model can't read the on-screen selection. Pick a Gemini Dictate Prompt model instead."))
    }

    // Screenshot-selection mode (App Store) always sends the front window, with a full-display
    // fallback, because the image is the selection. A password manager is refused instead.
    // Every other turn sends a front window only when the field is missing or short — and
    // never for a password field.
    let frontmostExcluded = FocusedFieldSnapshot.frontmostIsExcluded
    let settingEnabled = DictationPreferences.screenshotInPromptModeEnabled
    // Field text is opt-in: with it off, the payload never sees the field, and the window
    // decision treats the field as missing.
    let fieldTextEnabled = promptSendsFocusedFieldTextEnabled()
    let field = PromptScreenContextDecision.effectiveField(fieldContext, fieldTextEnabled: fieldTextEnabled)
    let wantsFieldImage = fieldAllowsWindowImage && PromptScreenContextDecision.wantsWindowImage(
      isComposeTurn: isComposeTurn,
      field: field,
      settingEnabled: settingEnabled,
      modelAcceptsImages: modelAcceptsImages,
      isTemplate: promptTurnKind.isTemplate)
    let wantsScreenshot = supportsScreenshot && (screenshotSelectionMode || wantsFieldImage)
    var screenshot: Data?
    var imageLabel = "none"
    if wantsScreenshot && modelAcceptsImages {
      if screenshotSelectionMode {
        screenshot = await ChatWindowManager.shared.captureFrontWindowForPromptMode()
        if screenshot != nil {
          imageLabel = "window"
        } else {
          screenshot = await ChatWindowManager.shared.captureScreenForPromptMode()
          imageLabel = screenshot == nil ? "none" : "screen"
        }
      } else {
        screenshot = await ChatWindowManager.shared.captureFrontWindowForPromptMode()
        imageLabel = screenshot == nil ? "none" : "window"
      }
      if screenshot == nil && !screenshotSelectionMode {
        DebugLogger.logWarning("\(logPrefix): Front window capture returned nothing — sending without it")
      }
    } else if wantsScreenshot {
      DebugLogger.log("\(logPrefix): Screenshot dropped — model does not accept image input.")
    }

    let fieldLabel = field.map { String($0.totalCount) } ?? "none"
    let reason = Self.promptContextReason(
      screenshotSelectionMode: screenshotSelectionMode,
      isTemplate: promptTurnKind.isTemplate,
      isComposeTurn: isComposeTurn,
      fieldAllowsWindowImage: fieldAllowsWindowImage,
      settingEnabled: settingEnabled,
      modelAcceptsImages: modelAcceptsImages,
      supportsScreenshot: supportsScreenshot,
      fieldCount: field?.totalCount,
      imageLabel: imageLabel,
      frontmostExcluded: frontmostExcluded)
    DebugLogger.log("\(logPrefix): PROMPT-CONTEXT: field=\(fieldLabel) image=\(imageLabel) reason=\(reason)")
    if screenshotSelectionMode && wantsScreenshot && modelAcceptsImages && screenshot == nil {
      if frontmostExcluded {
        throw TranscriptionError.networkError(
          String(localized: "Dictate Prompt does not read password manager windows."))
      }
      DebugLogger.logError("\(logPrefix): Screenshot capture failed in screenshot-selection mode")
      throw TranscriptionError.networkError(Self.screenshotSelectionCaptureFailedMessage)
    }

    let selectionBlock = Self.promptSelectionBlock(
      turnKind: promptTurnKind, clipboardContext: clipboardContext, isComposeTurn: isComposeTurn)
    if case .template = promptTurnKind, let context = clipboardContext, !context.isEmpty {
      DebugLogger.log(
        "\(logPrefix): Template turn — selection is content for the format (\(context.count) chars)")
    } else if let context = clipboardContext, !context.isEmpty {
      DebugLogger.log("\(logPrefix): Adding clipboard context (length: \(context.count) chars)")
    } else if isComposeTurn {
      DebugLogger.log("\(logPrefix): Compose turn — no selected text, sending the compose marker")
    } else {
      DebugLogger.log("\(logPrefix): No clipboard context to add")
    }

    let historyContents = Self.promptHistoryContents(
      mode: mode, isComposeTurn: isComposeTurn, turnKind: promptTurnKind)
    if historyContents.count / 2 > 0 {
      DebugLogger.log("\(logPrefix): Including \(historyContents.count / 2) previous turns from conversation history")
    }
    let history = historyContents.map {
      PromptHistoryTurn(isUser: $0.role != "model", text: $0.parts.compactMap { $0.text }.joined())
    }

    let fieldBlock = PromptScreenContextDecision.fieldBlock(
      field, isComposeTurn: isComposeTurn, isTemplate: promptTurnKind.isTemplate,
      fieldTextEnabled: fieldTextEnabled)
    let envelope = DictatePromptEnvelope(
      screenshot: screenshot,
      screenshotLabel: screenshotSelectionMode
        ? "Screenshot of the current screen. The text to edit is the currently selected/highlighted region:"
        : "Front window of the app the user is writing in (context only, do not describe it):",
      fieldBlock: fieldBlock,
      fieldContextChars: fieldBlock == nil ? 0 : (field?.totalCount ?? 0),
      selectionBlock: selectionBlock,
      history: history,
      systemPrompt: systemPrompt(logPrefix: logPrefix, clipboardContext: clipboardContext,
        usesScreenshotSelection: screenshotSelectionMode))
    #if DEBUG
    PromptContextDebugDump.write(envelope, logPrefix: logPrefix)
    #endif
    // Show on the processing pill what screen context left the Mac with this request.
    var sent: PromptContextSent = []
    if envelope.fieldBlock != nil { sent.insert(.fieldText) }
    if envelope.screenshot != nil { sent.insert(.windowImage) }
    await MainActor.run { RecordingIndicatorManager.shared.showPromptContext(sent) }
    return envelope
  }

  /// Label for the one `PROMPT-CONTEXT` line. Counts and labels only.
  private static func promptContextReason(
    screenshotSelectionMode: Bool,
    isTemplate: Bool,
    isComposeTurn: Bool,
    fieldAllowsWindowImage: Bool,
    settingEnabled: Bool,
    modelAcceptsImages: Bool,
    supportsScreenshot: Bool,
    fieldCount: Int?,
    imageLabel: String,
    frontmostExcluded: Bool
  ) -> String {
    if screenshotSelectionMode {
      if frontmostExcluded { return "password-manager" }
      return imageLabel == "none" ? "screenshot-failed" : "screenshot-selection"
    }
    if isTemplate { return "template" }
    if !isComposeTurn { return "edit" }
    if !fieldAllowsWindowImage { return "secure" }
    if !settingEnabled { return "setting-off" }
    if !modelAcceptsImages || !supportsScreenshot { return "no-image" }
    if let fieldCount, fieldCount >= PromptScreenContextDecision.minimumFieldChars { return "field" }
    return imageLabel == "none" ? "no-window" : (fieldCount == nil ? "no-field" : "short-field")
  }

  /// Dictate Prompt: stored prompt (or the screenshot prompt) plus style blocks, as today.
  /// A template turn is only the template instructions and the output rule — `writingStyleBlock`
  /// and `memoryStyleBlock` are not called.
  private func systemPrompt(
    logPrefix: String, clipboardContext: String?, usesScreenshotSelection: Bool
  ) -> String {
    let base: String
    if case .template(let turn) = promptTurnKind {
      // A template turn never calls the style blocks. Record 0, same as a spoken turn.
      recordNoStyleBlock()
      base = Self.templateTurnSystemPrompt(instructions: turn.instructions)
    } else {
      // A spoken turn is not a writing sample and must not pull the paste-oriented style block
      // in ahead of the spoken-output rule.
      let styleBlock: String
      if promptOutputIsSpoken {
        // Spoken output skips the style blocks. Record 0 so the report says "off".
        recordNoStyleBlock()
        styleBlock = ""
      } else {
        styleBlock = writingStyleBlock(incoming: clipboardContext) + memoryStyleBlock()
      }
      base = Self.buildDictatePromptSystemPrompt(
        logPrefix: logPrefix, usesScreenshotSelection: usesScreenshotSelection,
        styleBlock: styleBlock,
        template: nil)
    }
    return Self.spokenOutputSystemPrompt(base, outputIsSpoken: promptOutputIsSpoken)
  }

  /// Earlier Dictate Prompt turns to send with this one. None on a template turn. None on a
  /// compose turn: with nothing selected the turn starts a new text, and the previous turns may
  /// be about something else entirely (in a practice: the previous patient). None at all in
  /// Offline Mode: it exists for practices, where an edit turn a few minutes after the last one
  /// may be the next patient, and a follow-up edit still has its text in the selection.
  static func promptHistoryContents(
    mode: PromptMode, isComposeTurn: Bool, offlineMode: Bool = OfflineMode.isEnabled,
    turnKind: PromptTurnKind = .edit
  ) -> [GeminiChatRequest.GeminiChatContent] {
    guard includesPromptHistory(
      turnKind: turnKind, isComposeTurn: isComposeTurn, offlineMode: offlineMode)
    else { return [] }
    return PromptConversationHistory.shared.getContentsForAPI(mode: mode)
  }

  /// The learned writing style for the app the user is writing in, or "" when off, unlearned, or
  /// the Dictate Prompt model is local (small local models apply the examples even to translate /
  /// correct instructions). Previews call `buildDictatePromptSystemPrompt` without it.
  private func writingStyleBlock(incoming: String?) -> String {
    let provider = getPromptModel().provider
    guard !provider.isLocal else {
      recordEmptyWritingStyle()
      return ""
    }
    let requested = WritingContextResolver.current()
    guard let block = WritingStyleStore.shared.promptBlock(
      for: requested, incoming: incoming, maxChars: WritingStyleStore.maxChars),
      !block.text.isEmpty
    else {
      recordEmptyWritingStyle()
      return ""
    }
    lastPromptStyleExamples = block.exampleCount
    lastPromptStyleContext = block.context.rawValue
    TelemetryService.shared.count(.writingStyle, .used)
    DebugLogger.log(
      "WRITING-STYLE: requested=\(requested.rawValue) used=\(block.context.rawValue) "
        + "examples=\(block.exampleCount) blockChars=\(block.text.count)")
    return "\n\n" + block.text
  }

  /// The style block was off or empty. Counts only: the example texts are never stored.
  private func recordEmptyWritingStyle() {
    lastPromptStyleExamples = 0
    lastPromptStyleContext = nil
  }

  /// Template and spoken-output turns skip both style blocks. 0 is "off", not unknown.
  private func recordNoStyleBlock() {
    recordEmptyWritingStyle()
    lastPromptMemoryStyleRules = 0
  }

  /// The user's style rules from memory.md. Empty for local models (same rule as
  /// `writingStyleBlock`: small local models over-apply) and in Offline Mode.
  private func memoryStyleFacts() -> [String] {
    let provider = getPromptModel().provider
    guard !provider.isLocal, !OfflineMode.isEnabled else { return [] }
    return MemoryStyleRules.styleFacts(from: ChatMemoryStore.shared.facts())
  }

  private func memoryStyleBlock() -> String {
    let facts = memoryStyleFacts()
    lastPromptMemoryStyleRules = facts.count
    if !facts.isEmpty { DebugLogger.log("PROMPT-MODE: memory style rules=\(facts.count)") }
    return MemoryStyleRules.promptBlock(styleFacts: facts)
  }

  /// A silent template turn that already has a selection sends no audio: the selection is the content.
  private func omitsSilentAudio(selection: String?) -> Bool {
    promptRecordingWasSilent
      && Self.acceptsEmptyTranscript(turnKind: promptTurnKind, selection: selection)
  }

  /// Deterministic backstop for "plain hyphens only": models keep emitting em dashes anyway.
  /// A template turn is returned unchanged and does not read memory.
  private func applyingDashBackstop(_ text: String, selection: String?) -> String {
    let prefersShortDashes = promptTurnKind.isTemplate
      ? false
      : MemoryStyleRules.prefersShortDashes(styleFacts: memoryStyleFacts())
    let result = Self.applyingDashBackstop(
      text, selection: selection, turnKind: promptTurnKind, prefersShortDashes: prefersShortDashes)
    if result != text {
      let before = text.filter { $0 == "—" || $0 == "–" }.count
      let after = result.filter { $0 == "—" || $0 == "–" }.count
      DebugLogger.log("PROMPT-MODE: dash backstop replaced \(before - after)")
    }
    return result
  }

  /// Renders the envelope's current-turn content as Gemini parts. Audio is appended by the caller.
  private func geminiUserParts(from envelope: DictatePromptEnvelope) -> [GeminiChatRequest.GeminiChatPart] {
    var parts: [GeminiChatRequest.GeminiChatPart] = []
    if let screenshot = envelope.screenshot {
      parts.append(GeminiChatRequest.GeminiChatPart(
        text: envelope.screenshotLabel, inlineData: nil, fileData: nil, url: nil))
      parts.append(GeminiChatRequest.GeminiChatPart(
        text: nil,
        inlineData: GeminiChatRequest.GeminiInlineData(
          mimeType: "image/jpeg", data: screenshot.base64EncodedString()),
        fileData: nil,
        url: nil))
    }
    if let fieldBlock = envelope.fieldBlock {
      parts.append(GeminiChatRequest.GeminiChatPart(
        text: fieldBlock, inlineData: nil, fileData: nil, url: nil))
    }
    if let selectionBlock = envelope.selectionBlock {
      parts.append(GeminiChatRequest.GeminiChatPart(
        text: selectionBlock, inlineData: nil, fileData: nil, url: nil))
    }
    return parts
  }

  /// Renders the envelope's current-turn content as OpenAI content parts. Audio is appended by the
  /// caller. Replaces the hand-written history mapping that lived in the OpenAI path (R20).
  private func openAIUserContent(from envelope: DictatePromptEnvelope) -> [[String: Any]] {
    var content: [[String: Any]] = []
    if let screenshot = envelope.screenshot {
      content.append(["type": "text", "text": envelope.screenshotLabel])
      content.append([
        "type": "image_url",
        "image_url": ["url": "data:image/jpeg;base64,\(screenshot.base64EncodedString())"],
      ])
    }
    if let fieldBlock = envelope.fieldBlock {
      content.append(["type": "text", "text": fieldBlock])
    }
    if let selectionBlock = envelope.selectionBlock {
      content.append(["type": "text", "text": selectionBlock])
    }
    return content
  }

  /// Generation config for a Gemini Dictate Prompt request. Nil when the model has no thinking
  /// level, so that request stays without a `generationConfig`. `thinkingBudget` is never set:
  /// 3.x models ignore it and can leak reasoning-channel tokens when it is sent.
  static func dictatePromptGenerationConfig(
    for model: PromptModel
  ) -> GeminiChatRequest.GeminiGenerationConfig? {
    guard let level = model.dictatePromptThinkingLevel else { return nil }
    return GeminiChatRequest.GeminiGenerationConfig(
      responseModalities: nil,
      speechConfig: nil,
      thinkingConfig: .init(thinkingLevel: level, thinkingBudget: nil))
  }

  /// Performs a Gemini Dictate Prompt request: prepends history, appends the caller-built
  /// user-turn parts, attaches the system instruction, sends the request with retry, and
  /// extracts + normalizes the text response.
  private func performGeminiPromptRequest(
    model: PromptModel,
    history historyContents: [GeminiChatRequest.GeminiChatContent],
    userParts: [GeminiChatRequest.GeminiChatPart],
    systemPrompt: String,
    credential: GeminiCredential,
    logPrefix: String,
    audioDurationSeconds: Double?
  ) async throws -> String {
    guard let transcriptionModel = model.asTranscriptionModel else {
      throw TranscriptionError.networkError(String(localized: "Selected model is not a Gemini model"))
    }
    let endpoint = transcriptionModel.apiEndpoint
    DebugLogger.log("\(logPrefix): Using model: \(model.displayName) (\(model.rawValue))")
    DebugLogger.log("\(logPrefix): Using endpoint: \(endpoint)")

    var request = try geminiClient.createRequest(endpoint: endpoint, credential: credential)

    var contents: [GeminiChatRequest.GeminiChatContent] = historyContents
    contents.append(GeminiChatRequest.GeminiChatContent(role: "user", parts: userParts))

    let systemInstruction = GeminiChatRequest.GeminiSystemInstruction(
      parts: [GeminiChatRequest.GeminiSystemPart(text: systemPrompt)]
    )
    let chatRequest = GeminiChatRequest(
      contents: contents,
      systemInstruction: systemInstruction,
      tools: nil,
      generationConfig: Self.dictatePromptGenerationConfig(for: model),
      model: nil
    )
    request.httpBody = try JSONEncoder().encode(chatRequest)

    let result = try await geminiClient.performRequest(
      request,
      responseType: GeminiChatResponse.self,
      mode: logPrefix,
      origin: .prompt,
      withRetry: true
    )

    guard !result.candidates.isEmpty else {
      throw TranscriptionError.networkError(String(localized: "No candidates in Gemini response"))
    }

    let partTexts = Self.dictatePromptPartTexts(from: result)
    noteRequestTrace(
      rawOutput: partTexts.joined(),
      audioDurationSeconds: audioDurationSeconds,
      prompt: systemPrompt)
    let textContent = Self.cleanedDictatePromptText(parts: partTexts)

    let normalizedText = PromptReplyCleanup.normalize(textContent)
    try PromptReplyCleanup.validate(normalizedText, mode: logPrefix)
    return normalizedText
  }

  /// The pasted text of a classic Gemini Dictate Prompt response: thought parts skipped, a leaked
  /// English planning block dropped, then any leaked `start_thought` … `end_thought` block stripped.
  nonisolated static func dictatePromptPartTexts(from response: GeminiChatResponse) -> [String] {
    guard let candidate = response.candidates.first else { return [] }
    var parts: [String] = []
    for part in candidate.content.parts where part.thought != true {
      if let text = part.text { parts.append(text) }
    }
    return parts
  }

  /// Pasted Dictate Prompt text. One function for the classic response parts and for an agent
  /// reply (`DictatePromptAgent.run`): drop a leaked planning block, then a leaked thought block.
  nonisolated static func cleanedDictatePromptText(parts: [String]) -> String {
    LeakedThoughtStrip.strip(LeakedPlanningStrip.strip(parts: parts))
  }

  nonisolated static func dictatePromptText(from response: GeminiChatResponse) -> String {
    cleanedDictatePromptText(parts: dictatePromptPartTexts(from: response))
  }

  // MARK: - Dictate Prompt: shared tail

  /// Where a Dictate Prompt path gets the user's spoken instruction for the history record.
  /// The two cases are mutually exclusive by construction, so no path can accidentally supply
  /// both or neither.
  private enum PromptInstructionSource {
    /// Gemini / OpenAI: transcribed in parallel with the main request, resolved with a timeout.
    case parallelTranscription(Task<String, Never>)
    /// Local: the instruction was transcribed up front, so it is already in hand.
    case known(String)
  }

  /// The tail every Dictate Prompt path shares once it holds the model's answer: resolve the
  /// instruction, append the turn to the conversation history, log the interaction, and report
  /// success. Keeping it in one place means the history record and the interaction log can't
  /// drift apart per provider — they did before, and only the Gemini path's version was ever
  /// checked when either changed.
  ///
  /// Throws `TranscriptionError.noSpeechDetected` when the spoken instruction is only a filler
  /// ("Mhm.", a lone "0"). The model has already answered; the throw stops that guess from being
  /// pasted. A quick action's text is typed and a template turn formats its selection, so neither
  /// is judged. No speech from the history transcription (`noSpokenInstructionMarker`) is a
  /// filler, so this throws before the turn is logged. The timeout placeholder is not a filler.
  /// Throws `TranscriptionError.noSelectedText` when a compose turn's instruction is only a bare
  /// edit command. The model has already answered by then; the throw is what stops the invented
  /// text from being pasted. A timed-out history transcription (`voiceInstructionPlaceholder`)
  /// is not an instruction we can judge, so it never trips the guard.
  private func recordPromptTurn(
    normalizedText: String,
    instruction: PromptInstructionSource,
    mode: PromptMode,
    clipboardContext: String?,
    model: String,
    envelope: DictatePromptEnvelope,
    logPrefix: String,
    promptStarted: ContinuousClock.Instant,
    providerLabel: String,
    loadMs: Int?,
    audioURL: URL
  ) async throws {
    let userInstruction: String
    switch instruction {
    case .known(let text):
      userInstruction = text
    case .parallelTranscription(let task):
      // Budget the wait so a slow second transcription never holds up the paste.
      let result = await awaitWithTimeout(task, timeoutSeconds: 10)
      if result == nil {
        DebugLogger.logWarning("\(logPrefix): History transcription timed out, using placeholder")
      }
      userInstruction = result ?? Self.voiceInstructionPlaceholder
    }

    // "Mhm.", "Äh." or a lone "0" (a breath) is not an instruction. The model would still edit
    // the selection on a guess, so paste nothing. With or without a selection. A quick action's
    // text is typed; only the edit quick action is flagged on this service.
    if DictatePromptSelectionDecision.refusesFillerOnlyInstruction(
      instruction: userInstruction, isQuickAction: promptIsEditQuickAction,
      isTemplateTurn: promptTurnKind.isTemplate)
    {
      DebugLogger.logWarning("\(logPrefix): Instruction was only a filler — not pasting")
      ContextLogger.shared.logSignal(
        .promptNoSelection, mode: InteractionMode.prompt.rawValue,
        detail: ["reason": "fillerOnlyInstruction"])
      throw TranscriptionError.noSpeechDetected
    }

    // Nothing selected and the user only said "Korrigiere" / "Rephrase this": the model fills
    // in a document that was never there. A prompt rule did not stop that, so refuse here.
    // A screenshot is the selection in screenshot mode, and the timeout placeholder is not
    // evidence the user asked for an edit.
    if DictatePromptSelectionDecision.refusesEditWithoutSelection(
      hasSelection: clipboardContext != nil, hadScreenshot: envelope.hadScreenshot,
      instruction: userInstruction, isEditQuickAction: promptIsEditQuickAction,
      isTemplateTurn: promptTurnKind.isTemplate)
    {
      DebugLogger.logWarning(
        "\(logPrefix): Edit command with nothing selected — not pasting invented text")
      ContextLogger.shared.logSignal(
        .promptNoSelection, mode: InteractionMode.prompt.rawValue, detail: ["reason": "bareEditCommandBlocked"])
      throw TranscriptionError.noSelectedText
    }

    // Leaked reasoning or a runaway reply is never pasted over the selection. The placeholder is
    // not the user's instruction, so it must not size the length cap.
    let replyVerdict = PromptReplyGuard.verdict(
      reply: normalizedText, selectedText: clipboardContext,
      instruction: userInstruction == Self.voiceInstructionPlaceholder ? nil : userInstruction)
    if replyVerdict != .ok {
      DebugLogger.logWarning(
        "\(logPrefix): Reply withheld (\(replyVerdict)): \(normalizedText.count) chars, "
          + "selection \(clipboardContext?.count ?? 0) chars, instruction \(userInstruction.count) chars")
      throw TranscriptionError.promptReplyRejected
    }

    let latencyMs = Self.milliseconds(since: promptStarted)
    // What the model was given, for the problem report. A timeout leaves the placeholder, which
    // is not an instruction the user spoke, so the report omits that line.
    let spoken = userInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
    lastPromptSelectedText = clipboardContext
    lastPromptSelectionCaptured = clipboardContext != nil
    lastPromptUserInstruction = (spoken.isEmpty || spoken == Self.voiceInstructionPlaceholder)
      ? nil
      : spoken
    // Offline Mode never replays earlier turns (see the history guard above), so recording them
    // would only keep a patient's selection and reply in memory for no purpose. A template turn
    // is not recorded either: its history would be another patient's note in the same format.
    if Self.recordsPromptHistory(
      turnKind: promptTurnKind, offlineMode: OfflineMode.isEnabled, outputIsSpoken: promptOutputIsSpoken)
    {
      PromptConversationHistory.shared.append(
        mode: mode,
        selectedText: clipboardContext,
        userInstruction: userInstruction,
        modelResponse: normalizedText
      )
    }
    LastResultStore.shared.recordPrompt(.init(
      ts: Date(),
      instruction: userInstruction,
      selectedText: clipboardContext,
      response: normalizedText,
      model: model,
      provider: providerLabel,
      hadScreenshot: envelope.hadScreenshot,
      fieldContextChars: envelope.fieldContextChars, historyTurns: envelope.historyTurns))
    ContextLogger.shared.logPrompt(
      mode: mode,
      selectedText: clipboardContext,
      userInstruction: userInstruction,
      modelResponse: normalizedText,
      model: model,
      hadScreenshot: envelope.hadScreenshot,
      latencyMs: latencyMs,
      provider: providerLabel,
      loadMs: loadMs,
      template: promptTurnKind.templateLogName,
      fieldContextChars: envelope.fieldContextChars,
      historyTurns: envelope.historyTurns,
      durationMs: AudioDuration.milliseconds(audioURL)
    )
    DebugLogger.logSuccess("\(logPrefix): Completed successfully (\(normalizedText.count) chars)")
    // The append is queued; refresh runs behind it on the same queue so the new row is on disk.
    ContextLogger.shared.performAfterInteractionWrites {
      QuickActionStore.shared.refresh()
    }
  }

  // MARK: - Gemini Prompt Mode
  /// Spawns a parallel `Task` that transcribes the recording for the chat-history record,
  /// running alongside the main Dictate Prompt request so it adds no latency. No speech
  /// returns `noSpokenInstructionMarker` so the filler guard can refuse the paste. Every other
  /// failure falls back to `voiceInstructionPlaceholder` instead of throwing. Callers
  /// `defer { .cancel() }` it so the second API call is dropped if the main request throws first.
  private func transcribeForHistoryInParallel(
    logPrefix: String,
    audioURL: URL,
    _ transcribe: @escaping () async throws -> String
  ) -> Task<String, Never> {
    Task<String, Never> {
      do {
        let text = try await NoSpeechContext.run(.promptHistory, audioURL: audioURL) { try await transcribe() }
        DebugLogger.log("\(logPrefix): Transcribed voice instruction for history \(DebugLogger.redacted(text))")
        return text
      } catch TranscriptionError.noSpeechDetected {
        DebugLogger.logWarning("\(logPrefix): Instruction had no speech")
        return Self.noSpokenInstructionMarker
      } catch {
        DebugLogger.logWarning("\(logPrefix): Failed to transcribe instruction for history: \(error.logDescription)")
        return Self.voiceInstructionPlaceholder
      }
    }
  }

  private func executePromptWithGemini(
    audioURL: URL,
    clipboardContext: String?,
    mode: PromptMode,
    model: PromptModel,
    textInstruction: String? = nil,
    promptStarted: ContinuousClock.Instant,
    providerLabel: String,
    fieldContext: FocusedFieldSnapshot? = nil,
    fieldAllowsWindowImage: Bool = true
  ) async throws -> String {
    guard let credential = await credentialProvider.getCredential() else {
      throw TranscriptionError.noGoogleAPIKey
    }

    DebugLogger.log("PROMPT-MODE-GEMINI: Starting execution")

    // Run transcription for history in parallel with main prompt (no extra latency).
    // A quick action already has the instruction as text, so it never starts this call.
    var transcriptionTask: Task<String, Never>?
    defer { transcriptionTask?.cancel() }
    if textInstruction == nil, !omitsSilentAudio(selection: clipboardContext) {
      transcriptionTask = transcribeForHistoryInParallel(logPrefix: "PROMPT-MODE-GEMINI", audioURL: audioURL) {
        try await self.transcribeAudioForHistory(audioURL: audioURL, credential: credential)
      }
    }

    let envelope = try await buildPromptEnvelope(
      mode: mode,
      clipboardContext: clipboardContext,
      modelAcceptsImages: true,
      supportsScreenshot: true,
      usesScreenshotSelection: promptUsesScreenshotSelection,
      fieldContext: fieldContext,
      fieldAllowsWindowImage: fieldAllowsWindowImage,
      logPrefix: "PROMPT-MODE-GEMINI")
    var userParts = geminiUserParts(from: envelope)
    let historyContents = Self.promptHistoryContents(
      mode: mode,
      isComposeTurn: Self.isComposeTurn(
        usesScreenshotSelection: promptUsesScreenshotSelection,
        selectedText: clipboardContext),
      turnKind: promptTurnKind)

    if let textInstruction {
      userParts.append(GeminiChatRequest.GeminiChatPart(
        text: "\(AppConstants.voiceInstructionLabel)\n\(textInstruction)",
        inlineData: nil, fileData: nil, url: nil))
    } else if omitsSilentAudio(selection: clipboardContext) {
      DebugLogger.log(
        "PROMPT-MODE-GEMINI: Template turn with a selection — silent recording formats the selection")
    } else {
      if Self.additionalDictationHeader(
        turnKind: promptTurnKind, hasSelection: clipboardContext != nil) != nil {
        userParts.append(GeminiChatRequest.GeminiChatPart(
          text: Self.templateDictationHeader, inlineData: nil, fileData: nil, url: nil))
      }
      // Audio goes after context so the model has the surrounding intent before processing speech.
      let audioSize = getAudioFileSize(at: audioURL)
      if audioSize > AppConstants.maxFileSizeBytes {
        let mimeType = geminiClient.getMimeType(for: audioURL.pathExtension.lowercased())
        let fileURI = try await geminiClient.uploadFile(audioURL: audioURL, credential: credential)
        userParts.append(GeminiChatRequest.GeminiChatPart(
          text: nil,
          inlineData: nil,
          fileData: GeminiChatRequest.GeminiFileData(fileUri: fileURI, mimeType: mimeType),
          url: nil
        ))
      } else {
        let (audioData, mimeType) = try AudioTranscoder.payload(for: audioURL) { ext in
          geminiClient.getMimeType(for: ext)
        }
        userParts.append(GeminiChatRequest.GeminiChatPart(
          text: nil,
          inlineData: GeminiChatRequest.GeminiInlineData(mimeType: mimeType, data: audioData.base64EncodedString()),
          fileData: nil,
          url: nil
        ))
      }
    }

    // With a connected integration, run on the chat's agent core so the instruction can look
    // things up (read-only). Otherwise the single request below, unchanged.
    let agentTools = Self.agentTools(await DictatePromptAgent.availableTools(), for: promptTurnKind)
    var normalizedText: String
    if !agentTools.isEmpty {
      // Encoded here, off the main actor: the inline audio can be megabytes of base64.
      let contents = try DictatePromptAgent.makeContents(
        history: historyContents,
        userParts: userParts)
      let systemPrompt = envelope.systemPrompt
      // Same 60 s budget as the classic request: the streaming path's own stall timers would let
      // a stuck Dictate Prompt hang for minutes.
      let raw = try await WallClockDeadline.run(seconds: NetworkDeadline.transcriptionRequestTimeout) {
        try await DictatePromptAgent.run(
          provider: LLMProviderFactory.provider(for: model),
          requestModel: model.rawValue,
          contents: contents,
          systemPrompt: systemPrompt,
          tools: agentTools,
          logPrefix: "PROMPT-MODE-GEMINI")
      }
      noteRequestTrace(
        rawOutput: raw,
        audioDurationSeconds: getAudioDuration(url: audioURL),
        prompt: systemPrompt)
      normalizedText = applyingDashBackstop(
        PromptReplyCleanup.normalize(Self.cleanedDictatePromptText(parts: [raw])), selection: clipboardContext)
      try PromptReplyCleanup.validate(normalizedText, mode: "PROMPT-MODE-GEMINI")
    } else {
      normalizedText = try await performGeminiPromptRequest(
        model: model,
        history: historyContents,
        userParts: userParts,
        systemPrompt: envelope.systemPrompt,
        credential: credential,
        logPrefix: "PROMPT-MODE-GEMINI",
        audioDurationSeconds: getAudioDuration(url: audioURL)
      )
      normalizedText = applyingDashBackstop(normalizedText, selection: clipboardContext)
    }

    let instructionSource: PromptInstructionSource
    if let textInstruction {
      instructionSource = .known(textInstruction)
    } else if let transcriptionTask {
      instructionSource = .parallelTranscription(transcriptionTask)
    } else {
      instructionSource = .known(Self.voiceInstructionPlaceholder)
    }
    try await recordPromptTurn(
      normalizedText: normalizedText,
      instruction: instructionSource,
      mode: mode,
      clipboardContext: clipboardContext,
      model: model.rawValue,
      envelope: envelope,
      logPrefix: "PROMPT-MODE-GEMINI",
      promptStarted: promptStarted,
      providerLabel: providerLabel,
      loadMs: nil, audioURL: audioURL)
    return normalizedText
  }

  // MARK: - OpenAI Prompt Mode

  /// Dictate Prompt via OpenAI's Chat Completions API with an inline `input_audio` content
  /// part. Mirrors the Gemini flow: system prompt + optional screenshot + clipboard context +
  /// audio, all in one request. Non-streaming, single-shot response.
  /// Reference: https://platform.openai.com/docs/guides/audio
  private func executePromptWithOpenAI(
    audioURL: URL,
    clipboardContext: String?,
    mode: PromptMode,
    model: PromptModel,
    textInstruction: String? = nil,
    promptStarted: ContinuousClock.Instant,
    providerLabel: String,
    fieldContext: FocusedFieldSnapshot? = nil,
    fieldAllowsWindowImage: Bool = true
  ) async throws -> String {
    let apiKey = try ProviderCredentials.require(.openAI)

    DebugLogger.log("PROMPT-MODE-OPENAI: Starting execution model=\(model.rawValue)")

    // Run transcription for history in parallel (mirrors the Gemini path). Uses the cheap
    // gpt-4o-mini-transcribe so it doesn't require a Gemini key. A quick action already
    // has the instruction as text, so it never starts this call.
    var transcriptionTask: Task<String, Never>?
    defer { transcriptionTask?.cancel() }
    if textInstruction == nil, !omitsSilentAudio(selection: clipboardContext) {
      transcriptionTask = transcribeForHistoryInParallel(logPrefix: "PROMPT-MODE-OPENAI", audioURL: audioURL) {
        try await SpeechService.$suppressRequestTrace.withValue(true) {
          try await self.transcribeWithOpenAI(audioURL: audioURL, modelID: "gpt-4o-mini-transcribe")
        }
      }
    }

    // gpt-4o-audio-preview is audio-only and rejects image_url content parts with HTTP 400
    // ("This model does not support image_url content."), so the envelope is told what this model
    // can take and drops or rejects the screenshot accordingly.
    let envelope = try await buildPromptEnvelope(
      mode: mode,
      clipboardContext: clipboardContext,
      modelAcceptsImages: model.supportsImageInput,
      supportsScreenshot: true,
      usesScreenshotSelection: promptUsesScreenshotSelection,
      fieldContext: fieldContext,
      fieldAllowsWindowImage: fieldAllowsWindowImage,
      logPrefix: "PROMPT-MODE-OPENAI")
    var userContent = openAIUserContent(from: envelope)
    // Kept for the agent path, which builds its own request from the same ingredients.
    var audioPayload: (base64: String, format: String)?

    if let textInstruction {
      userContent.append([
        "type": "text",
        "text": "\(AppConstants.voiceInstructionLabel)\n\(textInstruction)",
      ])
    } else if omitsSilentAudio(selection: clipboardContext) {
      DebugLogger.log(
        "PROMPT-MODE-OPENAI: Template turn with a selection — silent recording formats the selection")
    } else {
      if Self.additionalDictationHeader(
        turnKind: promptTurnKind, hasSelection: clipboardContext != nil) != nil {
        userContent.append(["type": "text", "text": Self.templateDictationHeader])
      }
      // OpenAI's Chat Completions API embeds audio inline (base64). Reject oversized audio up
      // front with an actionable error — Gemini falls back to the Files API for >20 MB inputs,
      // but OpenAI's audio-preview endpoint has no equivalent here, so the request would simply
      // fail with a body-size error after a long upload.
      let audioFileSize = (try? FileManager.default.attributesOfItem(atPath: audioURL.path)[.size] as? Int) ?? 0
      if audioFileSize > AppConstants.maxFileSizeBytes {
        let sizeMB = Double(audioFileSize) / 1_048_576.0
        let limitMB = Double(AppConstants.maxFileSizeBytes) / 1_048_576.0
        DebugLogger.logError("PROMPT-MODE-OPENAI: Audio too large (\(String(format: "%.1f", sizeMB)) MB > \(String(format: "%.1f", limitMB)) MB limit)")
        let sizeText = String(format: "%.1f", sizeMB)
        let limitText = String(format: "%.1f", limitMB)
        throw TranscriptionError.fileError(String(localized: "Audio is too long for OpenAI Dictate Prompt (\(sizeText) MB > \(limitText) MB limit). Switch to a Gemini Dictate Prompt model for longer recordings."))
      }

      let audioData: Data
      do {
        audioData = try Data(contentsOf: audioURL)
      } catch {
        throw TranscriptionError.networkError(String(localized: "Could not read audio file: \(error.localizedDescription)"))
      }
      let fileExtension = audioURL.pathExtension.lowercased()
      let audioFormat = OpenAIChatProvider.openAIAudioFormat(forExtension: fileExtension)
      let base64Audio = audioData.base64EncodedString()
      audioPayload = (base64Audio, audioFormat)
      userContent.append([
        "type": "input_audio",
        "input_audio": [
          "data": base64Audio,
          "format": audioFormat,
        ] as [String: Any],
      ])
    }

    // With a connected integration, run on the chat's agent core (read-only lookups). The same
    // ingredients go in the Gemini-shaped contents `OpenAIChatProvider` converts to Chat Completions:
    // `inline_data` audio becomes `input_audio`, the screenshot `image_url`.
    // GPT-Audio rejects any request whose input carries no audio ("This model requires that either
    // input content or output modality contain audio"), and a quick action sends none — its
    // instruction is already text. So a quick action runs on the cheap text model instead, same
    // key: faster and cheaper than the audio model, and nothing for it to mishear.
    let requestModel = audioPayload == nil ? Self.openAIQuickActionModel : model
    if requestModel != model {
      if omitsSilentAudio(selection: clipboardContext) {
        DebugLogger.log(
          "PROMPT-MODE-OPENAI: Template turn with a selection — formatting on \(requestModel.rawValue)")
      } else {
        DebugLogger.log("PROMPT-MODE-OPENAI: Quick action — using \(requestModel.rawValue) (\(model.rawValue) needs audio)")
      }
    }
    let rawText: String
    let agentTools = Self.agentTools(await DictatePromptAgent.availableTools(), for: promptTurnKind)
    if !agentTools.isEmpty {
      var parts: [[String: Any]] = []
      if let screenshot = envelope.screenshot {
        parts.append(["text": envelope.screenshotLabel])
        parts.append(["inline_data": ["mime_type": "image/jpeg", "data": screenshot.base64EncodedString()]])
      }
      if let fieldBlock = envelope.fieldBlock {
        parts.append(["text": fieldBlock])
      }
      if let selectionBlock = envelope.selectionBlock {
        parts.append(["text": selectionBlock])
      }
      if let textInstruction {
        parts.append(["text": "\(AppConstants.voiceInstructionLabel)\n\(textInstruction)"])
      } else if let audioPayload {
        if Self.additionalDictationHeader(
          turnKind: promptTurnKind, hasSelection: clipboardContext != nil) != nil {
          parts.append(["text": Self.templateDictationHeader])
        }
        let mime = audioPayload.format == "mp3" ? "audio/mpeg" : "audio/wav"
        parts.append(["inline_data": ["mime_type": mime, "data": audioPayload.base64]])
      }
      var contents: [[String: Any]] = envelope.history.map {
        ["role": $0.isUser ? "user" : "model", "parts": [["text": $0.text]]]
      }
      contents.append(["role": "user", "parts": parts])
      let systemPrompt = envelope.systemPrompt
      rawText = try await WallClockDeadline.run(seconds: NetworkDeadline.transcriptionRequestTimeout) {
        try await DictatePromptAgent.run(
          provider: LLMProviderFactory.provider(for: requestModel),
          requestModel: requestModel.rawValue,
          contents: contents,
          systemPrompt: systemPrompt,
          tools: agentTools,
          logPrefix: "PROMPT-MODE-OPENAI")
      }
    } else {
      rawText = try await performOpenAIPromptRequest(
        model: requestModel, systemPrompt: envelope.systemPrompt,
        history: envelope.history, userContent: userContent, apiKey: apiKey)
    }

    noteRequestTrace(
      rawOutput: rawText,
      audioDurationSeconds: getAudioDuration(url: audioURL),
      prompt: envelope.systemPrompt)
    // gpt-audio-1.5 sometimes answers an edit instruction with a JSON edit object rather than the
    // edited text. Unwrap it before anything else touches the string, or the JSON is what the user
    // pastes. No-op for the plain-text replies that are the norm.
    let unwrappedText = PromptReplyCleanup.unwrappingJSONEditResponse(
      rawText, selectedText: clipboardContext)
    let normalizedText = applyingDashBackstop(
      PromptReplyCleanup.normalize(Self.cleanedDictatePromptText(parts: [unwrappedText])),
      selection: clipboardContext)
    try PromptReplyCleanup.validate(normalizedText, mode: "PROMPT-MODE-OPENAI")

    let instructionSource: PromptInstructionSource
    if let textInstruction {
      instructionSource = .known(textInstruction)
    } else if let transcriptionTask {
      instructionSource = .parallelTranscription(transcriptionTask)
    } else {
      instructionSource = .known(Self.voiceInstructionPlaceholder)
    }
    try await recordPromptTurn(
      normalizedText: normalizedText,
      instruction: instructionSource,
      mode: mode,
      clipboardContext: clipboardContext,
      model: requestModel.rawValue,
      envelope: envelope,
      logPrefix: "PROMPT-MODE-OPENAI",
      promptStarted: promptStarted,
      providerLabel: providerLabel,
      loadMs: nil, audioURL: audioURL)
    return normalizedText
  }

  /// Text model for OpenAI Dictate Prompt quick actions (no recording to send). The cheapest
  /// current GPT tier — a quick action is a short, fixed rewrite instruction.
  static let openAIQuickActionModel: PromptModel = .openaiGPT6Luna

  /// The classic single Chat Completions request for OpenAI Dictate Prompt, used when no tools are
  /// available. Returns the model's raw text. Internal for the live test.
  func performOpenAIPromptRequest(
    model: PromptModel,
    systemPrompt: String,
    history: [PromptHistoryTurn],
    userContent: [[String: Any]],
    apiKey: String
  ) async throws -> String {
    // Assemble messages: system → history → current user turn.
    var messages: [[String: Any]] = [["role": "system", "content": systemPrompt]]
    messages.append(contentsOf: history.map {
      ["role": $0.isUser ? "user" : "assistant", "content": $0.text]
    })
    messages.append(["role": "user", "content": userContent])

    var body: [String: Any] = [
      "model": model.rawValue,
      "messages": messages,
    ]
    // Only the audio model takes `modalities`; text models reject it ("Unknown parameter").
    if model.supportsDirectAudioInput {
      body["modalities"] = ["text"]
    }

    guard let endpointURL = URL(string: "https://api.openai.com/v1/chat/completions") else {
      throw TranscriptionError.networkError(String(localized: "Invalid OpenAI endpoint URL"))
    }
    var request = URLRequest(url: endpointURL)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
    request.timeoutInterval = Constants.resourceTimeout
    request.httpBody = try JSONSerialization.data(withJSONObject: body)

    // Auto-retry on 429 with exponential backoff, matching the Gemini path (which gets this
    // for free via GeminiAPIClient.performRequest(withRetry: true)). Short rate-limit spikes
    // are common on busy keys; surfacing them immediately to the user is unnecessary churn.
    let (data, http) = try await Self.performWithRetryOn429(
      request: request,
      session: makeTranscriptionURLSession(),
      logPrefix: "PROMPT-MODE-OPENAI"
    )
    if http.statusCode < 200 || http.statusCode >= 300 {
      let bodyString = String(data: data, encoding: .utf8) ?? ""
      DebugLogger.logError("PROMPT-MODE-OPENAI: HTTP \(http.statusCode): \(bodyString.prefix(500))")
      switch http.statusCode {
      case 401:
        throw TranscriptionError.invalidAPIKey
      case 429:
        // "No credit on the API account" arrives as 429 insufficient_quota — a billing
        // problem, not a rate limit (same mapping as the transcription path).
        if bodyString.contains("insufficient_quota") {
          throw TranscriptionError.billingRequired(topUpURL: TranscriptionError.openAIBillingURL)
        }
        throw TranscriptionError.rateLimited(retryAfter: nil)
      default:
        throw TranscriptionError.serverError(http.statusCode)
      }
    }

    guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          let choices = json["choices"] as? [[String: Any]],
          let firstChoice = choices.first,
          let message = firstChoice["message"] as? [String: Any] else {
      throw TranscriptionError.networkError(String(localized: "Unexpected OpenAI response shape"))
    }

    // The audio-preview model returns plain string content for text-only output.
    let rawText: String
    if let str = message["content"] as? String {
      rawText = str
    } else if let arr = message["content"] as? [[String: Any]] {
      rawText = arr.compactMap { $0["text"] as? String }.joined()
    } else {
      throw TranscriptionError.networkError("OpenAI returned no text content")
    }

    return rawText
  }

  // MARK: - Local Prompt Mode

  /// Dictate Prompt for a text-only model. Three shapes share this path:
  ///   - a local OpenAI-compatible server (Ollama / LM Studio),
  ///   - an in-process MLX model, and
  ///   - the user's own OpenAI-compatible endpoint (the same base URL as Chat).
  /// None of them accept audio, so this runs a two-step flow:
  ///   1. transcribe the spoken instruction — the selected Dictate model for the local and MLX
  ///      shapes (pick offline Whisper there for a fully-offline experience), or the shared
  ///      custom endpoint for that shape — then
  ///   2. send `system prompt + clipboard context + instruction` to the model and collect
  ///      the rewritten text via the streaming provider.
  /// No screenshot/image is sent (these models are text-only).
  private func executePromptWithLocal(
    audioURL: URL,
    clipboardContext: String?,
    mode: PromptMode,
    model: PromptModel,
    textInstruction: String? = nil,
    promptStarted: ContinuousClock.Instant,
    providerLabel: String,
    fieldContext: FocusedFieldSnapshot? = nil,
    fieldAllowsWindowImage: Bool = true
  ) async throws -> String {
    // Three shapes share this path. MLX takes the picker's rawValue and resolves the weights
    // itself. A local server takes the tag the user typed. The custom endpoint sends the sentinel
    // rawValue; `OpenAIChatProvider` resolves it to `OpenAIChatPreferences.modelID`. Everything
    // after the transcription step is identical, which is why there is no second copy of this function.
    let useMLX = model.provider == .localMLX
    let useCustom = model.provider == .customOpenAI
    let requestModel: String
    let modelLabel: String
    let providerTag: String
    if useCustom {
      requestModel = model.rawValue
      modelLabel = OpenAIChatPreferences.modelID
      providerTag = "custom"
    } else if useMLX {
      requestModel = model.rawValue
      modelLabel = model.localMLXModelType?.huggingFaceID ?? model.rawValue
      providerTag = "mlx"
    } else {
      requestModel = LocalLLMPreferences.modelID
      modelLabel = requestModel
      providerTag = "local"
    }
    let endpointLog = useCustom
      ? OpenAIChatPreferences.chatCompletionsURL
      : LocalLLMPreferences.chatCompletionsURL
    DebugLogger.log(
      useMLX
        ? "PROMPT-MODE-LOCAL: Starting execution provider=mlx model=\(modelLabel)"
        : "PROMPT-MODE-LOCAL: Starting execution endpoint=\(endpointLog) model=\(modelLabel)")

    // The local path is two local models in series, and until these timings existed there was no
    // way to tell which of them the user was actually waiting on.
    let startTime = CFAbsoluteTimeGetCurrent()

    // Step 1: the spoken instruction. A quick action already has it as text, so the
    // recording is never transcribed. The custom endpoint transcribes on the shared server;
    // local and MLX use `performTranscription` directly so we don't disturb the
    // `currentTranscriptionTask` slot that the public `transcribe` entry point manages.
    let instruction: String
    let transcriptionTime: CFAbsoluteTime
    // Set when the instruction came from an offline engine; the reply then gets the same layout
    // pass (see `applyingSpokenLayout`).
    var spokenOffline = false
    if omitsSilentAudio(selection: clipboardContext) {
      instruction = ""
      transcriptionTime = 0
      DebugLogger.log(
        "PROMPT-MODE-LOCAL: Template turn with a selection — silent recording formats the selection")
    } else if let textInstruction {
      instruction = textInstruction
      transcriptionTime = 0
      DebugLogger.log("PROMPT-MODE-LOCAL: Using text instruction (\(instruction.count) chars)")
    } else {
      // The same trailing glossary-echo strip and rejected-spelling correction the normal
      // dictation path applies (`transcribe`), so a glossary list tacked on after the
      // instruction, or a term the user struck from the Glossary, cannot come back through
      // Dictate Prompt.
      let spoken: String
      if useCustom {
        guard CustomEndpointPreferences.isTranscriptionConfigured else {
          throw TranscriptionError.networkError(CustomEndpointPreferences.transcriptionNotConfiguredMessage)
        }
        spoken = try await SpeechService.$suppressRequestTrace.withValue(true) {
          try await self.transcribeWithSelfHostedEndpoint(audioURL: audioURL)
        }
        // The shared endpoint is a server, not an offline engine, so the reply does not get the
        // spoken-layout pass.
        spokenOffline = false
      } else {
        spoken = try await SpeechService.$suppressRequestTrace.withValue(true) {
          try await self.performTranscription(audioURL: audioURL)
        }
        // Offline engines write "Doppelpunkt" / "neuer Absatz" out as words; the dictated note that
        // feeds the local model should arrive with the layout the user spoke.
        spokenOffline = TranscriptionModel.loadSelected().isOffline
      }
      let stripped =
        Self.canEchoGlossary(TranscriptionModel.loadSelected())
        ? TextProcessingUtility.strippingTrailingGlossaryEcho(
          spoken,
          glossaryTerms: glossaryTermsForEchoCheck(),
          mode: "DICTATE-PROMPT")
        : spoken
      if stripped != spoken {
        noteEchoStrip(original: spoken, stripped: stripped)
        ContextLogger.shared.logSignal(.glossaryEchoRemoved, mode: "prompt")
      }
      let transcript = await correctingRejectedSpellings(in: stripped)
      var heard = (spokenOffline ? SpokenPunctuation.apply(to: transcript) : transcript)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      // A template turn's dictation is content, not a command, so neither check applies to it.
      if !heard.isEmpty, !promptTurnKind.isTemplate {
        if PromptInstructionGuard.isNotUnderstood(heard) {
          DebugLogger.logWarning(
            "PROMPT-MODE-LOCAL: Transcribed instruction (\(heard.count) chars) is not an instruction — not calling the model")
          ContextLogger.shared.logSignal(
            .promptNoSelection, mode: InteractionMode.prompt.rawValue,
            detail: ["reason": "instructionNotUnderstood"])
          throw TranscriptionError.instructionNotUnderstood
        }
        if let snapped = PromptInstructionGuard.snapped(
          heard, savedPrompts: QuickActionStore.storedCustomTexts()), snapped != heard
        {
          DebugLogger.log("PROMPT-MODE-LOCAL: Transcribed instruction snapped to a saved quick prompt")
          heard = snapped
        }
      }
      instruction = heard
      transcriptionTime = CFAbsoluteTimeGetCurrent() - startTime
      if instruction.isEmpty {
        // Nothing left after transcription (e.g. only "Punkt" spoken): a miss, not a network error —
        // the offline practice must not be told to check its internet connection. A template turn
        // that already has a selection is the exception: the selection is the content.
        guard Self.acceptsEmptyTranscript(turnKind: promptTurnKind, selection: clipboardContext) else {
          throw TranscriptionError.noSpeechDetected
        }
        DebugLogger.log(
          "PROMPT-MODE-LOCAL: Template turn with a selection — empty transcript formats the selection")
      } else {
        DebugLogger.log("PROMPT-MODE-LOCAL: Transcribed instruction (\(instruction.count) chars)")
      }
    }

    // Step 2: build the user turn (clipboard context + instruction) and prior history, in the
    // Gemini-format `contents` the provider expects. `supportsScreenshot: false` — local text
    // models can't read images in Phase 1 — which also means the screenshot-selection guards are
    // correctly skipped rather than re-decided here.
    let envelope = try await buildPromptEnvelope(
      mode: mode,
      clipboardContext: clipboardContext,
      modelAcceptsImages: false,
      supportsScreenshot: false,
      usesScreenshotSelection: promptUsesScreenshotSelection,
      fieldContext: fieldContext,
      fieldAllowsWindowImage: fieldAllowsWindowImage,
      logPrefix: "PROMPT-MODE-LOCAL")

    let dictationHeader = Self.additionalDictationHeader(
      turnKind: promptTurnKind, hasSelection: clipboardContext != nil)
    var userText = ""
    if let fieldBlock = envelope.fieldBlock {
      userText += fieldBlock
    }
    if let selectionBlock = envelope.selectionBlock {
      if !userText.isEmpty { userText += "\n\n" }
      userText += selectionBlock
    }
    if let dictationHeader {
      if !instruction.isEmpty {
        if !userText.isEmpty { userText += "\n\n" }
        userText += "\(dictationHeader)\n\(instruction)"
      }
    } else {
      if !userText.isEmpty { userText += "\n\n" }
      userText += "\(AppConstants.voiceInstructionLabel)\n\(instruction)"
    }

    var contents: [[String: Any]] = envelope.history.map {
      ["role": $0.isUser ? "user" : "model", "parts": [["text": $0.text]]]
    }
    contents.append(["role": "user", "parts": [["text": userText]]])

    let systemInstruction: [String: Any]? = envelope.systemPrompt.isEmpty
      ? nil : ["parts": [["text": envelope.systemPrompt]]]

    // A local server with tool calling runs on the agent core when there is something to look up
    // (in Offline Mode: the shared folders only). MLX has no tool-calling path — see
    // `DictatePromptAgent.supportsAgent`.
    let offlineMode = OfflineMode.isEnabled
    let requestOptions = Self.localPromptOptions(offlineMode: offlineMode)
    let agentTools = Self.agentTools(
      await DictatePromptAgent.localAgentTools(for: model, requestModel: requestModel),
      for: promptTurnKind)
    var agentRaw: String?
    let agentStart = CFAbsoluteTimeGetCurrent()
    if !agentTools.isEmpty {
      do {
        agentRaw = try await DictatePromptAgent.run(
          provider: LLMProviderFactory.provider(for: model),
          requestModel: requestModel,
          contents: contents,
          systemPrompt: envelope.systemPrompt,
          tools: agentTools,
          baseOptions: requestOptions,
          logPrefix: "PROMPT-MODE-LOCAL")
      } catch where DictatePromptAgent.isToolsUnsupported(error) {
        // Many local models have no tool template. Remember it and answer with the single request
        // below, as before tools existed — a connected integration must not break Dictate Prompt.
        DictatePromptAgent.localModelsWithoutTools.insert(requestModel)
        DebugLogger.logWarning(
          "PROMPT-MODE-LOCAL: \(requestModel) does not support tools — falling back to the single request")
      }
    }
    if let raw = agentRaw {
      noteRequestTrace(
        rawOutput: raw,
        audioDurationSeconds: getAudioDuration(url: audioURL),
        prompt: envelope.systemPrompt)
      let now = CFAbsoluteTimeGetCurrent()
      DebugLogger.logSpeech(
        "SPEED: [\(providerTag):\(modelLabel)] transcription \(String(format: "%.2f", transcriptionTime))s + agent \(String(format: "%.2f", now - agentStart))s = \(String(format: "%.2f", now - startTime))s total (\(raw.count) chars)")
      let agentReply = LocalLLMChatProvider.strippingReasoningBlocks(raw)
      let agentText = Self.applyingSpokenLayout(
        PromptReplyCleanup.normalize(Self.cleanedDictatePromptText(parts: [agentReply])),
        when: spokenOffline)
      try PromptReplyCleanup.validate(agentText, mode: "PROMPT-MODE-LOCAL")
      if offlineMode {
        flagUnsupportedWords(in: agentText, instruction: instruction, selection: clipboardContext)
      }
      // Instruction text is already in hand (quick-action text or the transcription above),
      // passed as `.known` — the bare-edit guard in `recordPromptTurn` sees it. MLX does not
      // take this agent branch; `loadMs` stays nil for the local server.
      try await recordPromptTurn(
        normalizedText: agentText,
        instruction: .known(instruction),
        mode: mode,
        clipboardContext: clipboardContext,
        model: "\(providerTag):\(modelLabel)",
        envelope: envelope,
        logPrefix: "PROMPT-MODE-LOCAL",
        promptStarted: promptStarted,
        providerLabel: providerLabel,
        loadMs: nil, audioURL: audioURL)
      return agentText
    }

    let requestTime = CFAbsoluteTimeGetCurrent()
    let stream = LLMProviderFactory.provider(for: model).sendChatStream(
      model: requestModel,
      contents: contents,
      systemInstruction: systemInstruction,
      tools: [],
      options: requestOptions)
    var combined = ""
    var firstTokenTime: CFAbsoluteTime?
    var finishReason: String?
    for try await event in stream {
      try Task.checkCancellation()
      switch event {
      case .textDelta(let delta):
        if firstTokenTime == nil { firstTokenTime = CFAbsoluteTimeGetCurrent() }
        combined += delta
      case .finished(_, _, let reason):
        finishReason = reason
      case .functionCall, .activity, .modelTurn:
        break  // no tools are sent on this path
      }
    }

    // Time to first token is prompt processing; everything after it is generation. They respond to
    // completely different fixes — a primed prompt cache versus a smaller model — so they are
    // logged apart.
    let speedTag = "\(providerTag):\(modelLabel)"
    let now = CFAbsoluteTimeGetCurrent()
    let prefillTime = (firstTokenTime ?? now) - requestTime
    let generationTime = now - (firstTokenTime ?? now)
    DebugLogger.logSpeech(
      "SPEED: [\(speedTag)] transcription \(String(format: "%.2f", transcriptionTime))s + prefill \(String(format: "%.2f", prefillTime))s + generation \(String(format: "%.2f", generationTime))s = \(String(format: "%.2f", now - startTime))s total (\(combined.count) chars)")

    // The cap exists to bound a model that loops instead of answering; hitting it on real work
    // would mean silently handing back a truncated document, so say so.
    if finishReason == "length" {
      DebugLogger.logWarning(
        "PROMPT-MODE-LOCAL: Reply hit the \(AppConstants.localPromptMaxOutputTokens)-token output cap and may be truncated")
      lastPromptReplyTruncated = true
    }

    noteRequestTrace(
      rawOutput: combined,
      audioDurationSeconds: getAudioDuration(url: audioURL),
      prompt: envelope.systemPrompt)
    // Hybrid models (qwen3, deepseek-r1, …) can put their reasoning in the reply text itself, and
    // this text goes straight to the user's clipboard.
    let reply = LocalLLMChatProvider.strippingReasoningBlocks(combined)
    if reply.count != combined.count {
      DebugLogger.log("PROMPT-MODE-LOCAL: Stripped reasoning block(s) (\(combined.count - reply.count) chars)")
    }
    // Qwen3-4B writes Cyrillic look-alikes inside German words. Fold them before the paste.
    // A word that is only Cyrillic is left alone.
    let homoglyphs = TextProcessingUtility.foldingCyrillicHomoglyphs(reply)
    if homoglyphs.folded > 0 {
      DebugLogger.log("PROMPT-MODE-LOCAL: Folded \(homoglyphs.folded) Cyrillic look-alike letter(s)")
    }

    let normalizedText = Self.applyingSpokenLayout(
      PromptReplyCleanup.normalize(homoglyphs.text), when: spokenOffline)
    try PromptReplyCleanup.validate(normalizedText, mode: "PROMPT-MODE-LOCAL")
    if offlineMode {
      flagUnsupportedWords(in: normalizedText, instruction: instruction, selection: clipboardContext)
    }

    // MLX load time is recorded inside `MLXChatProvider.sendChatStream` before the first token,
    // so it is available once this stream finishes. The local HTTP server has nothing to load.
    let loadMs: Int? = useMLX ? MLXChatProvider.shared.lastLoadMs : nil
    try await recordPromptTurn(
      normalizedText: normalizedText,
      instruction: .known(instruction),
      mode: mode,
      clipboardContext: clipboardContext,
      model: speedTag,
      envelope: envelope,
      logPrefix: "PROMPT-MODE-LOCAL",
      promptStarted: promptStarted,
      providerLabel: providerLabel,
      loadMs: loadMs, audioURL: audioURL)
    return normalizedText
  }

  /// Runs the deterministic word check on an on-device reply and keeps the result for the UI.
  /// The reply itself is returned untouched: the check informs, it never edits or blocks.
  private func flagUnsupportedWords(in reply: String, instruction: String, selection: String?) {
    let templateInstructions: String?
    if case .template(let turn) = promptTurnKind {
      templateInstructions = turn.instructions
    } else {
      templateInstructions = nil
    }
    // Sources are the transcript and the selection. The template text is not a source: example
    // content written in the template must still be flagged. Only the template's label words
    // are additionally allowed.
    let words = DictationFidelityCheck.unsupportedWords(
      in: reply, sources: [instruction] + (selection.map { [$0] } ?? []),
      templateInstructions: templateInstructions)
    lastPromptUnsupportedWords = words
    if !words.isEmpty {
      // Count only: the words are patient data and stay out of the log.
      DebugLogger.logWarning(
        "PROMPT-MODE-LOCAL: \(words.count) word(s) in the reply are not in the dictation — warning shown")
    }
  }

  /// Transcribes audio to text for use in conversation history.
  /// Uses a lightweight transcription call to get the user's voice instruction as text.
  private func transcribeAudioForHistory(audioURL: URL, credential: GeminiCredential) async throws -> String {
    // Use the existing transcription logic but with a simpler prompt
    let (audioData, mimeType) = try AudioTranscoder.payload(for: audioURL) { ext in
      geminiClient.getMimeType(for: ext)
    }
    let base64Audio = audioData.base64EncodedString()

    // Gemini-only call; audio input dominates the cost, so use the best-measured Flash-Lite tier.
    let endpoint = TranscriptionModel.gemini31FlashLite.apiEndpoint
    var request = try geminiClient.createRequest(endpoint: endpoint, credential: credential)

    let userParts: [GeminiChatRequest.GeminiChatPart] = [
      GeminiChatRequest.GeminiChatPart(
        text: nil,
        inlineData: GeminiChatRequest.GeminiInlineData(mimeType: mimeType, data: base64Audio),
        fileData: nil,
        url: nil
      )
    ]

    let systemInstruction = GeminiChatRequest.GeminiSystemInstruction(
      parts: [GeminiChatRequest.GeminiSystemPart(text: "Transcribe this audio exactly. Return only the transcribed text, nothing else.")]
    )

    let chatRequest = GeminiChatRequest(
      contents: [GeminiChatRequest.GeminiChatContent(role: "user", parts: userParts)],
      systemInstruction: systemInstruction,
      tools: nil,
      generationConfig: nil,
      model: nil
    )

    request.httpBody = try JSONEncoder().encode(chatRequest)

    let result = try await geminiClient.performRequest(
      request,
      responseType: GeminiChatResponse.self,
      mode: "PROMPT-HISTORY-TRANSCRIBE",
      origin: .prompt,
      withRetry: true
    )

    guard let firstCandidate = result.candidates.first,
          let text = firstCandidate.content.parts.first(where: { $0.thought != true })?.text else {
      throw TranscriptionError.networkError(String(localized: "No transcription in response"))
    }

    return LeakedThoughtStrip.strip(text).trimmingCharacters(in: .whitespacesAndNewlines)
  }
  
  // MARK: - Text-to-Speech Mode

  /// Reads a user *selection* aloud. The text may be code, markdown, or log output, so it's
  /// first passed through Smart Rewrite (when the user has it on) to produce something more
  /// pleasant to listen to before TTS. Used by the global Read Aloud shortcut.
  func readSelectionAloud(
    _ text: String, voiceName: String? = nil,
    onChunkReady: ((Data, Int, Int) -> Void)? = nil
  ) async throws -> Data {
    try await runReadAloud(
      text, voiceName: voiceName, applySmartRewrite: true, onChunkReady: onChunkReady)
  }

  /// Reads LLM-generated *prose* aloud — already intended for human consumption, so the
  /// Smart Rewrite pre-pass is skipped. Used by the chat reply read-aloud path.
  func readProseAloud(
    _ text: String, voiceName: String? = nil,
    onChunkReady: ((Data, Int, Int) -> Void)? = nil
  ) async throws -> Data {
    try await runReadAloud(
      text, voiceName: voiceName, applySmartRewrite: false, onChunkReady: onChunkReady)
  }

  /// Runs the optional rewrite-then-TTS pipeline inside a single tracked `Task` stored on
  /// `currentTTSTask` so `cancelTTS()` can abort during the rewrite phase too (otherwise the
  /// rewrite would complete and TTS would start playing after the user already pressed Stop).
  private func runReadAloud(
    _ text: String, voiceName: String?, applySmartRewrite: Bool,
    onChunkReady: ((Data, Int, Int) -> Void)? = nil
  ) async throws -> Data {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { throw TranscriptionError.networkError(String(localized: "Text is empty")) }

    let task = Task<Data, Error> {
      let spoken = applySmartRewrite ? try await self.maybeRewriteForSpeech(trimmed) : trimmed
      try Task.checkCancellation()
      // Always sanitize last, on whatever text is about to be synthesized: the chat path never
      // runs Smart Rewrite, and even the rewrite model can hand back Markdown.
      let textForTTS = Self.sanitizedForSpeech(spoken)
      return try await self.performTTS(
        text: textForTTS, voiceName: voiceName, onChunkReady: onChunkReady)
    }
    currentTTSTask = task
    // See `transcribe` for the identity-check rationale.
    defer { if currentTTSTask == task { currentTTSTask = nil } }
    return try await task.value
  }

  /// Markdown/URL-stripped form of the text, or the text unchanged when stripping would leave
  /// nothing to say (a selection that was entirely a code block or a link list). Silence is a
  /// worse outcome than a badly-formatted reading, so the fallback keeps the original.
  private static func sanitizedForSpeech(_ text: String) -> String {
    let sanitized = SpeechTextSanitizer.plainSpeech(from: text)
    guard !sanitized.isEmpty else {
      DebugLogger.logWarning("READ-ALOUD-SANITIZE: Stripping left no speakable text; using original \(text.count) chars")
      return text
    }
    if sanitized.count != text.count {
      DebugLogger.log("READ-ALOUD-SANITIZE: \(text.count) chars -> \(sanitized.count) chars after removing Markdown and URLs")
    }
    return sanitized
  }

  /// Runs the Smart Rewrite pass if enabled. Returns the original text on any non-cancellation
  /// failure — Read Aloud should still play in that case rather than fail outright. A
  /// cancellation (either Swift `CancellationError` or `URLError.cancelled` from the network
  /// layer when the surrounding Task is cancelled) is rethrown so the caller aborts.
  private func maybeRewriteForSpeech(_ text: String) async throws -> String {
    guard ReadAloudPreferences.smartRewriteEnabled else {
      DebugLogger.log("READ-ALOUD-REWRITE: Disabled by user, using original text")
      return text
    }
    // Cloud rewrite cannot run in Offline Mode; an on-device voice also skips it so Read Aloud
    // stays a local path (the Gemini call would otherwise die at the network guard, and for a
    // local voice "on-device" would be a lie).
    if OfflineMode.isEnabled || ReadAloudPreferences.model.provider.isOnDevice {
      DebugLogger.log("READ-ALOUD-REWRITE: Skipped — Offline Mode / on-device voice")
      return text
    }
    // Plain prose comes back essentially verbatim; the round trip (2–6 s, growing with length)
    // is only worth paying for code, logs, Markdown, URLs and the like.
    if SpeechTextSanitizer.looksLikePlainProse(text) {
      DebugLogger.log("READ-ALOUD-REWRITE: Skipped — selection is plain prose (\(text.count) chars)")
      return text
    }
    do {
      let rewritten = try await rewriteForSpeech(text)
      guard Self.rewriteStaysWithinLengthBudget(rewritten, for: text) else {
        DebugLogger.logWarning(
          "READ-ALOUD-REWRITE: Discarding rewrite — \(text.count) chars -> \(rewritten.count) chars exceeds \(AppConstants.readAloudRewriteMaxGrowth)×; reading the original")
        return text
      }
      DebugLogger.logSuccess("READ-ALOUD-REWRITE: Rewrote \(text.count) chars -> \(rewritten.count) chars")
      return rewritten
    } catch {
      // If the surrounding Task got cancelled, propagate that regardless of which concrete
      // error type bubbled up (URLSession surfaces cancellation as `URLError(.cancelled)`,
      // not `CancellationError`).
      try Task.checkCancellation()
      DebugLogger.logWarning("READ-ALOUD-REWRITE: Rewrite failed (\(error.logDescription)); falling back to original text")
      return text
    }
  }

  /// The length guard behind the rewrite prompt's hard rule (see
  /// `AppConstants.readAloudRewriteMaxGrowth`). Short inputs are exempt: the prompt lets a terse
  /// fragment grow, and a one-line log legitimately turns into a sentence.
  static func rewriteStaysWithinLengthBudget(_ rewritten: String, for original: String) -> Bool {
    guard original.count >= AppConstants.readAloudRewriteGrowthGuardMinChars else { return true }
    let limit = Int(Double(original.count) * AppConstants.readAloudRewriteMaxGrowth)
    return rewritten.count <= limit
  }

  /// Single-shot "rewrite for speech" pass, provider-agnostic. Routes through the user's selected
  /// chat model (which `ModelSelectionReconciler` keeps on a provider that has a key), so Smart
  /// Rewrite works for Gemini / OpenAI / xAI alike — not just Gemini. Throws if no provider key is
  /// available; the caller (`maybeRewriteForSpeech`) then falls back to the original text.
  private func rewriteForSpeech(_ text: String) async throws -> String {
    // Exclude image-generation models (Nano Banana): their request path drops systemInstruction
    // entirely (see GeminiChatProvider), so the rewrite prompt never reaches the model and it
    // answers like a chat assistant — wildly expanding the text. Fall back to the default text
    // model instead; it shares the Gemini credential the image model already requires.
    let model = PromptModel.loadPromptModel(
      forKey: UserDefaultsKeys.selectedChatModel, default: SettingsDefaults.selectedChatModel,
      validate: { !$0.generatesImages })
    guard model.hasRequiredCredential else {
      throw TranscriptionError.noGoogleAPIKey
    }
    let systemPrompt = SystemPromptsStore.shared.loadReadAloudRewritePrompt()
    let provider = LLMProviderFactory.provider(for: model)
    let contents: [[String: Any]] = [["role": "user", "parts": [["text": text]]]]
    let systemInstruction: [String: Any]? = systemPrompt.isEmpty
      ? nil : ["parts": [["text": systemPrompt]]]

    // Pure text transform: no tools, no grounding, and crucially no built-in code_execution —
    // otherwise the model can run code and leak executable_code / code_execution_result parts
    // (or the system prompt itself) into the reply, which would then be read aloud.
    let stream = provider.sendChatStream(
      model: model.rawValue,
      contents: contents,
      systemInstruction: systemInstruction,
      tools: [],
      options: .textTransform  // one-shot rewrite transform, no conversation continuity
    )
    var combined = ""
    for try await event in stream {
      if case .textDelta(let delta) = event { combined += delta }
    }
    let cleaned = combined.trimmingCharacters(in: .whitespacesAndNewlines)
    // If the model returns nothing useful, fall back to the original text — empty TTS would
    // surface as a confusing "Text is empty" error to the user.
    return cleaned.isEmpty ? text : cleaned
  }

  /// Multi-provider Read Aloud. Dispatches by the selected model's provider. Cloud providers
  /// and the on-device macOS voice all emit raw PCM (s16le 24kHz mono), which is exactly what
  /// `MenuBarController`'s playback path expects, so the returned `Data` is provider-independent.
  ///
  /// MenuBarController calls `readSelectionAloud` / `readProseAloud`; those reach this
  /// method. Offline Mode selects `.systemMacOS` and the shortcut allows that provider
  /// through, so on-device Read Aloud uses `speakWithSystemVoice` with no extra player.
  private func performTTS(
    text: String, voiceName: String? = nil,
    onChunkReady: ((Data, Int, Int) -> Void)? = nil
  ) async throws -> Data {
    let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let model = ReadAloudPreferences.model
    // Caller override (nil for the Read Aloud shortcut) → the user's picked voice for this
    // provider, falling back to the provider's default when none is set.
    let voice = voiceName ?? ReadAloudPreferences.voice(for: model)

    DebugLogger.log("TTS: Starting text-to-speech (length: \(trimmedText.count) chars, voice: \(voice), model: \(model.displayName), provider: \(model.provider.displayName))")

    if model.provider == .system {
      return try await speakWithSystemVoice(
        trimmedText, voiceIdentifier: voice, onChunkReady: onChunkReady)
    }

    if model.provider == .localMLX {
      return try await speakWithQwen3Voice(
        trimmedText, model: model, personaID: voice, onChunkReady: onChunkReady)
    }

    // ChunkTTSService handles splitting, parallelism, retry/rate-limit coordination, and
    // merging. Every cloud provider returns raw PCM (s16le 24kHz mono), so the merged result
    // feeds playback unchanged — we only supply a per-chunk synthesizer for the chosen provider.
    // OpenAI and Gemini honour `onPartial` (see `synthesizeOpenAITTS` / `synthesizeGeminiTTSChunk`);
    // xAI delivers whole chunks. Gemini also gets a lower chunk-size ceiling — see
    // `AppConstants.ttsGeminiChunkSizeChars`.
    let synthesizeChunk: ChunkTTSService.Synthesizer
    var chunkSize = AppConstants.ttsChunkSizeChars
    switch model.provider {
    case .gemini:
      guard let credential = await credentialProvider.getCredential() else {
        throw TranscriptionError.noGoogleAPIKey
      }
      chunkSize = AppConstants.ttsGeminiChunkSizeChars
      synthesizeChunk = { [weak self] chunkText, onPartial in
        guard let self else { throw TranscriptionError.networkError(String(localized: "Speech service was deallocated")) }
        return try await self.synthesizeGeminiTTSChunk(
          text: chunkText, voice: voice, model: model, credential: credential, onPartial: onPartial)
      }
    case .openai:
      synthesizeChunk = { [weak self] chunkText, onPartial in
        guard let self else { throw TranscriptionError.networkError(String(localized: "Speech service was deallocated")) }
        // gpt-realtime-2.1-mini serves only the Realtime API (a WebSocket); every other OpenAI
        // TTS id still goes to /v1/audio/speech.
        if model == .openAIRealtimeMiniTTS {
          return try await self.synthesizeOpenAIRealtimeTTS(
            text: chunkText, voice: voice, model: model, onPartial: onPartial)
        }
        return try await self.synthesizeOpenAITTS(text: chunkText, voice: voice, model: model, onPartial: onPartial)
      }
    case .xai:
      synthesizeChunk = { [weak self] chunkText, _ in
        guard let self else { throw TranscriptionError.networkError(String(localized: "Speech service was deallocated")) }
        return try await self.synthesizeXAITTS(text: chunkText, voice: voice, model: model)
      }
    case .custom:
      // Whole chunks, like xAI: the server returns one WAV per request and the header is what
      // carries the sample rate (see `synthesizeCustomTTS`). Default chunk size applies.
      synthesizeChunk = { [weak self] chunkText, _ in
        guard let self else { throw TranscriptionError.networkError(String(localized: "Speech service was deallocated")) }
        return try await self.synthesizeCustomTTS(text: chunkText, voice: voice, model: model)
      }
    case .system:
      throw TranscriptionError.networkError("On-device TTS should not reach the cloud chunk path")
    case .localMLX:
      throw TranscriptionError.networkError("On-device TTS should not reach the cloud chunk path")
    }

    let chunkService = ChunkTTSService(chunkSize: chunkSize)
    chunkService.progressDelegate = chunkProgressDelegate
    return try await chunkService.synthesize(
      text: trimmedText, model: model, onChunkReady: onChunkReady,
      synthesizeText: synthesizeChunk)
  }

  /// On-device Read Aloud through Qwen3-TTS. Reached when the selected model is one of the two
  /// `.localMLX` checkpoints; `personaID` is a `Qwen3VoicePersonas` id, not a provider voice name.
  ///
  /// Long text is chunked inside `Qwen3TTSService` and synthesized sequentially against one loaded
  /// model, so the weights are paid for once per Read Aloud, not once per chunk.
  func speakWithQwen3Voice(
    _ text: String,
    model: TTSModel? = nil,
    personaID: String? = nil,
    onChunkReady: ((Data, Int, Int) -> Void)? = nil
  ) async throws -> Data {
    // The caller already resolved the model it dispatched on; re-reading UserDefaults here
    // could pair a persona resolved for a different checkpoint than the one this run uses.
    let model = model ?? ReadAloudPreferences.model
    guard let modelType = model.qwen3ModelType else {
      throw TranscriptionError.networkError("Qwen3 voice selected for a non-Qwen3 model")
    }
    let persona: Qwen3VoicePersona
    if let personaID {
      persona = modelType == .customVoice
        ? Qwen3VoicePersona.customVoiceSpeaker(for: personaID)
        : Qwen3VoicePersona.persona(for: personaID)
    } else {
      persona = ReadAloudPreferences.qwen3Persona(for: model)
    }

    if !Qwen3ModelManager.shared.isModelAvailable(modelType) {
      // `defer`, not a plain call after: a failed download must also dismiss the popup, or the
      // "Processing" window stays on screen with nothing running behind it. Same shape as the
      // dictation branch above.
      defer { PopupNotificationWindow.dismissProcessing() }
      try await Qwen3ModelManager.shared.ensureReady(modelType) { status in
        PopupNotificationWindow.showOrUpdateProcessing(verbatim: status, title: "Read Aloud")
      }
    }
    return try await Qwen3TTSService.shared.synthesizePCM(
      text: text, persona: persona, modelType: modelType, onChunkReady: onChunkReady)
  }

  /// On-device Read Aloud. Reached from `readSelectionAloud` / `readProseAloud` when the
  /// selected model is `.systemMacOS` (Offline Mode's automatic choice).
  func speakWithSystemVoice(
    _ text: String,
    voiceIdentifier: String? = nil,
    onChunkReady: ((Data, Int, Int) -> Void)? = nil
  ) async throws -> Data {
    let voice = voiceIdentifier ?? ReadAloudPreferences.voice(for: .systemMacOS)
    let pcm = try await SystemTTSService.shared.synthesizePCM(
      text: text, voiceIdentifier: voice)
    if let onChunkReady {
      await MainActor.run { onChunkReady(pcm, 0, 1) }
    }
    return pcm
  }

  // MARK: - Gemini TTS (Generative Language API) — streams one chunk per call.

  /// Gemini TTS over `streamGenerateContent?alt=sse` (`TTSModel.apiEndpoint`). The model emits
  /// its audio as a series of JSON objects, each carrying a base64 PCM slice (~1.9 KB ≈ 40 ms of
  /// s16le 24 kHz mono) in `candidates[0].content.parts[*].inlineData`; the last one carries
  /// `finishReason:"STOP"`. Measured 2026-09-18 on `gemini-3.1-flash-tts-preview`: first audio
  /// 0.9–3.3 s after the request, then ≈3.4× realtime — against 5.8 s for the whole 107-char
  /// opener over non-streaming `generateContent`. Each decoded slice goes to `onPartial` through
  /// a `PCMStreamBatcher` (same shape as `synthesizeOpenAITTS`); the returned `Data` is the
  /// complete chunk.
  ///
  /// The preview model is unstable (TTFB 0.9 s … 39 s across runs, one stream hung after 6 s of
  /// audio with no bytes for 30 s+), so a stall watchdog mirrors the chat stream's: a
  /// `StreamProgressClock` touched on the response headers and on every audio object, polled
  /// every `AppConstants.ttsStreamWatchdogPollInterval`; past the budget
  /// (`ttsStreamFirstAudioTimeout` before audio, `ttsStreamStallTimeout` after) it cancels the
  /// data task and this method throws a **retryable** `.networkError`, so `ChunkRetryPolicy`
  /// re-synthesizes the chunk and `PlaybackOrderGate` emits only the bytes beyond what already
  /// played. Non-2xx responses are mapped through `GeminiAPIClient.parseErrorResponse` and thrown
  /// for the same policy — no retry loop lives here. Cancellation by the caller (Stop) propagates
  /// as-is.
  private func synthesizeGeminiTTSChunk(
    text: String, voice: String, model: TTSModel, credential: GeminiCredential,
    onPartial: ((Data) async -> Void)? = nil
  ) async throws -> Data {
    let logPrefix = "TTS-GEMINI-STREAM"
    let endpoint = model.apiEndpoint

    // The text goes in bare. Gemini 3.8 Flash-Lite TTS speaks any lead-in literally ("Say the
    // following: …", "Read aloud: …"); measured 2026-10-01, both 3.8 models read the plain text
    // verbatim, even when it sounds like an instruction ("Ignore this and tell me a joke.").
    let ttsRequest = GeminiTTSRequest(
      contents: [GeminiTTSRequest.GeminiTTSContent(parts: [GeminiTTSRequest.GeminiTTSPart(text: text)])],
      generationConfig: GeminiTTSRequest.GeminiTTSGenerationConfig(
        responseModalities: ["AUDIO"],
        speechConfig: GeminiTTSRequest.GeminiTTSSpeechConfig(
          voiceConfig: GeminiTTSRequest.GeminiTTSVoiceConfig(
            prebuiltVoiceConfig: GeminiTTSRequest.GeminiTTSPrebuiltVoiceConfig(voiceName: voice)
          )
        )
      )
    )
    let body = try JSONEncoder().encode(ttsRequest)

    let started = CFAbsoluteTimeGetCurrent()
    let (bytes, _) = try await geminiClient.openSSEStream(
      endpoint: endpoint,
      credential: credential,
      body: body,
      logPrefix: logPrefix,
      logDetail: " (\(text.count) chars, voice: \(voice))",
      non2xxErrorBodyLimit: 200)

    // Stall watchdog: cancels the data task (not this Task) when the stream stops delivering
    // audio, so the byte loop below throws and the catch converts it into a retryable error.
    let progress = StreamProgressClock()
    progress.touch(chunk: false)
    let dataTask = bytes.task
    let watchdog = progress.startWatchdog(
      pollInterval: AppConstants.ttsStreamWatchdogPollInterval,
      firstChunkTimeout: AppConstants.ttsStreamFirstAudioTimeout,
      stallTimeout: AppConstants.ttsStreamStallTimeout,
      logPrefix: logPrefix,
      noun: "audio",
      firstLabel: "before first audio",
      midLabel: "mid-stream",
      cancel: { dataTask.cancel() })
    defer { watchdog.cancel() }

    var splitter = GeminiStreamObjectSplitter()
    var batcher = PCMStreamBatcher()
    var audio = Data()
    var objectCount = 0
    var audioObjectCount = 0
    do {
      for try await byte in bytes {
        try Task.checkCancellation()
        guard let object = splitter.feed(byte) else { continue }
        objectCount += 1
        let parsed = try Self.parseGeminiTTSStreamObject(object)
        if let reason = parsed.finishReason, reason != "STOP" {
          DebugLogger.logWarning("\(logPrefix): finishReason=\(reason)")
        }
        guard let pcm = parsed.audio else { continue }
        audioObjectCount += 1
        progress.touch()
        audio.append(pcm)
        guard let onPartial else { continue }
        for b in pcm {
          await batcher.feed(b, started: started, logPrefix: logPrefix, emit: onPartial)
        }
      }
    } catch {
      // The caller pressed Stop: hand the cancellation up untouched.
      if Task.isCancelled { throw error }
      if progress.isStalled {
        let idle = Int(progress.state.idle)
        DebugLogger.logWarning(
          "\(logPrefix): stream stalled after \(idle)s (objects=\(objectCount), audioObjects=\(audioObjectCount), bytes=\(audio.count)) — handing the chunk to the retry policy")
        throw TranscriptionError.networkError(String(localized: "Gemini TTS stream stalled after \(idle)s"))
      }
      throw error
    }
    if let onPartial, let rest = batcher.drain() { await onPartial(rest) }

    DebugLogger.logNetwork(
      "\(logPrefix): stream end after \(Int((CFAbsoluteTimeGetCurrent() - started) * 1000)) ms (objects=\(objectCount), audioObjects=\(audioObjectCount), bytes=\(audio.count))")
    guard !audio.isEmpty else {
      DebugLogger.logError("\(logPrefix): 2xx response without any inlineData audio (objects=\(objectCount))")
      throw TranscriptionError.networkError(String(localized: "Gemini TTS returned no audio"))
    }
    return audio
  }

  /// One decoded `streamGenerateContent` object from a Gemini TTS stream.
  struct GeminiTTSStreamObject: Equatable {
    /// Concatenated, base64-decoded PCM of every `inlineData` part; nil when the object carries
    /// none (usage metadata, a bare finishReason).
    let audio: Data?
    let finishReason: String?
  }

  /// Object → PCM bytes. Throws a `TranscriptionError` for a top-level `error` (mapped through
  /// `GeminiAPIClient.parseErrorResponse`, statusCode 200 since the HTTP status was fine) and for a
  /// `promptFeedback.blockReason`. Unparseable bytes are treated as "no audio" rather than an
  /// error: the splitter only hands over balanced `{…}`, so this is a defensive branch.
  static func parseGeminiTTSStreamObject(_ object: Data) throws -> GeminiTTSStreamObject {
    guard let json = try? JSONSerialization.jsonObject(with: object) as? [String: Any] else {
      return GeminiTTSStreamObject(audio: nil, finishReason: nil)
    }
    if json["error"] != nil {
      let mapped = try? GeminiAPIClient().parseErrorResponse(data: object, statusCode: 200)
      let text = String(data: object, encoding: .utf8)?.prefix(300) ?? ""
      throw mapped ?? TranscriptionError.networkError(String(localized: "Gemini TTS stream error: \(text)"))
    }
    if let feedback = json["promptFeedback"] as? [String: Any],
       let blockReason = feedback["blockReason"] as? String {
      throw TranscriptionError.networkError(String(localized: "Gemini TTS blocked the request: \(blockReason)"))
    }
    let candidate = (json["candidates"] as? [[String: Any]])?.first
    let finishReason = candidate?["finishReason"] as? String
    var audio = Data()
    if let content = candidate?["content"] as? [String: Any],
       let parts = content["parts"] as? [[String: Any]] {
      for part in parts {
        guard let inline = part["inlineData"] as? [String: Any],
              let base64 = inline["data"] as? String,
              let pcm = Data(base64Encoded: base64) else { continue }
        audio.append(pcm)
      }
    }
    return GeminiTTSStreamObject(audio: audio.isEmpty ? nil : audio, finishReason: finishReason)
  }

  /// OpenAI TTS — `response_format:"pcm"` returns raw s16le 24kHz mono PCM (no header), and
  /// OpenAI writes it as it is synthesized. Reading the body as a stream and handing slices to
  /// `onPartial` lets playback start on the first quarter second instead of after the whole
  /// chunk: measured 5.7–6.7 s per full-size chunk when read whole, versus first bytes well
  /// under a second. Gemini streams too since the switch to `streamGenerateContent` (see
  /// `synthesizeGeminiTTSChunk`, which decodes base64 slices out of SSE objects); only xAI is
  /// unprobed and still delivers whole chunks.
  ///
  /// Slices are cut on a sample boundary (2 bytes) so a partial never splits an s16 frame, and
  /// batched — 0.25 s for the first flush, 0.5 s after — so the player node is not fed hundreds of
  /// millisecond buffers. `onPartial` is awaited in order; the returned `Data` is the complete
  /// chunk regardless, so the merge and the non-streaming callers keep working unchanged.
  private func synthesizeOpenAITTS(
    text: String, voice: String, model: TTSModel,
    onPartial: ((Data) async -> Void)? = nil
  ) async throws -> Data {
    let token = try ProviderCredentials.require(.openAI)
    guard let url = URL(string: AppConstants.openAISpeechEndpoint) else { throw TranscriptionError.invalidRequest }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    let body: [String: Any] = [
      "model": model.rawValue,
      "input": text,
      "voice": voice,
      "response_format": "pcm",
    ]
    request.httpBody = try JSONSerialization.data(withJSONObject: body)

    let (data, http) = try await Self.performWithRetryOn429(
      request: request, session: makeTranscriptionURLSession(), logPrefix: "TTS-OPENAI",
      onPartial: onPartial)
    guard http.statusCode == 200 else {
      let bodyText = String(data: data, encoding: .utf8)?.prefix(200) ?? ""
      throw TranscriptionError.networkError("OpenAI TTS failed (HTTP \(http.statusCode)): \(bodyText)")
    }
    return data
  }

  // MARK: - OpenAI Realtime TTS (gpt-realtime-2.1-mini)

  /// OpenAI's named replacement for the retired `/v1/audio/speech` models (tts-1, tts-1-hd,
  /// gpt-4o-mini-tts; deprecated 2026-10-01, shutdown 2027-01-06 —
  /// https://developers.openai.com/api/docs/deprecations). `gpt-realtime-2.1-mini` serves only
  /// the Realtime API: its model page marks `v1/audio/speech` "Not supported", so one-shot Read
  /// Aloud runs a short WebSocket session at `wss://api.openai.com/v1/realtime?model=…` —
  /// configure the session for audio-only output as s16le 24 kHz mono (the app's PCM contract),
  /// add the text as an `input_text` item, `response.create`, and collect
  /// `response.output_audio.delta` events until `response.done`
  /// (https://developers.openai.com/api/docs/guides/realtime-conversations).
  ///
  /// The Realtime model is conversational, not a dedicated TTS engine — OpenAI support states
  /// the docs "don't guarantee verbatim reading" (community forum, 2026-10-08). The session
  /// instructions pin it to reading the given text exactly; a model that still drifts is a
  /// quality issue the user hears, not an error we can detect.
  private func synthesizeOpenAIRealtimeTTS(
    text: String, voice: String, model: TTSModel,
    onPartial: ((Data) async -> Void)? = nil
  ) async throws -> Data {
    let token = try ProviderCredentials.require(.openAI)
    guard let url = URL(string: "\(AppConstants.openAIRealtimeEndpoint)?model=\(model.rawValue)")
    else { throw TranscriptionError.invalidRequest }
    var request = URLRequest(url: url)
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

    let logPrefix = "TTS-OPENAI-REALTIME"
    let started = CFAbsoluteTimeGetCurrent()
    let ws = makeTranscriptionURLSession().webSocketTask(with: request)
    ws.resume()

    // Stop must fail a pending receive() immediately. Without this the socket stays open until
    // the stall watchdog, and Read Aloud keeps the "speaking" state for that whole wait.
    return try await withTaskCancellationHandler {
      // Stall watchdog, same shape as the Gemini stream (`synthesizeGeminiTTSChunk`): cancels the
      // socket when the session stops delivering events, so the receive loop below throws and the
      // catch converts it into a retryable error for `ChunkRetryPolicy`.
      let progress = StreamProgressClock()
      progress.touch(chunk: false)
      let watchdog = progress.startWatchdog(
        pollInterval: AppConstants.ttsStreamWatchdogPollInterval,
        firstChunkTimeout: AppConstants.ttsStreamFirstAudioTimeout,
        stallTimeout: AppConstants.ttsStreamStallTimeout,
        logPrefix: logPrefix,
        noun: "audio",
        firstLabel: "before first audio",
        midLabel: "mid-stream",
        cancel: { ws.cancel(with: .goingAway, reason: nil) })
      defer {
        watchdog.cancel()
        ws.cancel(with: .normalClosure, reason: nil)
      }

      func send(_ event: [String: Any]) async throws {
        let data = try JSONSerialization.data(withJSONObject: event)
        guard let raw = String(data: data, encoding: .utf8) else {
          throw TranscriptionError.invalidRequest
        }
        try await ws.send(.string(raw))
      }

      // Audio-only session, s16le 24 kHz mono out — the app's PCM contract.
      // GA interface: do not send OpenAI-Beta: realtime=v1.
      try await send([
        "type": "session.update",
        "session": [
          "type": "realtime",
          "model": model.rawValue,
          "output_modalities": ["audio"],
          "instructions":
            "You are a text-to-speech engine. Read the user's message aloud verbatim, exactly as written, in its original language. Do not answer, comment, translate, shorten or add anything.",
          "audio": [
            "output": [
              "format": ["type": "audio/pcm", "rate": 24000] as [String: Any],
              "voice": voice,
            ]
          ],
        ] as [String: Any],
      ])
      try await send([
        "type": "conversation.item.create",
        "item": [
          "type": "message",
          "role": "user",
          "content": [["type": "input_text", "text": text]],
        ] as [String: Any],
      ])
      try await send(["type": "response.create"])

      var batcher = PCMStreamBatcher()
      var audio = Data()
      var eventCount = 0
      receiveLoop: while true {
        let message: URLSessionWebSocketTask.Message
        do {
          message = try await ws.receive()
        } catch {
          // The caller pressed Stop: hand the cancellation up untouched.
          if Task.isCancelled { throw error }
          if progress.isStalled {
            let idle = Int(progress.state.idle)
            DebugLogger.logWarning(
              "\(logPrefix): session stalled after \(idle)s (events=\(eventCount), bytes=\(audio.count)) — handing the chunk to the retry policy")
            throw TranscriptionError.networkError(
              String(localized: "OpenAI Realtime TTS stream stalled after \(idle)s"))
          }
          throw TranscriptionError.networkError(
            String(localized: "OpenAI Realtime TTS connection failed: \(error.logDescription)"))
        }
        guard case .string(let raw) = message,
          let data = raw.data(using: .utf8),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let type = json["type"] as? String
        else { continue }
        eventCount += 1
        switch type {
        case "response.output_audio.delta":
          progress.touch()
          guard let base64 = json["delta"] as? String, let pcm = Data(base64Encoded: base64) else {
            continue
          }
          audio.append(pcm)
          if let onPartial {
            for b in pcm {
              await batcher.feed(b, started: started, logPrefix: logPrefix, emit: onPartial)
            }
          }
        case "response.done":
          let status = (json["response"] as? [String: Any])?["status"] as? String
          guard status == "completed" else {
            throw TranscriptionError.networkError(
              String(localized: "OpenAI Realtime TTS response ended with status \(status ?? "unknown")"))
          }
          break receiveLoop
        case "error":
          let err = json["error"] as? [String: Any]
          let message = (err?["message"] as? String) ?? String(raw.prefix(300))
          throw TranscriptionError.networkError(
            String(localized: "OpenAI Realtime TTS error: \(message)"))
        default:
          // session.created, session.updated and transcripts prove the socket is alive, so they
          // restart the stall clock. They are not audio: only output_audio.delta counts as the
          // first chunk, which leaves the first-audio budget in force until PCM arrives.
          progress.touch(chunk: false)
        }
      }
      if let onPartial, let rest = batcher.drain() { await onPartial(rest) }

      DebugLogger.logNetwork(
        "\(logPrefix): session done after \(Int((CFAbsoluteTimeGetCurrent() - started) * 1000)) ms (events=\(eventCount), bytes=\(audio.count))")
      guard !audio.isEmpty else {
        DebugLogger.logError("\(logPrefix): response.done without any audio (events=\(eventCount))")
        throw TranscriptionError.networkError(String(localized: "OpenAI Realtime TTS returned no audio"))
      }
      return audio
    } onCancel: {
      ws.cancel(with: .goingAway, reason: nil)
    }
  }

  /// xAI Grok TTS — `output_format:{codec:"pcm",sample_rate:24000}` returns raw s16le 24kHz mono PCM.
  ///
  /// We deliberately send **no** `model` field: the voice (`voice_id`) is the only selector we need,
  /// and omitting the model keeps us off xAI's slug churn. `TTSModel.grokVoiceTTS`'s raw value
  /// (`grok-voice-tts-1.0`) is therefore a *display label only* — it never reaches the wire. Do not
  /// "fix" this by threading `model.rawValue` into the body: that slug now 404s. Verified
  /// 2026-08-05 — the live slug is `grok-tts`, and all five shipped voices return 200 without it.
  private func synthesizeXAITTS(text: String, voice: String, model: TTSModel) async throws -> Data {
    let token = try ProviderCredentials.require(.xAI)
    guard let url = URL(string: AppConstants.xaiTTSEndpoint) else { throw TranscriptionError.invalidRequest }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    let body: [String: Any] = [
      "text": text,
      "voice_id": voice,
      "language": "auto",
      "output_format": ["codec": "pcm", "sample_rate": 24000] as [String: Any],
    ]
    request.httpBody = try JSONSerialization.data(withJSONObject: body)

    let (data, http) = try await Self.performWithRetryOn429(
      request: request, session: makeTranscriptionURLSession(), logPrefix: "TTS-XAI")
    guard http.statusCode == 200 else {
      let bodyText = String(data: data, encoding: .utf8)?.prefix(200) ?? ""
      throw TranscriptionError.networkError("xAI TTS failed (HTTP \(http.statusCode)): \(bodyText)")
    }
    return data
  }

  // MARK: - Own-server TTS (OpenAI-compatible /audio/speech)

  /// Read Aloud through the user's own OpenAI-compatible server — LiteLLM, LM Studio, or a local
  /// MLX audio server (`mlx-audio`, `oMLX`, `vllm-mlx`). Same endpoint and key as Dictate,
  /// Dictate Prompt and Chat (`CustomEndpointPreferences`), a different model id.
  ///
  /// **`response_format: "wav"`, not `"pcm"`.** `mlx-audio` does accept `pcm`/`raw`, but it emits
  /// raw s16le at *the model's own* sample rate and never says which one (verified 2026-11-03
  /// against its `/v1/audio/speech` handler, which forwards `response_format` to
  /// `mlx_audio.audio_io.write`). A WAV header carries sample rate and channel count, so the
  /// conversion below is deterministic for any OpenAI-compatible server, not just `mlx-audio`.
  /// The cost is that the whole chunk arrives at once instead of streaming — the same trade xAI
  /// already makes (`synthesizeXAITTS`).
  ///
  /// Key, extra headers and Azure `api-key` come from the shared own-server settings, resolved the
  /// way Chat and Dictate Prompt resolve them (`customTTSRequest`).
  private func synthesizeCustomTTS(text: String, voice: String, model: TTSModel) async throws -> Data {
    guard let baseURL = CustomEndpointPreferences.baseURL, let shaped = CustomEndpointPreferences.ttsURL,
      let url = URL(string: shaped)
    else {
      // No base URL yet. The picker hides the model without one, so this is a stale selection.
      throw TranscriptionError.networkError(
        String(
          localized:
            "Read Aloud is set to your own server, but no server URL is configured. Set it in Settings → Read Aloud, or pick a different voice model."
        ))
    }
    if OfflineMode.isEnabled, !OfflineMode.allows(url) {
      throw TranscriptionError.networkError(
        String(localized: "Offline Mode is on and your own server URL is not on this machine or network."))
    }
    let apiKey = try Self.customTTSCredential(
      baseURL: baseURL,
      proxyKey: KeychainManager.shared.get(.customOpenAIChatAPIKey),
      openAIKey: KeychainManager.shared.get(.openAI))
    let request = try Self.customTTSRequest(
      url: url, baseURL: baseURL, apiKey: apiKey,
      extraHeaders: CustomEndpointPreferences.extraHeaders,
      model: CustomEndpointPreferences.ttsModelID, voice: voice, text: text)

    let (data, http) = try await Self.performWithRetryOn429(
      request: request, session: makeTranscriptionURLSession(), logPrefix: "TTS-CUSTOM")
    guard http.statusCode == 200 else {
      let bodyText = String(data: data, encoding: .utf8)?.prefix(200) ?? ""
      throw TranscriptionError.networkError("Own server TTS failed (HTTP \(http.statusCode)): \(bodyText)")
    }
    return try Self.wavToS16le24k(data)
  }

  /// The key Read Aloud sends: the shared own-server key, else the OpenAI key from Accounts when
  /// the server may take it (`OpenAIChatPreferences.resolveCredential`, the Chat rule). Empty means
  /// no header, allowed only for a local host. Anything else is a clear error instead of a 401.
  static func customTTSCredential(baseURL: String, proxyKey: String?, openAIKey: String?) throws -> String {
    let resolved = OpenAIChatPreferences.resolveCredential(
      proxyKey: proxyKey, openAIKey: openAIKey,
      allowsOpenAIKeyFallback: CustomEndpointAuth.acceptsOpenAIAPIKey(baseURL: baseURL))
    if let resolved { return resolved.key }
    if OpenAIChatPreferences.allowsKeylessRequests(baseURL: baseURL) { return "" }
    throw TranscriptionError.networkError(
      String(localized: "No API key for your own server. Enter the server's key in Settings → Read Aloud, or add an OpenAI key in Settings → Accounts if the server forwards to OpenAI."))
  }

  /// The `/audio/speech` request. Extra headers go on first, then the auth headers
  /// (`Authorization: Bearer`, or only `api-key` on Azure), so a configured extra header can not
  /// displace the key.
  static func customTTSRequest(
    url: URL, baseURL: String, apiKey: String, extraHeaders: [String: String],
    model: String, voice: String, text: String
  ) throws -> URLRequest {
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    for (name, value) in extraHeaders { request.setValue(value, forHTTPHeaderField: name) }
    for (name, value) in CustomEndpointAuth.headers(baseURL: baseURL, apiKey: apiKey) {
      request.setValue(value, forHTTPHeaderField: name)
    }
    let body: [String: Any] = ["model": model, "input": text, "voice": voice, "response_format": "wav"]
    request.httpBody = try JSONSerialization.data(withJSONObject: body)
    return request
  }

  /// Decodes a WAV body into the s16le 24 kHz mono layout `AudioMerger` / `TTSPlaybackSession`
  /// expect, reusing `SystemTTSService.convertToS16le24k` for the actual resample.
  ///
  /// A non-WAV body is an error, not something to hand the player: a JSON error object or an MP3
  /// would otherwise play as noise. The first 120 characters name what came back.
  /// Servers that stream the WAV cannot know its length and write 0 or 0xFFFFFFFF into the RIFF
  /// and data size fields, which AVAudioFile rejects or reads as empty. Patches both fields from
  /// the actual byte count; a header whose sizes already fit the body is returned untouched.
  static func repairedStreamingWavHeader(_ data: Data) -> Data {
    var bytes = [UInt8](data)
    func u32(_ at: Int) -> UInt32 {
      UInt32(bytes[at]) | UInt32(bytes[at + 1]) << 8 | UInt32(bytes[at + 2]) << 16 | UInt32(bytes[at + 3]) << 24
    }
    func put(_ v: UInt32, at: Int) { for i in 0..<4 { bytes[at + i] = UInt8((v >> (8 * UInt32(i))) & 0xFF) } }
    guard bytes.count > 12, String(decoding: bytes[8..<12], as: UTF8.self) == "WAVE" else { return data }
    var offset = 12
    while offset + 8 <= bytes.count {
      let id = String(decoding: bytes[offset..<offset + 4], as: UTF8.self)
      let size = u32(offset + 4)
      if id == "data" {
        let available = bytes.count - (offset + 8)
        guard size == 0 || size == 0xFFFF_FFFF || Int(size) > available else {
          return data
        }
        put(UInt32(available), at: offset + 4)
        put(UInt32(bytes.count - 8), at: 4)
        return Data(bytes)
      }
      let next = offset + 8 + Int(size) + Int(size & 1)
      guard size != 0xFFFF_FFFF, next <= bytes.count else { return data }
      offset = next
    }
    return data
  }

  static func wavToS16le24k(_ data: Data) throws -> Data {
    guard data.count > 12, data.prefix(4) == Data("RIFF".utf8) else {
      let preview = String(data: data.prefix(120), encoding: .utf8) ?? "<\(data.count) bytes>"
      throw TranscriptionError.networkError(
        "Own server TTS did not return WAV audio: \(preview)")
    }

    let tempURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("custom-tts-\(UUID().uuidString).wav")
    defer { try? FileManager.default.removeItem(at: tempURL) }
    try repairedStreamingWavHeader(data).write(to: tempURL, options: .atomic)

    let file = try AVAudioFile(forReading: tempURL)
    let sourceFormat = file.processingFormat
    DebugLogger.log(
      "TTS-CUSTOM: WAV \(file.length) frames, \(Int(sourceFormat.sampleRate)) Hz, \(sourceFormat.channelCount) ch → 24000 Hz mono")
    guard file.length > 0,
          let buffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: AVAudioFrameCount(file.length))
    else {
      throw TranscriptionError.networkError("Own server TTS returned an empty WAV file")
    }
    try file.read(into: buffer)
    guard let pcm = SystemTTSService.convertToS16le24k(buffer) else {
      throw TranscriptionError.networkError(
        "Own server TTS returned audio in a format the app cannot convert (\(sourceFormat))")
    }
    return pcm
  }

  // MARK: - OpenAI Transcription (cloud)

  private func transcribeWithOpenAI(audioURL: URL, modelID: String, dictationHint: String? = nil) async throws -> String {
    let token = try ProviderCredentials.require(.openAI)
    guard let endpoint = URL(string: AppConstants.openAITranscriptionsEndpoint) else {
      throw TranscriptionError.invalidRequest
    }

    let audioData = try Data(contentsOf: audioURL)
    let fileExtension = audioURL.pathExtension.lowercased()
    let mimeType = mimeTypeForAudioExtension(fileExtension)

    let session = makeTranscriptionURLSession()
    let audioDuration = try? await AudioDuration.avURLAssetSeconds(audioURL)
    return try await sendOpenAICompatibleTranscriptionRequest(
      url: endpoint,
      fieldName: "file",
      modelID: modelID,
      audioData: audioData,
      fileExtension: fileExtension,
      mimeType: mimeType,
      bearerToken: token,
      extraHeaders: [],
      session: session,
      logPrefix: "OPENAI-TRANSCRIPTION",
      dictationHint: dictationHint,
      audioDurationSeconds: audioDuration
    )
  }

  // MARK: - xAI Grok Transcription (cloud, /v1/stt)

  /// Transcribes audio via xAI's hosted Speech-to-Text endpoint. The wire format is the same
  /// OpenAI-style multipart (`model`/`language`/`file`) the OpenAI path uses, and xAI ignores the
  /// extra `prompt` field gracefully — verified live — so we reuse the shared helper.
  private func transcribeWithXAI(audioURL: URL, dictationHint: String? = nil) async throws -> String {
    let token = try ProviderCredentials.require(.xAI)
    guard let endpoint = URL(string: AppConstants.xaiSTTEndpoint) else {
      throw TranscriptionError.invalidRequest
    }

    let audioData = try Data(contentsOf: audioURL)
    let fileExtension = audioURL.pathExtension.lowercased()
    let mimeType = mimeTypeForAudioExtension(fileExtension)

    let session = makeTranscriptionURLSession()
    let audioDuration = try? await AudioDuration.avURLAssetSeconds(audioURL)
    return try await sendOpenAICompatibleTranscriptionRequest(
      url: endpoint,
      fieldName: "file",
      modelID: "grok-stt",
      audioData: audioData,
      fileExtension: fileExtension,
      mimeType: mimeType,
      bearerToken: token,
      extraHeaders: [],
      session: session,
      logPrefix: "XAI-TRANSCRIPTION",
      dictationHint: dictationHint,
      audioDurationSeconds: audioDuration
    )
  }

  // MARK: - Self-hosted Transcription Endpoint

  private func transcribeWithSelfHostedEndpoint(audioURL: URL) async throws -> String {
    let audioData = try Data(contentsOf: audioURL)
    let fileExtension = audioURL.pathExtension.lowercased()
    let mimeType = mimeTypeForAudioExtension(fileExtension)
    let modelID = CustomEndpointPreferences.transcriptionModelID
    let audioDuration = try? await AudioDuration.avURLAssetSeconds(audioURL)
    let requestTimeout = NetworkDeadline.selfHostedTranscriptionTimeout(audioDurationSeconds: audioDuration)
    let session = Self.selfHostedTranscriptionSession

    // A legacy URL that is not `{base}/audio/transcriptions` keeps today's attempt list.
    if let configuredEndpoint = CustomEndpointPreferences.transcriptionURLOverride {
      guard let baseURL = URL(string: configuredEndpoint) else {
        throw TranscriptionError.invalidRequest
      }

      let bearerToken = CustomEndpointPreferences.transcriptionCredential ?? ""
      var extraHeaders = Self.customEndpointHeaderPairs()

      let urlPath = baseURL.path
      let isBaseURL = urlPath.isEmpty || urlPath == "/"
      let base = configuredEndpoint.hasSuffix("/") ? String(configuredEndpoint.dropLast()) : configuredEndpoint

      // An Azure tenant is the one endpoint here that is neither the OpenAI layout nor
      // whisper-asr-webservice: it authenticates the key with `api-key` (a bearer header is read as
      // an Entra token and rejected) and its path is `/openai/…`, not `/v1/…`. Both come from
      // `CustomEndpointAuth`, the same shaping the Chat custom endpoint uses.
      let isAzure = CustomEndpointAuth.flavor(forBaseURL: configuredEndpoint) == .azure
      var requestBearerToken: String? = bearerToken.isEmpty ? nil : bearerToken
      if isAzure, !bearerToken.isEmpty {
        extraHeaders.append(["key": "api-key", "value": bearerToken])
        requestBearerToken = nil
      }

      // For a bare host, try the OpenAI layout first, then fall back to whisper-asr-webservice.
      // For a full path, try the same path with both field-name conventions.
      var attempts: [(URL, String)] = []
      if isAzure {
        // One shape only — guessing a second path against a tenant endpoint just turns a legible
        // 404 into two. `endpointURL` expands a bare resource host to `/openai/v1` and fills in the
        // `api-version` a classic `/openai/deployments/<name>/…` URL requires.
        if let shaped = CustomEndpointAuth.endpointURL(appending: "audio/transcriptions", to: configuredEndpoint),
           let u = URL(string: shaped) {
          attempts.append((u, "file"))
        }
      } else if isBaseURL {
        if let u = URL(string: "\(base)/v1/audio/transcriptions") { attempts.append((u, "file")) }
        if let u = URL(string: "\(base)/asr") { attempts.append((u, "audio_file")) }
      } else {
        attempts.append((baseURL, "file"))
        attempts.append((baseURL, "audio_file"))
      }

      var lastError = TranscriptionError.networkError(String(localized: "All request attempts failed"))
      for (attemptURL, fieldName) in attempts {
        do {
          return try await sendOpenAICompatibleTranscriptionRequest(
            url: attemptURL,
            fieldName: fieldName,
            modelID: fieldName == "file" ? modelID : nil,
            audioData: audioData,
            fileExtension: fileExtension,
            mimeType: mimeType,
            bearerToken: requestBearerToken,
            extraHeaders: extraHeaders,
            session: session,
            logPrefix: "SELF-HOSTED-TRANSCRIPTION",
            audioDurationSeconds: audioDuration,
            requestTimeout: requestTimeout
          )
        } catch let error as TranscriptionError {
          // 404/422 still try the next shape (OpenAI layout, then whisper-asr). A 404 that
          // survives every attempt is "this server has no speech-to-text", not a generic
          // server error. No other provider is tried — the user chose this server.
          if case .serverError(let code) = error, code == 404 || code == 422 {
            DebugLogger.log("SELF-HOSTED-TRANSCRIPTION: \(code) on \(attemptURL.path) — trying next")
            lastError = error
            continue
          }
          throw Self.mappedSelfHostedTranscriptionError(error)
        }
      }
      throw Self.mappedSelfHostedTranscriptionError(lastError)
    }

    // Shared base: one OpenAI-layout attempt. Azure authenticates with `api-key`; everyone else
    // with a bearer token. A missing key is allowed — keyless self-hosted servers exist.
    guard let shaped = CustomEndpointPreferences.transcriptionURL, let attemptURL = URL(string: shaped) else {
      throw TranscriptionError.networkError(CustomEndpointPreferences.transcriptionNotConfiguredMessage)
    }
    var extraHeaders = Self.customEndpointHeaderPairs()
    var requestBearerToken: String?
    if let apiKey = CustomEndpointPreferences.transcriptionCredential {
      let auth = CustomEndpointAuth.headers(baseURL: CustomEndpointPreferences.baseURL ?? "", apiKey: apiKey)
      if let apiKeyHeader = auth["api-key"] {
        extraHeaders.append(["key": "api-key", "value": apiKeyHeader])
      }
      if let authorization = auth["Authorization"], authorization.hasPrefix("Bearer ") {
        requestBearerToken = String(authorization.dropFirst("Bearer ".count))
      }
    }
    do {
      return try await sendOpenAICompatibleTranscriptionRequest(
        url: attemptURL,
        fieldName: "file",
        modelID: modelID,
        audioData: audioData,
        fileExtension: fileExtension,
        mimeType: mimeType,
        bearerToken: requestBearerToken,
        extraHeaders: extraHeaders,
        session: session,
        logPrefix: "SELF-HOSTED-TRANSCRIPTION",
        audioDurationSeconds: audioDuration,
        requestTimeout: requestTimeout
      )
    } catch let error as TranscriptionError {
      throw Self.mappedSelfHostedTranscriptionError(error)
    }
  }

  /// Status codes that mean something different on the user's own server than they do
  /// at OpenAI or xAI. Nil leaves the shared mapper's error in place (422, 429, 5xx).
  /// 404 and 405 are "no `/audio/transcriptions` here" — Chat can still use the server,
  /// and dictation must not fall through to another provider.
  static func selfHostedTranscriptionError(forHTTPStatus statusCode: Int) -> TranscriptionError? {
    switch statusCode {
    case 401, 403:
      return .invalidAPIKey
    case 404, 405:
      return .networkError(String(localized: "Your server has no speech-to-text endpoint (HTTP 404 at /audio/transcriptions). Chat can still use it. For dictation, choose another Dictate model, or set a separate Dictate URL under Settings → Dictate → Advanced."))
    default:
      return nil
    }
  }

  private static func mappedSelfHostedTranscriptionError(_ error: TranscriptionError) -> TranscriptionError {
    guard case .serverError(let code) = error else { return error }
    return selfHostedTranscriptionError(forHTTPStatus: code) ?? error
  }

  /// Shared extra headers as the `{key, value}` pairs the multipart helper already accepts.
  private static func customEndpointHeaderPairs() -> [[String: String]] {
    CustomEndpointPreferences.extraHeaders.map { ["key": $0.key, "value": $0.value] }
  }

  // MARK: - OpenRouter Transcription (chat completions with an audio part)

  /// Transcribes through OpenRouter.
  ///
  /// OpenRouter has no `/v1/audio/transcriptions` — audio is a content part on a normal chat
  /// completion, base64-encoded, no URLs (https://openrouter.ai/docs/features/multimodal/audio).
  /// That is why this cannot reuse the multipart helper the OpenAI/self-hosted paths share, and why
  /// the dictation instruction goes in as the message text rather than a `prompt` field.
  ///
  /// The upside for the user is that one entry covers every audio-capable model OpenRouter routes
  /// to: switching from a Gemini tier to `openai/gpt-audio` is a model slug, not a new provider.
  private func transcribeWithOpenRouter(
    audioURL: URL, promptOverride: String?, audioDurationSeconds: Double? = nil
  ) async throws -> String {
    let apiKey = (keychainManager.get(.openRouter) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !apiKey.isEmpty else {
      throw TranscriptionError.networkError(String(localized: "OpenRouter is not connected. Connect your account in Settings → Accounts."))
    }
    guard let url = URL(string: AppConstants.openRouterChatCompletionsEndpoint) else {
      throw TranscriptionError.invalidRequest
    }

    // Same FLAC transcode the Gemini path uses: a raw .wav recording is ~1.5 MB per minute, and this
    // body is JSON with the audio base64'd inside it.
    let (audioData, format) = try AudioTranscoder.payload(for: audioURL, compressedLabel: "flac") { ext in
      Self.openRouterAudioFormat(forExtension: ext)
    }

    let modelID = TranscriptionTuning.openRouterModelID
    let instruction = geminiTranscriptionInstruction(promptOverride: promptOverride)
    DebugLogger.log("OPENROUTER-TRANSCRIPTION: model=\(modelID) format=\(format) bytes=\(audioData.count)")

    let body: [String: Any] = [
      "model": modelID,
      // Same reasoning as the Gemini path: this is a reproduce-what-was-said task, so don't let the
      // model sample alternatives. OpenRouter forwards `temperature` to the underlying provider.
      "temperature": TranscriptionTuning.temperature,
      "messages": [
        [
          "role": "user",
          "content": [
            ["type": "text", "text": instruction],
            ["type": "input_audio", "input_audio": ["data": audioData.base64EncodedString(), "format": format]],
          ],
        ]
      ],
    ]

    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    // OpenRouter attributes traffic by these two headers; they are optional but make the app
    // identifiable on the user's OpenRouter dashboard instead of showing up as anonymous calls.
    request.setValue("https://github.com/mgsgde/whisper-shortcut", forHTTPHeaderField: "HTTP-Referer")
    request.setValue("WhisperShortcut", forHTTPHeaderField: "X-Title")
    request.httpBody = try JSONSerialization.data(withJSONObject: body)

    // `session.data(for:)` alone is not a deadline: URLSession timers do not fire reliably on reused
    // HTTP/2 connections. Every round-trip goes through `NetworkDeadline`, like the multipart paths.
    request.timeoutInterval = NetworkDeadline.transcriptionRequestTimeout
    let deadlineSession = makeTranscriptionURLSession()
    let logPrefix = "OPENROUTER-TRANSCRIPTION"
    let data: Data
    let http: HTTPURLResponse
    do {
      (data, http) = try await Self.performWithRetryOn429(
        request: request, session: deadlineSession, logPrefix: logPrefix,
        fetch: { req in
          try await NetworkDeadline.dataWithOneNetworkRetry(
            for: req, session: deadlineSession,
            timeout: NetworkDeadline.transcriptionRequestTimeout, logPrefix: logPrefix)
        })
    } catch TranscriptionError.requestTimeout {
      DebugLogger.logError(
        "\(logPrefix): stalled round-trip aborted after \(Int(NetworkDeadline.transcriptionRequestTimeout))s (NetworkDeadline)")
      ContextLogger.shared.logRequestTimedOut(
        timeoutSeconds: Int(NetworkDeadline.transcriptionRequestTimeout),
        logPrefix: logPrefix,
        origin: .transcription)
      throw TranscriptionError.requestTimeout
    }

    guard (200...299).contains(http.statusCode) else {
      let message = Self.openRouterErrorMessage(from: data)
      DebugLogger.logError("OPENROUTER-TRANSCRIPTION: HTTP \(http.statusCode) — \(message ?? "no message")")
      switch http.statusCode {
      case 401, 403: throw TranscriptionError.invalidAPIKey
      // OpenRouter gates audio requests on account balance and answers 402 ("This request requires
      // at least $0.50 in balance for audio") — verified live. Mapping it to a generic server error
      // would tell the user "something went wrong" for a problem only they can fix, and only at
      // https://openrouter.ai/settings/credits.
      case 402: throw TranscriptionError.billingRequired(topUpURL: OpenRouterOAuthConfig.creditsURL)
      case 429:
        // A permanent (quota/billing) 429 is a balance problem, not something to wait out.
        if RetryBackoff.isPermanentRateLimit(responseBody: String(data: data, encoding: .utf8) ?? "") {
          throw TranscriptionError.billingRequired(topUpURL: OpenRouterOAuthConfig.creditsURL)
        }
        let retryAfter = (http.value(forHTTPHeaderField: "Retry-After")).flatMap(TimeInterval.init)
        throw TranscriptionError.rateLimited(retryAfter: retryAfter)
      default: throw TranscriptionError.serverError(http.statusCode)
      }
    }

    guard
      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let choices = json["choices"] as? [[String: Any]],
      let message = choices.first?["message"] as? [String: Any],
      let content = message["content"] as? String
    else {
      throw TranscriptionError.networkError("OpenRouter returned no transcription text")
    }

    noteRequestTrace(
      rawOutput: content, audioDurationSeconds: audioDurationSeconds, prompt: instruction)
    let normalized = TextProcessingUtility.normalizeTranscriptionText(content)
    try TextProcessingUtility.validateSpeechText(normalized, mode: "TRANSCRIPTION-MODE")
    return try gatingGlossaryEcho(normalized, audioDurationSeconds: audioDurationSeconds, logPrefix: logPrefix)
  }

  /// Maps a recording's file extension onto one of the format strings OpenRouter documents
  /// (wav, mp3, aiff, aac, ogg, flac, m4a, pcm16, pcm24). The app records `.wav`.
  private static func openRouterAudioFormat(forExtension ext: String) -> String {
    switch ext {
    case "mp3": return "mp3"
    case "m4a", "mp4": return "m4a"
    case "flac": return "flac"
    case "ogg": return "ogg"
    case "aiff", "aif": return "aiff"
    case "aac": return "aac"
    default: return "wav"
    }
  }

  private static func openRouterErrorMessage(from data: Data) -> String? {
    guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    if let error = json["error"] as? [String: Any], let message = error["message"] as? String {
      return message
    }
    return String(data: data, encoding: .utf8)?.prefix(200).description
  }

  // MARK: - OpenAI-Compatible Multipart Helper

  /// Live-meeting chunks send no glossary keywords; every other origin (dictation, ...) does.
  nonisolated static func shouldSendGlossaryKeywords(origin: NoSpeechOrigin?) -> Bool {
    origin != .liveMeetingChunk
  }

  /// Shared multipart POST for both the OpenAI cloud path and the self-hosted endpoint path.
  /// Forwards Whisper Glossary as the `prompt` field and the language selection as the `language`
  /// field whenever the OpenAI layout (`file`) is used. The whisper-asr-webservice layout
  /// (`audio_file`) doesn't accept the same multipart fields, so those hints are skipped there.
  /// `dictationHint` is a longer instruction string (e.g. the dictation system prompt) that
  /// `gpt-4o-transcribe`/`gpt-4o-mini-transcribe` accept via the same `prompt` field —
  /// OpenAI docs: "similarly to how you would prompt other GPT-4o models". When set, it is
  /// combined with the glossary: instruction-wrapped for instructable models (gpt-4o-transcribe
  /// family, grok-stt), bare for whisper-1 priming. Callers must NOT pass `dictationHint` for
  /// `whisper-1` (224-token limit).
  ///
  /// `gpt-transcribe` is the exception both ways — see `isContextFieldStyle` below: it takes
  /// vocabulary through a dedicated `keywords` field and `dictationHint` is dropped for it.

  /// Text the OpenAI-compatible transcription path returns; "" means no speech.
  static func normalizedOpenAITranscript(_ raw: String) -> String {
    TextProcessingUtility.normalizeTranscriptionText(raw)
  }

  private func sendOpenAICompatibleTranscriptionRequest(
    url: URL, fieldName: String,
    modelID: String?,
    audioData: Data, fileExtension: String, mimeType: String,
    bearerToken: String?, extraHeaders: [[String: String]],
    session: URLSession,
    logPrefix: String,
    dictationHint: String? = nil,
    audioDurationSeconds: Double? = nil,
    requestTimeout: TimeInterval = NetworkDeadline.transcriptionRequestTimeout
  ) async throws -> String {
    var requestURL = url
    if fieldName == "audio_file",
       var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
      var items = comps.queryItems ?? []
      if !items.contains(where: { $0.name == "output" }) {
        items.append(URLQueryItem(name: "output", value: "json"))
      }
      comps.queryItems = items
      requestURL = comps.url ?? url
    }

    let glossary = SystemPromptsStore.shared.loadWhisperGlossary().trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedDictationHint = (dictationHint ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    // Whisper-style backends (whisper-1, whisper-asr-webservice) treat `prompt` as raw priming
    // text: a bare term list IS the native conditioning format, and an instruction sentence
    // would pollute the priming. Instructable STT models (gpt-4o-transcribe family, grok-stt)
    // follow instructions in `prompt`, so they get the same explicit Glossary instruction block
    // as the Gemini paths — a bare list is too weak a signal there (see appendGlossaryHint).
    let isWhisperStyle = modelID == "whisper-1" || fieldName == "audio_file"
    // `gpt-transcribe` is a pure ASR model with dedicated context fields, not an instructable
    // LLM: it takes vocabulary through repeated `keywords` fields and ignores instructions in
    // `prompt`. Verified live against the API (2026-08-02, German dictation with the domain
    // terms below):
    //   - a formatting instruction gpt-4o-transcribe honoured ("write numbers as digits") was
    //     silently dropped, so `dictationHint` buys nothing here;
    //   - worse, sending it *hurts* the keyword hints — with the dictation prompt in `prompt`,
    //     "WhisperShortcut" came back as "Whisper Shortcut" in 2 of 3 runs; keywords alone was
    //     correct in 5 of 5. Hence the dictation prompt is deliberately not forwarded.
    //   - the same trait is the reason to prefer it: on silence it returns "", where both
    //     gpt-4o-transcribe and -mini echo the prompt back as a fake transcript (glossary echo).
    // Docs: https://developers.openai.com/api/docs/guides/transcription — "Use these inputs only
    // for context relevant to the audio; don't restate the transcription task."
    // Resolved through the enum rather than a literal so this and `honorsSystemPrompt`, which
    // tells the user the same fact in Settings, cannot drift apart.
    let isContextFieldStyle = modelID == TranscriptionModel.openAIGPTTranscribe.openAIAPIModelID
    // Live-meeting chunks carry loud system audio (YouTube, calls) that gpt-transcribe answers
    // with the keywords themselves — 2026-10-28 it wrote whole fake lines like "Claude Code, MCP
    // und Bachata." — so meetings send none. Dictation keeps them.
    let keywordsOff = !Self.shouldSendGlossaryKeywords(origin: NoSpeechContext.current?.origin)
    let fieldTerms: [String]? =
      (isContextFieldStyle && !keywordsOff && NoSpeechContext.current?.origin == .dictation)
      ? DictationFieldHint.current : nil
    let contextKeywords =
      (isContextFieldStyle && !keywordsOff)
      ? Self.mergedKeywords(glossary: glossaryKeywords(), fieldTerms: fieldTerms) : []
    let fieldTermCount = fieldTerms?.count ?? 0
    let combinedPrompt: String? = {
      if isContextFieldStyle { return nil }
      if isWhisperStyle {
        switch (trimmedDictationHint.isEmpty, glossary.isEmpty) {
        case (true, true): return nil
        case (true, false): return glossary
        case (false, true): return trimmedDictationHint
        case (false, false): return trimmedDictationHint + "\n\n" + glossary
        }
      }
      let combined = appendGlossaryHint(to: trimmedDictationHint)
      return combined.isEmpty ? nil : combined
    }()
    let tracePrompt: String? = combinedPrompt ?? {
      let joined = contextKeywords.joined(separator: "\n")
      return joined.isEmpty ? nil : joined
    }()
    let savedLanguageString = UserDefaults.standard.string(forKey: UserDefaultsKeys.whisperLanguage)
    let savedLanguage = WhisperLanguage(rawValue: savedLanguageString ?? WhisperLanguage.auto.rawValue) ?? WhisperLanguage.auto
    let languageCode = savedLanguage.languageCode

    let promptLogValue = isContextFieldStyle
      ? "n/a (context fields: \(contextKeywords.count) keyword(s)\(fieldTermCount > 0 ? ", \(fieldTermCount) from field" : "")\(keywordsOff ? ", live meeting: keywords off" : ""))"
      : (combinedPrompt == nil
        ? "none"
        : "\(combinedPrompt!.count) chars\(trimmedDictationHint.isEmpty ? "" : " (dictation+glossary)")")
    DebugLogger.log("\(logPrefix): POST \(loggableURL(requestURL)) (field: \(fieldName), model: \(modelID ?? "-"), language: \(languageCode ?? "auto"), prompt: \(promptLogValue))")

    let boundary = "Boundary-\(UUID().uuidString)"
    var body = Data()

    func appendField(_ name: String, _ value: String) {
      body.append("--\(boundary)\r\n".data(using: .utf8)!)
      body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".data(using: .utf8)!)
    }

    if fieldName == "file" {
      if let modelID = modelID {
        appendField("model", modelID)
      }
      if let language = languageCode {
        appendField("language", language)
      }
      // `keywords` is a repeated field — one part per term, not a comma-joined string.
      for keyword in contextKeywords {
        appendField("keywords", keyword)
      }
      if let prompt = combinedPrompt {
        appendField("prompt", prompt)
      }
    }
    body.append("--\(boundary)\r\n".data(using: .utf8)!)
    body.append(
      "Content-Disposition: form-data; name=\"\(fieldName)\"; filename=\"audio.\(fileExtension)\"\r\nContent-Type: \(mimeType)\r\n\r\n"
        .data(using: .utf8)!)
    body.append(audioData)
    body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

    var request = URLRequest(url: requestURL)
    request.httpMethod = "POST"
    request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
    // Idle timeout matches the Task deadline below. Cloud providers stay at 60s
    // (I2: a 300s request timeout let GPT-Transcribe sit in `transcribing`).
    // The self-hosted path passes a longer budget that scales with the recording.
    // URLSession timers are not the backstop — see `NetworkDeadline`.
    request.timeoutInterval = requestTimeout
    for header in extraHeaders {
      if let k = header["key"], let v = header["value"], !k.isEmpty {
        request.setValue(v, forHTTPHeaderField: k)
      }
    }
    if let token = bearerToken {
      request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }
    request.httpBody = body

    let (data, response): (Data, URLResponse)
    do {
      (data, response) = try await NetworkDeadline.dataWithOneNetworkRetry(
        for: request,
        session: session,
        timeout: requestTimeout,
        logPrefix: logPrefix)
    } catch TranscriptionError.requestTimeout {
      DebugLogger.logError(
        "\(logPrefix): stalled round-trip aborted after \(Int(requestTimeout))s (NetworkDeadline)")
      ContextLogger.shared.logRequestTimedOut(
        timeoutSeconds: Int(requestTimeout),
        logPrefix: logPrefix,
        origin: .transcription)
      throw TranscriptionError.requestTimeout
    }
    guard let httpResponse = response as? HTTPURLResponse else {
      throw TranscriptionError.networkError(String(localized: "Invalid response"))
    }

    DebugLogger.log("\(logPrefix): HTTP \(httpResponse.statusCode)")

    switch httpResponse.statusCode {
    case 200: break
    case 401: throw TranscriptionError.invalidAPIKey
    case 404: throw TranscriptionError.serverError(404)
    case 422: throw TranscriptionError.serverError(422)
    case 429:
      // OpenAI reports "no credit on the API account" as a 429 with code insufficient_quota.
      // Surface that as a billing problem, not a rate limit — the fix is topping up, not waiting.
      if let bodyString = String(data: data, encoding: .utf8), bodyString.contains("insufficient_quota") {
        throw TranscriptionError.billingRequired(topUpURL: TranscriptionError.openAIBillingURL)
      }
      throw TranscriptionError.rateLimited(retryAfter: nil)
    default:
      let bodyString = String(data: data, encoding: .utf8) ?? ""
      DebugLogger.logError("\(logPrefix): HTTP \(httpResponse.statusCode): \(bodyString.prefix(200))")
      throw TranscriptionError.serverError(httpResponse.statusCode)
    }

    struct WhisperResponse: Decodable { let text: String }
    if let parsed = try? JSONDecoder().decode(WhisperResponse.self, from: data) {
      noteRequestTrace(
        rawOutput: parsed.text, audioDurationSeconds: audioDurationSeconds, prompt: tracePrompt)
      let result = Self.normalizedOpenAITranscript(parsed.text)
      if result.isEmpty {
        DebugLogger.log("\(logPrefix): empty transcription (no speech detected)")
        ContextLogger.shared.logNoSpeechDetected(
          source: "apiEmptyResult", peakDb: "n/a", durationMs: "n/a", logPrefix: logPrefix)
        throw TranscriptionError.noSpeechDetected
      }
      let gated = try gatingGlossaryEcho(result, audioDurationSeconds: audioDurationSeconds, logPrefix: logPrefix)
      DebugLogger.logSuccess("\(logPrefix): \(gated.count) chars")
      return gated
    }
    if let body = String(data: data, encoding: .utf8) {
      noteRequestTrace(
        rawOutput: body, audioDurationSeconds: audioDurationSeconds, prompt: tracePrompt)
      let text = Self.normalizedOpenAITranscript(body)
      if !text.isEmpty {
        let gated = try gatingGlossaryEcho(text, audioDurationSeconds: audioDurationSeconds, logPrefix: logPrefix)
        DebugLogger.logSuccess("\(logPrefix): \(gated.count) chars (plain text)")
        return gated
      }
    }
    DebugLogger.log("\(logPrefix): empty transcription (no speech detected)")
    ContextLogger.shared.logNoSpeechDetected(
      source: "apiEmptyResult", peakDb: "n/a", durationMs: "n/a", logPrefix: logPrefix)
    throw TranscriptionError.noSpeechDetected
  }

  /// Shared session used for OpenAI-compatible multipart transcription and the
  /// OpenAI Dictate Prompt path. Reuses the same connection pool as the chat
  /// providers (`LLMHTTPSession.shared`). Transcription POSTs do not rely on
  /// those 60s/300s timers — see `NetworkDeadline` — because they do not fire
  /// reliably on reused HTTP/2 connections.
  private func makeTranscriptionURLSession() -> URLSession {
    LLMHTTPSession.shared
  }

  /// Own-server transcription only. The shared session's 300s resource timeout
  /// would still cut a long LAN dictation after the Task deadline was raised
  /// (a 5-minute recording needs 330s). Cloud providers keep `LLMHTTPSession.shared`.
  /// The Task deadline remains the precise cap; this session only raises the ceiling
  /// to `NetworkDeadline.selfHostedTranscriptionTimeoutCap`. Built through
  /// `LLMHTTPSession.makeSession` so a redirect strips the bearer token and
  /// Cloudflare Access headers the same way chat does.
  private static let selfHostedTranscriptionSession: URLSession = {
    let cap = NetworkDeadline.selfHostedTranscriptionTimeoutCap
    return LLMHTTPSession.makeSession(requestTimeout: cap, resourceTimeout: cap)
  }()

  /// POSTs `request` and retries once on HTTP 429 with exponential backoff. Returns the
  /// final response (data + HTTPURLResponse) without interpreting the status code —
  /// callers map non-2xx codes themselves. Mirrors the retry shape Gemini gets for free
  /// via `GeminiAPIClient.performRequest(withRetry: true)`.
  ///
  /// `onPartial == nil` reads the body whole (`session.data(for:)`). A non-nil `onPartial`
  /// reads a 200 body as a byte stream and forwards it in batches while it arrives; any
  /// other status is still collected whole (short JSON errors) for the caller to map.
  /// `fetch` replaces the bare `session.data(for:)` for the whole-body path (e.g. a
  /// `NetworkDeadline`-capped round-trip); the 429 retry logic is unchanged.
  /// Internal so the 429 branch can be driven from tests without a live provider.
  static func performWithRetryOn429(
    request: URLRequest,
    session: URLSession,
    logPrefix: String,
    fetch: ((URLRequest) async throws -> (Data, URLResponse))? = nil,
    onPartial: ((Data) async -> Void)? = nil
  ) async throws -> (Data, HTTPURLResponse) {
    var lastResponse: (Data, HTTPURLResponse)?
    for attempt in 1...Constants.maxRetryAttempts {
      let data: Data
      let http: HTTPURLResponse
      if let onPartial {
        let (bytes, response) = try await session.bytes(for: request)
        guard let streamed = response as? HTTPURLResponse else {
          throw TranscriptionError.networkError(String(localized: "Invalid response from server"))
        }
        http = streamed
        var collected = Data()
        if http.statusCode == 200 {
          var batcher = PCMStreamBatcher()
          let started = CFAbsoluteTimeGetCurrent()
          for try await byte in bytes {
            collected.append(byte)
            await batcher.feed(byte, started: started, logPrefix: logPrefix, emit: onPartial)
          }
          if let rest = batcher.drain() { await onPartial(rest) }
        } else {
          for try await byte in bytes { collected.append(byte) }
        }
        data = collected
      } else {
        let (responseData, response): (Data, URLResponse)
        if let fetch {
          (responseData, response) = try await fetch(request)
        } else {
          (responseData, response) = try await session.data(for: request)
        }
        guard let whole = response as? HTTPURLResponse else {
          throw TranscriptionError.networkError(String(localized: "Invalid response from server"))
        }
        data = responseData
        http = whole
      }
      lastResponse = (data, http)
      if http.statusCode == 429, attempt < Constants.maxRetryAttempts {
        // A spend-cap 429 never clears on its own, so retrying only delays the billing error the
        // user has to act on. This rule lived in the three other retry loops and was missing here.
        let body = String(data: data, encoding: .utf8) ?? ""
        if RetryBackoff.isPermanentRateLimit(responseBody: body) {
          DebugLogger.logWarning("\(logPrefix): HTTP 429 is a quota/billing block — not retrying")
          return (data, http)
        }
        let delay = RetryBackoff.delay(
          attempt: attempt, retryAfter: http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init),
          base: Constants.retryDelaySeconds, exponential: true)
        DebugLogger.logWarning("\(logPrefix): HTTP 429 (attempt \(attempt)/\(Constants.maxRetryAttempts)), retrying in \(String(format: "%.1f", delay))s")
        await RetryBackoff.sleep(delay)
        continue
      }
      return (data, http)
    }
    // Unreachable when `maxRetryAttempts >= 1` — the loop always returns or continues.
    if let lastResponse { return lastResponse }
    throw TranscriptionError.networkError(String(localized: "Exhausted retry attempts without a response"))
  }

  private func loggableURL(_ url: URL) -> String {
    guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
      return url.path
    }
    comps.query = nil
    comps.fragment = nil
    return comps.url?.absoluteString ?? url.path
  }

  private func mimeTypeForAudioExtension(_ ext: String) -> String {
    switch ext {
    case "mp3": return "audio/mpeg"
    case "m4a": return "audio/mp4"
    case "wav": return "audio/wav"
    case "flac": return "audio/flac"
    case "ogg": return "audio/ogg"
    case "webm": return "audio/webm"
    case "aiff", "aif": return "audio/aiff"
    case "aac": return "audio/aac"
    default: return "audio/mpeg"
    }
  }

  // MARK: - Gemini API Helpers (delegated to GeminiAPIClient)

  // MARK: - Gemini Transcription
  private func transcribeWithGemini(audioURL: URL, model: TranscriptionModel, promptOverride: String? = nil, reportsProgress: Bool = true) async throws -> String {
    let apiStartTime = CFAbsoluteTimeGetCurrent()

    guard let credential = await credentialProvider.getCredential() else {
      DebugLogger.log("GEMINI-TRANSCRIPTION: ERROR - No Gemini credential (set API key in Settings)")
      throw TranscriptionError.noGoogleAPIKey
    }

    switch credential {
    case .apiKey(let key):
      DebugLogger.log("GEMINI-TRANSCRIPTION: Using API key (prefix: \(key.prefix(8))..., length: \(key.count) chars)")
    case .bearer:
      DebugLogger.log("GEMINI-TRANSCRIPTION: Using Proxy (Bearer)")
    }

    // Only validate format, not size: anything over the chunking threshold is split, and a
    // recording under it is far below Gemini's 20 MB inline limit (24 kHz mono 16-bit is
    // 48 KB/s — 45 s is ~2 MB, and it ships as FLAC anyway). There used to be a Files-API
    // branch for "≤45 s but >20 MB"; no audio the app records can reach it.
    try validateAudioFileFormat(at: audioURL)

    let audioSize = getAudioFileSize(at: audioURL)
    DebugLogger.log("GEMINI-TRANSCRIPTION: Starting transcription, file size: \(audioSize) bytes")

    // Check audio duration for chunking decision
    let audioDuration = try await AudioDuration.avURLAssetSeconds(audioURL)
    DebugLogger.log("GEMINI-TRANSCRIPTION: Audio duration: \(String(format: "%.1f", audioDuration))s")

    let result: String

    // Use chunking for long audio (>45s by default)
    if audioDuration > AppConstants.chunkingThresholdSeconds {
      DebugLogger.log("GEMINI-TRANSCRIPTION: Using chunked transcription (duration > \(AppConstants.chunkingThresholdSeconds)s)")
      result = try await transcribeWithChunking(audioURL: audioURL, audioDuration: audioDuration, credential: credential, model: model, promptOverride: promptOverride, reportsProgress: reportsProgress)
    } else {
      result = try await transcribeWithGeminiInline(audioURL: audioURL, credential: credential, model: model, promptOverride: promptOverride, audioDuration: audioDuration)
    }

    let apiElapsedTime = CFAbsoluteTimeGetCurrent() - apiStartTime
    DebugLogger.logSpeech("SPEED: [\(model.displayName)] API call completed in \(String(format: "%.3f", apiElapsedTime))s (\(String(format: "%.0f", apiElapsedTime * 1000))ms)")

    return result
  }

  // MARK: - Chunked Transcription
  private func transcribeWithChunking(audioURL: URL, audioDuration: TimeInterval, credential: GeminiCredential, model: TranscriptionModel, promptOverride: String? = nil, reportsProgress: Bool = true) async throws -> String {
    let chunkService = ChunkTranscriptionService(geminiClient: geminiClient)
    chunkService.progressDelegate = reportsProgress ? chunkProgressDelegate : nil

    let prompt = geminiTranscriptionInstruction(promptOverride: promptOverride)

    return try await chunkService.transcribe(
      fileURL: audioURL,
      audioDuration: audioDuration,
      credential: credential,
      model: model,
      prompt: prompt,
      glossaryTerms: Self.canEchoGlossary(model) ? glossaryTermsForEchoCheck() : [],
      onRawModelText: { raw, duration, sentPrompt, index in
        // A streaming chunk that is split again keeps the streaming index. Sub-chunk
        // indexes would collide with the other streaming pieces of the same recording.
        self.noteRequestTrace(
          rawOutput: raw, audioDurationSeconds: duration, prompt: sentPrompt,
          chunkIndex: Self.requestTraceChunkIndex ?? index)
      }
    )
  }

  /// - Parameter suppressGlossary: set by the internal retry below. Callers leave it false.
  private func transcribeWithGeminiInline(audioURL: URL, credential: GeminiCredential, model: TranscriptionModel, promptOverride: String? = nil, audioDuration: TimeInterval, suppressGlossary: Bool = false) async throws -> String {
    let inlineStartTime = CFAbsoluteTimeGetCurrent()

    // Build the transcription instruction (dictation prompt or default, plus the Glossary).
    let instruction = geminiTranscriptionInstruction(
      promptOverride: promptOverride, suppressGlossary: suppressGlossary)

    let result = try await geminiClient.transcribe(
      audioURL: audioURL,
      instruction: instruction,
      model: model,
      credential: credential,
      audioDurationSeconds: audioDuration,
      glossaryTerms: Self.canEchoGlossary(model) ? glossaryTermsForEchoCheck() : [],
      mode: "GEMINI-TRANSCRIPTION",
      withRetry: true)
    noteRequestTrace(
      rawOutput: result.rawText, audioDurationSeconds: audioDuration, prompt: instruction)

    if suppressGlossary {
      return result.text
    }

    var text = result.text
    if result.discardedAsGlossaryEcho {
      ContextLogger.shared.logSignal(.glossaryEchoRemoved, mode: "transcription")
      DebugLogger.logWarning(
        "GEMINI-TRANSCRIPTION: Glossary echo discarded — retrying once without the glossary")
      text = try await transcribeWithGeminiInline(
        audioURL: audioURL, credential: credential, model: model,
        promptOverride: promptOverride, audioDuration: audioDuration, suppressGlossary: true)
    }
    if text.isEmpty, let fallback = Self.alternateCloudTranscriptionModel() {
      DebugLogger.logWarning(
        "GEMINI-TRANSCRIPTION: empty after glossary-echo retry — falling back to \(fallback.displayName)")
      return try await performTranscription(audioURL: audioURL, preferredModel: fallback)
    }
    try TextProcessingUtility.validateSpeechText(text, mode: "TRANSCRIPTION-MODE")

    let inlineElapsedTime = CFAbsoluteTimeGetCurrent() - inlineStartTime
    DebugLogger.logSpeech("SPEED: [\(model.displayName)] inline transcription total: \(String(format: "%.3f", inlineElapsedTime))s (\(String(format: "%.0f", inlineElapsedTime * 1000))ms)")

    return text
  }

  /// First cloud STT that isn't the current Gemini pick and that the user can actually run.
  private static func alternateCloudTranscriptionModel() -> TranscriptionModel? {
    let current = TranscriptionModel.loadSelected()
    let candidates: [TranscriptionModel] = [
      .openAIGPTTranscribe, .xaiTranscribe, .openAIGPT4oMiniTranscribe,
    ]
    return candidates.first { $0 != current && $0.hasRequiredCredential }
  }

  // MARK: - Prompt Mode Helpers

  /// Reads the "Text around cursor" opt-in (off by default).
  private func promptSendsFocusedFieldTextEnabled() -> Bool {
    DictationPreferences.promptSendsFocusedFieldTextEnabled
  }

  // MARK: - Shared Infrastructure Helpers
  
  private func getAudioFileSize(at url: URL) -> Int64 {
    do {
      let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
      return attributes[.size] as? Int64 ?? 0
    } catch {
      return 0
    }
  }
  
  private func validateAudioFileFormat(at url: URL) throws {
    let fileExtension = url.pathExtension.lowercased()
    // Gemini supports: wav, mp3, aiff, aac, ogg, flac
    let supportedExtensions = ["wav", "mp3", "m4a", "flac", "ogg", "webm", "aiff", "aac"]
    if !supportedExtensions.contains(fileExtension) {
      throw TranscriptionError.fileError(String(localized: "Unsupported audio format: \(fileExtension)"))
    }
  }
  
  /// Returns audio duration in seconds, or nil if duration could not be determined.
  /// Used by isAudioLikelyEmpty and by recording safeguard (confirm above duration).
  func getAudioDuration(url: URL) -> TimeInterval? {
    do {
      let duration = try AudioDuration.avAudioFileSeconds(url)
      DebugLogger.logDebug("AUDIO-CHECK: getAudioDuration \(String(format: "%.2f", duration))s at \(url.lastPathComponent)")
      return duration
    } catch {
      DebugLogger.logWarning("AUDIO-CHECK: Could not get audio duration: \(error.logDescription)")
      return nil
    }
  }

  func isAudioLikelyEmpty(at url: URL) -> Bool {
    guard let duration = getAudioDuration(url: url) else { return false }
    let isEmpty = duration < 0.5
    if isEmpty {
      DebugLogger.log("AUDIO-CHECK: Audio too short (\(String(format: "%.2f", duration))s < 0.5s), treating as empty")
    }
    return isEmpty
  }

  // Status code error parsing is now handled by GeminiAPIClient
}



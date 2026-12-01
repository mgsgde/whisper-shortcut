//
//  DictationReport.swift
//  WhisperShortcut
//
//  The body of a "problem with this dictation" report.
//

import Foundation

/// The text of a "problem with this dictation" report: what was pasted plus the facts that
/// otherwise cost a round-trip ("which version? which model?"). The wording follows the app
/// language, like the message the user sends. App version and macOS are appended later by
/// `FeedbackLinks.messageBody`, so they are not repeated here.
enum DictationReport {

  static func body(
    entry: TranscriptionHistoryStore.Entry,
    glossaryTerms: [String],
    offlineMode: Bool,
    currentConfigHash: String? = nil
  ) -> String {
    var lines = [String(localized: "Pasted text:"), entry.text, ""]

    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
    let dictated = formatter.string(from: entry.ts)
    lines.append(String(localized: "Dictated: \(dictated)"))

    if let mode = entry.mode {
      lines.append(String(localized: "Mode: \(mode)"))
      if mode == "Dictate Prompt" {
        lines.append(contentsOf: promptContextLines(entry))
      }
    }

    let modelDescription: String?
    switch (entry.transcriptionModelName, entry.transcriptionModel) {
    case let (name?, raw?): modelDescription = "\(name) (\(raw))"
    case let (name?, nil): modelDescription = name
    case let (nil, raw?): modelDescription = raw
    case (nil, nil): modelDescription = nil
    }
    if let modelDescription {
      lines.append(String(localized: "Transcription model: \(modelDescription)"))
    }

    let summary = glossarySummary(terms: glossaryTerms, text: entry.text)
    lines.append(String(localized: "Glossary: \(summary)"))
    lines.append(offlineMode
      ? String(localized: "Offline Mode: on")
      : String(localized: "Offline Mode: off"))

    if let name = entry.templateName {
      lines.append(String(localized: "Template: \(name)"))
    }
    if let seconds = entry.audioDurationSeconds {
      let shown = String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), seconds)
      lines.append(String(localized: "Audio length: \(shown) s"))
    }
    if let version = entry.appVersion {
      lines.append(String(localized: "App version at dictation: \(version)"))
    }
    if let saved = entry.configHash, let current = currentConfigHash, saved != current {
      lines.append(String(localized: "Note: settings were changed after this dictation"))
    }
    if let raw = entry.rawOutput, raw != entry.text {
      lines.append(String(localized: "Model output before cleanup:"))
      lines.append(raw)
    }
    if let before = entry.preCleanupText, before != entry.text {
      lines.append(String(localized: "Transcript before cleanup:"))
      lines.append(before)
    }
    return lines.joined(separator: "\n")
  }

  /// Selection, spoken instruction, front app and the writing-style block for a Dictate Prompt
  /// entry. A missing field is unknown (an entry written before it was stored) and the line is
  /// left out. `selectionCaptured == false` is known: nothing was sent, which is a different fact
  /// from unknown. A style example count of 0 is known: the block was off. Counts only, never
  /// the example texts.
  private static func promptContextLines(_ entry: TranscriptionHistoryStore.Entry) -> [String] {
    var lines: [String] = []
    if let captured = entry.selectionCaptured {
      let text = entry.selectedText?.trimmingCharacters(in: .whitespacesAndNewlines)
      if captured, let text, !text.isEmpty {
        lines.append(String(localized: "Selected text sent to the model:"))
        lines.append(text)
      } else {
        // One string, not the shared "none" key ("keins", for glossary echo). "Text" is masculine.
        lines.append(String(localized: "Selected text sent to the model: none"))
      }
    }
    if let instruction = entry.userInstruction?.trimmingCharacters(in: .whitespacesAndNewlines),
      !instruction.isEmpty
    {
      lines.append(String(localized: "Spoken instruction:"))
      lines.append(instruction)
    }
    if let bundleId = entry.frontAppBundleId?.trimmingCharacters(in: .whitespacesAndNewlines),
      !bundleId.isEmpty
    {
      lines.append(String(localized: "Front app:"))
      lines.append(bundleId)
    }
    if let examples = entry.styleExamples {
      if examples == 0 {
        lines.append(String(localized: "Writing style: off"))
      } else if let context = entry.styleContext?.trimmingCharacters(in: .whitespacesAndNewlines),
        !context.isEmpty
      {
        lines.append(String(
          localized: "Writing style: \(examples) examples (\(context))",
          comment: "Plural variation on the number of examples"))
      }
    }
    if let rules = entry.memoryStyleRules, rules > 0 {
      lines.append(String(
        localized: "Memory style rules: \(rules)",
        comment: "Plural variation on the number of rules"))
    }
    return lines
  }

  /// Glossary-echo and prompt-hash lines. They go in the settings file, not the editable details.
  static func technicalLines(entry: TranscriptionHistoryStore.Entry) -> String {
    var lines: [String] = []
    if let removed = entry.glossaryEchoRemoved {
      let value = removed.isEmpty
        ? String(localized: "none")
        : removed.map { "\"\($0)\"" }.joined(separator: ", ")
      lines.append(String(localized: "Glossary echo removed: \(value)"))
    }
    if let chars = entry.promptChars, let hash = entry.promptHash {
      lines.append(String(localized: "Prompt sent: \(chars) chars, hash \(hash)"))
    }
    return lines.joined(separator: "\n")
  }

  /// Only terms that occur in the text are named: the rest of the glossary may hold private
  /// names that have nothing to do with the problem.
  private static func glossarySummary(terms: [String], text: String) -> String {
    guard !terms.isEmpty else { return String(localized: "empty") }
    let textWords = words(text)
    var seen = Set<String>()
    var present: [String] = []
    for term in terms {
      let termWords = words(term)
      guard !termWords.isEmpty, seen.insert(termWords.joined(separator: " ")).inserted,
        containsSequence(textWords, termWords)
      else { continue }
      present.append(term)
    }
    if present.isEmpty {
      return String(localized: "\(terms.count) terms. None in this text.")
    }
    let list = present.joined(separator: ", ")
    return String(localized: "\(terms.count) terms. In this text: \(list)")
  }

  private static func words(_ s: String) -> [String] {
    s.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map { GlossaryDocument.fold(String($0)) }
  }

  private static func containsSequence(_ haystack: [String], _ needle: [String]) -> Bool {
    guard needle.count <= haystack.count else { return false }
    for start in 0...(haystack.count - needle.count)
    where Array(haystack[start..<start + needle.count]) == needle {
      return true
    }
    return false
  }
}

/// Report bodies for recent dictations, the last Prompt answer and the last Read Aloud.
/// Plain English and not localized, because the developer reads them. Dictation history
/// contributes one candidate per entry (up to 10, every mode). Prompt and Read Aloud contribute
/// their latest result. App version and macOS are appended later by `FeedbackLinks.messageBody`.
enum ResultReport {

  enum Kind: String, Equatable {
    case dictation, prompt, readAloud, general
  }

  struct Candidate: Equatable {
    let id: String
    let kind: Kind
    let ts: Date
    let preview: String
    let details: String
    /// Glossary-echo and prompt-hash lines. Empty when this result has none.
    let technical: String
    /// Replaces the kind name in "Report Something Else". A template's own name.
    let menuLabel: String?
  }

  /// Newest first. One candidate per history entry (at most 10), plus the latest prompt and
  /// Read Aloud when those exist. A template entry is a dictation candidate. A general-feedback
  /// candidate is always last, so the list is never empty.
  static func candidates(
    dictations: [TranscriptionHistoryStore.Entry],
    glossaryTerms: [String],
    offlineMode: Bool,
    prompt: LastResultStore.PromptResult?,
    readAloud: LastResultStore.ReadAloudResult?,
    currentConfigHash: String? = nil
  ) -> [Candidate] {
    var list: [Candidate] = []
    for (index, entry) in dictations.prefix(10).enumerated() {
      list.append(Candidate(
        id: candidateID(kind: .dictation, ts: entry.ts, extra: "\(index)"),
        kind: .dictation,
        ts: entry.ts,
        preview: preview(entry.text),
        details: DictationReport.body(
          entry: entry, glossaryTerms: glossaryTerms, offlineMode: offlineMode,
          currentConfigHash: currentConfigHash),
        technical: DictationReport.technicalLines(entry: entry),
        menuLabel: entry.mode == "Template" ? entry.templateName : nil))
    }
    if let prompt {
      list.append(Candidate(
        id: candidateID(kind: .prompt, ts: prompt.ts, extra: ""),
        kind: .prompt,
        ts: prompt.ts,
        preview: preview(prompt.instruction),
        details: promptBody(prompt, offlineMode: offlineMode),
        technical: "",
        menuLabel: nil))
    }
    if let readAloud {
      list.append(Candidate(
        id: candidateID(kind: .readAloud, ts: readAloud.ts, extra: ""),
        kind: .readAloud,
        ts: readAloud.ts,
        preview: preview(readAloud.text),
        details: readAloudBody(readAloud),
        technical: "",
        menuLabel: nil))
    }
    return list.sorted { $0.ts > $1.ts } + [generalCandidate(offlineMode: offlineMode)]
  }

  /// Offline Mode only. There is no dictation, prompt or reading to quote. App version, macOS and
  /// the hang excerpt are added once by `FeedbackLinks.messageBody` when the report file is built,
  /// so they are not repeated here. Appended after the time sort so it stays last.
  private static func generalCandidate(offlineMode: Bool) -> Candidate {
    let offline = offlineMode
      ? String(localized: "Offline Mode: on")
      : String(localized: "Offline Mode: off")
    return Candidate(
      id: "general",
      kind: .general,
      ts: Date(),
      preview: "",
      details: offline,
      technical: "",
      menuLabel: nil)
  }

  /// Puts `extra` above the general candidate's details, with a blank line between. Other
  /// candidates stay as they are. Blank `extra` changes nothing.
  static func applyingExtraDetails(_ extra: String?, to candidates: [Candidate]) -> [Candidate] {
    guard let extra = extra?.trimmingCharacters(in: .whitespacesAndNewlines), !extra.isEmpty else {
      return candidates
    }
    return candidates.map { candidate in
      guard candidate.id == "general" else { return candidate }
      let base = candidate.details.trimmingCharacters(in: .whitespacesAndNewlines)
      let combined = base.isEmpty ? extra : "\(extra)\n\n\(base)"
      return Candidate(
        id: candidate.id,
        kind: candidate.kind,
        ts: candidate.ts,
        preview: candidate.preview,
        details: combined,
        technical: candidate.technical,
        menuLabel: candidate.menuLabel)
    }
  }

  private static func candidateID(kind: Kind, ts: Date, extra: String) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    let stamp = formatter.string(from: ts)
    return extra.isEmpty ? "\(stamp)|\(kind.rawValue)" : "\(stamp)|\(kind.rawValue)|\(extra)"
  }

  static func promptBody(_ result: LastResultStore.PromptResult, offlineMode: Bool) -> String {
    var lines = ["Instruction:", result.instruction, ""]
    if let selected = result.selectedText,
      !selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      lines.append("Selected text (excerpt):")
      lines.append(selected)
      lines.append("")
    }
    lines.append("Answer:")
    lines.append(result.response)
    lines.append("")
    lines.append("Answered: \(timestamp(result.ts))")
    lines.append("Mode: Prompt")
    if let model = result.model { lines.append("Model: \(model)") }
    if let provider = result.provider { lines.append("Provider: \(provider)") }
    lines.append("Screenshot: \(result.hadScreenshot ? "yes" : "no")")
    lines.append("Text around cursor sent: \(result.fieldContextChars > 0 ? "\(result.fieldContextChars) chars" : "no")")
    lines.append("Earlier turns sent: \(result.historyTurns)")
    lines.append("Offline Mode: \(offlineMode ? "on" : "off")")
    return lines.joined(separator: "\n")
  }

  static func readAloudBody(_ result: LastResultStore.ReadAloudResult) -> String {
    var lines = [
      "Text read aloud:", result.text, "",
      "Read: \(timestamp(result.ts))",
      "Mode: Read Aloud",
    ]
    if let model = result.model { lines.append("Voice model: \(model)") }
    if let voice = result.voice { lines.append("Voice: \(voice)") }
    return lines.joined(separator: "\n")
  }

  /// First 40 characters, one line. Newlines become spaces; a longer line is cut and marked with "…".
  private static func preview(_ text: String) -> String {
    let singleLine = text
      .replacingOccurrences(of: "\r\n", with: " ")
      .replacingOccurrences(of: "\n", with: " ")
      .replacingOccurrences(of: "\r", with: " ")
    let limit = 40
    guard singleLine.count > limit else { return singleLine }
    return String(singleLine.prefix(limit)) + "…"
  }

  private static func timestamp(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
    return formatter.string(from: date)
  }
}

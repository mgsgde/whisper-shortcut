import Foundation

/// Gemini sometimes writes its reasoning into the visible answer between `start_thought` and
/// `end_thought`. Nonisolated so both the MainActor chat and the speech service can call it.
nonisolated enum LeakedThoughtStrip {
  /// Drops a leaked reasoning block (`start_thought` … `end_thought`), content included.
  /// An `end_thought` with no opener drops the prefix; an unclosed `start_thought` drops the tail
  /// (still streaming, or truncated). Leading spaces and newlines are trimmed.
  static func strip(_ text: String) -> String {
    var cleaned = text
    let startMarker = "start_thought"
    let endMarker = "end_thought"
    while true {
      if let start = cleaned.range(of: startMarker) {
        if let end = cleaned.range(of: endMarker, range: start.upperBound..<cleaned.endIndex) {
          cleaned.removeSubrange(start.lowerBound..<end.upperBound)
        } else {
          cleaned.removeSubrange(start.lowerBound..<cleaned.endIndex)
          // Drop the spaces that sat before the removed tail (newlines stay).
          while cleaned.last == " " { cleaned.removeLast() }
          continue
        }
      } else if let end = cleaned.range(of: endMarker) {
        cleaned.removeSubrange(cleaned.startIndex..<end.upperBound)
      } else {
        break
      }
    }
    // The markers normally sit at the very start; drop the whitespace they leave behind there.
    // Leading whitespace is never meaningful in an answer, so this is safe.
    while let first = cleaned.first, first == " " || first == "\n" { cleaned.removeFirst() }
    return cleaned
  }
}

/// Gemini sometimes returns its Dictate Prompt plan as visible text: its own response part, or
/// glued onto the answer with no space. Nonisolated so the speech service can call it.
nonisolated enum LeakedPlanningStrip {
  /// Labels a real answer would hardly carry. Only these (or a "The user <verb>" line) cost text.
  private static let clearLabels = [
    "Notice from the audio",
    "User voice style",
    "Voice style",
    "Check prompt constraints",
    "Check constraints",
    "Selected text",
    "Voice instruction",
  ]

  /// English planning labels. A line matches only when the label is followed by ":".
  /// The weak ones mark a paragraph as planning-shaped but never cost text on their own.
  private static let labels = clearLabels + [
    "Constraints",
    "Formatting",
    "Details",
    "Content",
    "Plan",
    "Draft",
    "Drafting",
    "Instruction",
    "Task",
    "Output",
    "Final answer",
  ]

  /// What follows "The user " in a planning header. Without one of these it is a normal sentence.
  private static let planningVerbs = [
    "wants", "asks", "asked", "dictates", "dictated", "requests", "requested", "instructs",
    "instructed", "is asking", "is dictating", "is requesting", "would like",
  ]

  /// One leading list marker. A bulleted label counts only inside a paragraph that has two of them.
  private static let listMarkers = ["- ", "* ", "• "]

  /// Header whose following lines are the answer, not more planning. "Final" is not one of these.
  private static let headerOnlyAnswerLabels = ["drafting", "draft", "output", "final answer"]

  private static let gluePunctuation: Set<Character> = [".", "!", "?", ":", ")"]

  /// True when the first non-empty line is an English planning header.
  /// "The user <verb>" is case-sensitive. Labels are case-insensitive and may have text after the colon.
  /// A bulleted label counts only when its paragraph has at least two bulleted label lines.
  static func looksLikePlanning(_ text: String) -> Bool {
    var lineStart = text.startIndex
    while true {
      let lineEnd = text[lineStart...].firstIndex(of: "\n") ?? text.endIndex
      let line = text[lineStart..<lineEnd].trimmingCharacters(in: .whitespacesAndNewlines)
      if !line.isEmpty {
        if isUserHeader(line) { return true }
        return isLabelLine(line, in: paragraph(containing: lineStart, in: text))
      }
      if lineEnd == text.endIndex { return false }
      lineStart = text.index(after: lineEnd)
    }
  }

  /// Drops a leaked planning block from non-thought text parts, in order.
  /// Nothing is dropped unless the planning has a clear header. Separate planning parts are
  /// dropped whole. A plan glued to the answer is cut at the glue point, searched only in the
  /// leading planning paragraphs. Text we cannot separate is returned unchanged.
  static func strip(parts: [String]) -> String {
    let joined = parts.joined()
    if parts.count >= 2, looksLikePlanning(parts[0]) {
      guard let start = parts.indices.dropFirst().first(where: { !looksLikePlanning(parts[$0]) }),
        parts[..<start].contains(where: hasClearHeader)
      else { return joined }
      let kept = parts[start...].joined()
      logIfDropped(from: joined, to: kept, parts: parts)
      return kept
    }
    guard looksLikePlanning(joined) else { return joined }
    let notes = leadingPlanningParagraphs(in: joined)
    guard let lastNote = notes.last, notes.contains(where: { hasClearHeader(String($0)) }) else {
      return joined
    }
    // Lines under a bare "Drafting:" header are the answer, so no glue search then.
    if answerBelowHeaderOnlyLabel(in: String(lastNote)) == nil,
      let cut = gluedAnswerStart(in: joined[..<lastNote.endIndex])
    {
      let kept = String(joined[cut...])
      logIfDropped(from: joined, to: kept, parts: parts)
      return kept
    }
    // One agent reply is a single string: planning paragraphs, a blank line, then the answer.
    // Separate response parts take the branch above this function. One paragraph with no glue
    // stays whole (`Selected text: keep this whole note.`).
    if let kept = answerAfterBlankLine(in: joined) {
      logIfDropped(from: joined, to: kept, parts: parts)
      return kept
    }
    return joined
  }

  /// True when some line is a "The user <verb>" header or a label line with a clear label.
  private static func hasClearHeader(_ notes: String) -> Bool {
    var lineStart = notes.startIndex
    while true {
      let lineEnd = notes[lineStart...].firstIndex(of: "\n") ?? notes.endIndex
      let line = notes[lineStart..<lineEnd].trimmingCharacters(in: .whitespacesAndNewlines)
      if isUserHeader(line)
        || isLabelLine(line, in: paragraph(containing: lineStart, in: notes), among: clearLabels)
      {
        return true
      }
      if lineEnd == notes.endIndex { return false }
      lineStart = notes.index(after: lineEnd)
    }
  }

  /// "The user " followed by a planning verb as a whole word.
  private static func isUserHeader(_ trimmedLine: String) -> Bool {
    let prefix = "The user "
    guard trimmedLine.hasPrefix(prefix) else { return false }
    let rest = trimmedLine.dropFirst(prefix.count)
    return planningVerbs.contains { verb in
      guard rest.hasPrefix(verb) else { return false }
      guard let next = rest.dropFirst(verb.count).first else { return true }
      return !next.isLetter && !next.isNumber
    }
  }

  /// The leading non-empty paragraphs that look like planning, as slices of `text`.
  private static func leadingPlanningParagraphs(in text: String) -> [Substring] {
    var notes: [Substring] = []
    var start = text.startIndex
    while true {
      let separator = text.range(of: "\n\n", range: start..<text.endIndex)
      let paragraph = text[start..<(separator?.lowerBound ?? text.endIndex)]
      if !paragraph.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        guard looksLikePlanning(String(paragraph)) else { break }
        notes.append(paragraph)
      }
      guard let separator else { break }
      start = separator.upperBound
    }
    return notes
  }

  /// Drops leading planning paragraphs once a later paragraph is not planning.
  /// When the last planning paragraph is only a "Drafting:", "Draft:", "Output:" or
  /// "Final answer:" header plus following lines, those lines start the answer.
  /// "Drafting:" and "Draft:" then drop an earlier draft of similar length.
  /// Nil when the text does not split into planning followed by an answer.
  private static func answerAfterBlankLine(in text: String) -> String? {
    let paragraphs = text
      .components(separatedBy: "\n\n")
      .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    guard paragraphs.count >= 2, looksLikePlanning(paragraphs[0]) else { return nil }

    let firstAnswer = paragraphs.indices.first { !looksLikePlanning(paragraphs[$0]) }
    let lastPlanning: Int
    if let firstAnswer, firstAnswer > paragraphs.startIndex {
      lastPlanning = firstAnswer - 1
    } else if firstAnswer == nil {
      lastPlanning = paragraphs.count - 1
    } else {
      return nil
    }

    if let peeled = answerBelowHeaderOnlyLabel(in: paragraphs[lastPlanning]) {
      var pieces = [peeled.body]
      let rest = lastPlanning + 1
      if rest < paragraphs.count {
        pieces.append(contentsOf: paragraphs[rest...])
      }
      let answer = pieces.joined(separator: "\n\n")
      if peeled.dropEarlierDraft {
        return dropEarlierDraft(in: answer)
      }
      return answer
    }

    guard let firstAnswer, firstAnswer > paragraphs.startIndex else { return nil }
    return paragraphs[firstAnswer...].joined(separator: "\n\n")
  }

  /// The last planning paragraph is a bare drafting/output header, and the answer is the lines under it.
  /// Only "Drafting:" and "Draft:" ask the caller to drop an earlier draft.
  private static func answerBelowHeaderOnlyLabel(in paragraph: String) -> (body: String, dropEarlierDraft: Bool)? {
    var lineStart = paragraph.startIndex
    while true {
      let lineEnd = paragraph[lineStart...].firstIndex(of: "\n") ?? paragraph.endIndex
      let firstLine = paragraph[lineStart..<lineEnd].trimmingCharacters(in: .whitespacesAndNewlines)
      if !firstLine.isEmpty {
        let normalized = firstLine.lowercased()
        guard let label = headerOnlyAnswerLabels.first(where: { normalized == $0 + ":" }) else { return nil }
        guard lineEnd < paragraph.endIndex else { return nil }
        let body = String(paragraph[paragraph.index(after: lineEnd)...])
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let dropsDraft = label == "drafting" || label == "draft"
        return (body, dropsDraft)
      }
      if lineEnd == paragraph.endIndex { return nil }
      lineStart = paragraph.index(after: lineEnd)
    }
  }

  /// When a "Drafting:" or "Draft:" header introduced the answer, a repeated opening line can mark
  /// a second version glued to the first. Keep the last one when the two lengths are similar.
  private static func dropEarlierDraft(in answer: String) -> String {
    guard let opening = firstNonEmptyTrimmedLine(in: answer), opening.count >= 6 else { return answer }
    guard let first = answer.range(of: opening) else { return answer }
    var search = first.upperBound
    var last: Range<String.Index>?
    while search < answer.endIndex, let found = answer.range(of: opening, range: search..<answer.endIndex) {
      last = found
      search = found.upperBound
    }
    guard let last else { return answer }
    let draft = answer[..<last.lowerBound]
    let finalText = answer[last.lowerBound...]
    let draftCount = draft.count
    let finalCount = finalText.count
    guard draftCount > 0, finalCount * 2 >= draftCount, finalCount <= draftCount * 2 else { return answer }
    DebugLogger.logWarning("PROMPT-LEAK: dropped earlier draft (\(draftCount) chars)")
    return String(finalText)
  }

  /// A planning label line, its label taken from `candidates`. A leading "- ", "* " or "• " counts
  /// only when `paragraph` has at least two bulleted label lines (any label).
  /// A label with no marker always counts.
  private static func isLabelLine(
    _ line: String, in paragraph: String, among candidates: [String] = labels
  ) -> Bool {
    if matchesLabelPrefix(line, among: candidates) { return true }
    guard let rest = textAfterOneListMarker(line), matchesLabelPrefix(rest, among: candidates) else {
      return false
    }
    return bulletedLabelLineCount(in: paragraph) >= 2
  }

  private static func matchesLabelPrefix(_ line: String, among candidates: [String] = labels) -> Bool {
    let lower = line.lowercased()
    for label in candidates where lower.hasPrefix(label.lowercased() + ":") {
      return true
    }
    return false
  }

  private static func textAfterOneListMarker(_ line: String) -> String? {
    for marker in listMarkers where line.hasPrefix(marker) {
      return String(line.dropFirst(marker.count))
    }
    return nil
  }

  private static func bulletedLabelLineCount(in paragraph: String) -> Int {
    var count = 0
    var lineStart = paragraph.startIndex
    while true {
      let lineEnd = paragraph[lineStart...].firstIndex(of: "\n") ?? paragraph.endIndex
      let trimmed = paragraph[lineStart..<lineEnd].trimmingCharacters(in: .whitespacesAndNewlines)
      if let rest = textAfterOneListMarker(trimmed), matchesLabelPrefix(rest) {
        count += 1
      }
      if lineEnd == paragraph.endIndex { break }
      lineStart = paragraph.index(after: lineEnd)
    }
    return count
  }

  /// The paragraph that holds `index`, split on a blank line the same way `answerAfterBlankLine` does.
  private static func paragraph(containing index: String.Index, in text: String) -> String {
    let start: String.Index
    if let separator = text[..<index].range(of: "\n\n", options: .backwards) {
      start = separator.upperBound
    } else {
      start = text.startIndex
    }
    let end: String.Index
    if let separator = text[index...].range(of: "\n\n") {
      end = separator.lowerBound
    } else {
      end = text.endIndex
    }
    return String(text[start..<end])
  }

  private static func firstNonEmptyTrimmedLine(in text: String) -> String? {
    var lineStart = text.startIndex
    while true {
      let lineEnd = text[lineStart...].firstIndex(of: "\n") ?? text.endIndex
      let trimmed = text[lineStart..<lineEnd].trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty { return String(trimmed) }
      if lineEnd == text.endIndex { return nil }
      lineStart = text.index(after: lineEnd)
    }
  }

  /// Index of the uppercase letter that starts the answer, where punctuation is glued to it.
  /// Searches `notes` only, a slice sharing its indices with the full text.
  /// The word before the punctuation must be at least 3 characters and end in a lowercase letter
  /// or digit, so "U.S.", "Dr.Meyer" and similar abbreviations never cut a real answer.
  private static func gluedAnswerStart(in notes: Substring) -> String.Index? {
    var index = notes.startIndex
    while index < notes.endIndex {
      let next = notes.index(after: index)
      if next < notes.endIndex, gluePunctuation.contains(notes[index]), notes[next].isUppercase,
        isGlueWord(endingBefore: index, in: notes)
      {
        return next
      }
      index = next
    }
    return nil
  }

  private static func isGlueWord(endingBefore punctuation: String.Index, in notes: Substring) -> Bool {
    var count = 0
    var cursor = punctuation
    var last: Character?
    while cursor > notes.startIndex {
      let previous = notes.index(before: cursor)
      let character = notes[previous]
      guard character.isLetter || character.isNumber else { break }
      if last == nil { last = character }
      count += 1
      cursor = previous
    }
    guard count >= 3, let last else { return false }
    return last.isLowercase || last.isNumber
  }

  private static func logIfDropped(from original: String, to kept: String, parts: [String]) {
    let droppedChars = original.count - kept.count
    guard droppedChars > 0 else { return }
    DebugLogger.logWarning("PROMPT-LEAK: dropped planning block (\(droppedChars) chars, parts=\(parts.count))")
  }
}

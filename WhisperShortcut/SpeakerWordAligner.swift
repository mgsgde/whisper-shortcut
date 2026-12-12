import Foundation

/// One cloud or Parakeet word. Times are chunk-local seconds.
struct AlignedWord: Equatable, Sendable {
  var text: String
  var start: TimeInterval
  var end: TimeInterval
  var label: String
}

/// Turns cloud transcript words into `Speaker n:` lines using Parakeet word times
/// and meeting-speaker segments. No audio and no model: the diarizer hands it plain values.
enum SpeakerWordAligner {

  /// Joins SentencePiece pieces into words. A piece that starts with a space or "▁" starts a word.
  static func words(
    fromTokens tokens: [(token: String, start: Double, end: Double)]
  ) -> [(text: String, start: TimeInterval, end: TimeInterval)] {
    var words: [(text: String, start: TimeInterval, end: TimeInterval)] = []
    var current = ""
    var wordStart = 0.0
    var wordEnd = 0.0

    func flush() {
      let trimmed = current.trimmingCharacters(in: .whitespaces)
      guard !trimmed.isEmpty else { return }
      words.append((trimmed, wordStart, wordEnd))
    }

    for token in tokens {
      let piece = token.token
      if piece.isEmpty || piece == "<blank>" || piece == "<pad>" || piece == "<unk>" {
        continue
      }
      let startsNew = isWordBoundary(piece) || current.isEmpty
      if startsNew && !current.isEmpty {
        flush()
        current = ""
      }
      if startsNew {
        current = stripWordBoundary(piece)
        wordStart = token.start
      } else {
        current += piece
      }
      wordEnd = token.end
    }
    flush()
    return words
  }

  /// `Speaker n:` lines. One speaker labels the whole cloud text. No segments leaves it unlabeled.
  /// An empty Parakeet word list labels the whole text with the speaker who spoke the most.
  static func label(
    cloudText: String,
    parakeetWords: [(text: String, start: TimeInterval, end: TimeInterval)],
    segments: [MeetingSpeakerSegment]
  ) -> (text: String, words: [AlignedWord]?) {
    let cloud = cloudText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cloud.isEmpty else { return ("", nil) }
    guard !segments.isEmpty else { return (cloud, nil) }

    let labels = orderedLabels(in: segments)
    if labels.count == 1, let only = labels.first {
      return (line(only, cloud), nil)
    }
    guard let majority = majorityLabel(in: segments) else { return (cloud, nil) }
    guard !parakeetWords.isEmpty else { return (line(majority, cloud), nil) }

    let cloudWords = cloud.split(whereSeparator: \.isWhitespace).map(String.init)
    guard !cloudWords.isEmpty else { return (cloud, nil) }

    var labeled = assignSpeakers(
      cloudWords: cloudWords, parakeetWords: parakeetWords, segments: segments, majority: majority)
    snapSpeakerChanges(in: &labeled)
    let text = mergeTurns(labeled)
    let words = labeled.map {
      AlignedWord(text: $0.text, start: $0.start, end: $0.end, label: $0.label)
    }
    return (text, words)
  }

  // MARK: - Alignment

  private struct TimedCloudWord {
    var text: String
    var start: TimeInterval
    var end: TimeInterval
    var label: String
    /// True when the times come from a matched Parakeet word (an anchor).
    var anchored: Bool
  }

  private static func assignSpeakers(
    cloudWords: [String],
    parakeetWords: [(text: String, start: TimeInterval, end: TimeInterval)],
    segments: [MeetingSpeakerSegment],
    majority: String
  ) -> [TimedCloudWord] {
    let cloudNorm = cloudWords.map(normalize)
    let parakeetNorm = parakeetWords.map { normalize($0.text) }
    let pairs = align(cloudNorm, to: parakeetNorm)

    var words: [TimedCloudWord] = cloudWords.enumerated().map { index, text in
      if let parakeetIndex = pairs[index], parakeetWords.indices.contains(parakeetIndex) {
        let timed = parakeetWords[parakeetIndex]
        let label = speaker(at: midpoint(timed.start, timed.end), in: segments) ?? majority
        return TimedCloudWord(
          text: text, start: timed.start, end: timed.end, label: label, anchored: true)
      }
      return TimedCloudWord(text: text, start: 0, end: 0, label: majority, anchored: false)
    }

    fillUnmatchedRuns(in: &words, segments: segments, majority: majority)
    return words
  }

  /// Myers diff (`difference(from:)`) over the normalised words. Value is the Parakeet index, or
  /// nil when the cloud word has no match.
  private static func align(_ cloud: [String], to parakeet: [String]) -> [Int?] {
    let diff = cloud.difference(from: parakeet)
    var inserted = Set<Int>()
    var removed = Set<Int>()
    for change in diff {
      switch change {
      case .insert(let offset, _, _):
        inserted.insert(offset)
      case .remove(let offset, _, _):
        removed.insert(offset)
      }
    }
    var pairs = [Int?](repeating: nil, count: cloud.count)
    var cloudIndex = 0
    var parakeetIndex = 0
    while cloudIndex < cloud.count {
      if inserted.contains(cloudIndex) {
        cloudIndex += 1
        continue
      }
      while parakeetIndex < parakeet.count && removed.contains(parakeetIndex) {
        parakeetIndex += 1
      }
      if parakeetIndex < parakeet.count {
        pairs[cloudIndex] = parakeetIndex
        parakeetIndex += 1
      }
      cloudIndex += 1
    }
    return pairs
  }

  private static func fillUnmatchedRuns(
    in words: inout [TimedCloudWord],
    segments: [MeetingSpeakerSegment],
    majority: String
  ) {
    var index = 0
    while index < words.count {
      guard !words[index].anchored else {
        index += 1
        continue
      }
      let runStart = index
      while index < words.count && !words[index].anchored { index += 1 }
      let runEnd = index
      let left = runStart > 0 ? words[runStart - 1] : nil
      let right = runEnd < words.count ? words[runEnd] : nil
      let count = runEnd - runStart
      if let left, let right, left.label == right.label {
        for cursor in runStart..<runEnd {
          words[cursor].label = left.label
          let span = interpolatedSpan(indexInRun: cursor - runStart, count: count, left: left, right: right)
          words[cursor].start = span.start
          words[cursor].end = span.end
        }
        continue
      }
      if let left, right == nil {
        for cursor in runStart..<runEnd { words[cursor].label = left.label }
        continue
      }
      if let right, left == nil {
        for cursor in runStart..<runEnd { words[cursor].label = right.label }
        continue
      }
      guard let left, let right else {
        for cursor in runStart..<runEnd { words[cursor].label = majority }
        continue
      }
      let leftTime = midpoint(left.start, left.end)
      let rightTime = midpoint(right.start, right.end)
      for cursor in runStart..<runEnd {
        let step = cursor - runStart
        let time = leftTime + (rightTime - leftTime) * Double(step + 1) / Double(count + 1)
        words[cursor].label = speaker(at: time, in: segments) ?? majority
        let span = interpolatedSpan(indexInRun: step, count: count, left: left, right: right)
        words[cursor].start = span.start
        words[cursor].end = span.end
      }
    }
  }

  private static func interpolatedSpan(
    indexInRun: Int, count: Int, left: TimedCloudWord, right: TimedCloudWord
  ) -> (start: TimeInterval, end: TimeInterval) {
    let span = max(0, right.start - left.end)
    let start = left.end + span * Double(indexInRun) / Double(count)
    let end = left.end + span * Double(indexInRun + 1) / Double(count)
    return (start, end)
  }

  /// Moves each speaker change onto the nearest sentence end within ±3 words, when one exists.
  private static func snapSpeakerChanges(in words: inout [TimedCloudWord]) {
    var index = 1
    while index < words.count {
      guard words[index].label != words[index - 1].label else {
        index += 1
        continue
      }
      let boundaryAfter = index - 1
      let oldLabel = words[boundaryAfter].label
      let newLabel = words[index].label
      var best: Int?
      var bestDistance = Int.max
      let lower = max(0, boundaryAfter - 3)
      let upper = min(words.count - 1, boundaryAfter + 3)
      for candidate in lower...upper where isSentenceEnd(words[candidate].text) {
        let distance = abs(candidate - boundaryAfter)
        if distance < bestDistance {
          bestDistance = distance
          best = candidate
        }
      }
      if let sentenceEnd = best, sentenceEnd != boundaryAfter {
        if sentenceEnd > boundaryAfter {
          for cursor in (boundaryAfter + 1)...sentenceEnd {
            words[cursor].label = oldLabel
          }
        } else {
          for cursor in (sentenceEnd + 1)...boundaryAfter {
            words[cursor].label = newLabel
          }
        }
        index = sentenceEnd + 1
      } else {
        index += 1
      }
    }
  }

  private static func mergeTurns(_ words: [TimedCloudWord]) -> String {
    var lines: [(label: String, text: String)] = []
    for word in words {
      if lines.last?.label == word.label {
        lines[lines.count - 1].text += " " + word.text
      } else {
        lines.append((word.label, word.text))
      }
    }
    return lines.map { "\($0.label): \($0.text)" }.joined(separator: "\n")
  }

  private static func line(_ label: String, _ cloud: String) -> String {
    let collapsed = cloud.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    return "\(label): \(collapsed)"
  }

  // MARK: - Speakers and text

  static func speaker(at time: TimeInterval, in segments: [MeetingSpeakerSegment]) -> String? {
    if let containing = segments.first(where: { time >= $0.start && time < $0.end }) {
      return containing.label
    }
    return segments.min { distance(time, $0) < distance(time, $1) }?.label
  }

  private static func distance(_ time: TimeInterval, _ segment: MeetingSpeakerSegment) -> TimeInterval {
    if time < segment.start { return segment.start - time }
    if time > segment.end { return time - segment.end }
    return 0
  }

  private static func majorityLabel(in segments: [MeetingSpeakerSegment]) -> String? {
    var seconds: [String: Double] = [:]
    var order: [String] = []
    for segment in segments {
      if seconds[segment.label] == nil { order.append(segment.label) }
      seconds[segment.label, default: 0] += max(0, segment.end - segment.start)
    }
    var best: String?
    var bestSeconds = -1.0
    for label in order {
      let spoken = seconds[label] ?? 0
      if spoken > bestSeconds {
        bestSeconds = spoken
        best = label
      }
    }
    return best
  }

  private static func orderedLabels(in segments: [MeetingSpeakerSegment]) -> [String] {
    var seen: [String] = []
    for segment in segments where !seen.contains(segment.label) {
      seen.append(segment.label)
    }
    return seen
  }

  static func normalize(_ word: String) -> String {
    let scalars = word.lowercased().unicodeScalars.filter {
      !CharacterSet.punctuationCharacters.contains($0) && !CharacterSet.symbols.contains($0)
    }
    return String(String.UnicodeScalarView(scalars))
  }

  private static func midpoint(_ start: TimeInterval, _ end: TimeInterval) -> TimeInterval {
    (start + end) / 2
  }

  private static func isWordBoundary(_ token: String) -> Bool {
    token.hasPrefix("▁") || token.hasPrefix(" ")
  }

  private static func stripWordBoundary(_ token: String) -> String {
    guard isWordBoundary(token) else { return token }
    return String(token.dropFirst())
  }

  private static func isSentenceEnd(_ word: String) -> Bool {
    guard let last = word.last else { return false }
    return ".?!…".contains(last)
  }
}


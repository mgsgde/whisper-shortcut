import Foundation

/// One diarized span inside a chunk, still wearing the chunk-local speaker id.
/// Embeddings are biometric: callers must not log them.
struct LocalSpeakerSegment: Equatable, Sendable {
  var start: TimeInterval
  var end: TimeInterval
  var localSpeakerId: String
  var embedding: [Float]
}

/// A span after it has been mapped onto a meeting-wide speaker label.
struct MeetingSpeakerSegment: Equatable, Sendable {
  var start: TimeInterval
  var end: TimeInterval
  var label: String
}

/// One voice for the whole meeting. The centroid is L2-normalised.
/// `speechSeconds` is the weight of that centroid, not a second copy of the audio.
struct MeetingSpeaker: Equatable, Sendable {
  var label: String
  var centroid: [Float]
  var speechSeconds: Double
}

/// Maps each chunk's local speakers onto stable "Speaker 1", "Speaker 2", … labels.
///
/// A local speaker becomes the meeting speaker whose centroid is closest when that cosine is
/// at least `matchThreshold`, and otherwise a new label in order of first appearance.
/// A local speaker with under `minimumSpeechSeconds` in the chunk is not created; its spans
/// go to the nearest meeting speaker that already exists.
struct MeetingSpeakerRegistry: Equatable, Sendable {
  static let matchThreshold: Float = 0.5
  static let minimumSpeechSeconds: Double = 1.0

  private(set) var speakers: [MeetingSpeaker] = []

  init(speakers: [MeetingSpeaker] = []) {
    self.speakers = speakers
  }

  /// Maps `segments` (chunk-local times) onto meeting labels and updates centroids.
  /// Spans that cannot be labeled (a short voice and no meeting speaker yet) are dropped.
  mutating func assign(_ segments: [LocalSpeakerSegment]) -> [MeetingSpeakerSegment] {
    let groups = Self.groups(in: segments)
    var labelByLocal: [String: String] = [:]
    let longs = groups.filter { $0.speechSeconds >= Self.minimumSpeechSeconds }
    let shorts = groups.filter { $0.speechSeconds < Self.minimumSpeechSeconds }

    for group in longs.sorted(by: { $0.firstStart < $1.firstStart }) {
      labelByLocal[group.localSpeakerId] = matchOrCreate(group)
    }
    for group in shorts {
      guard let nearest = nearestExistingLabel(to: group.centroid) else { continue }
      labelByLocal[group.localSpeakerId] = nearest
    }

    return segments.compactMap { segment in
      guard let label = labelByLocal[segment.localSpeakerId] else { return nil }
      return MeetingSpeakerSegment(start: segment.start, end: segment.end, label: label)
    }
  }

  /// Assigns on a copy. The copy replaces this registry only when `cloudText` contains speech.
  /// A failed transcription or `noSpeechDetected` (empty text) leaves speakers and centroids alone.
  mutating func commit(
    _ segments: [LocalSpeakerSegment], cloudText: String
  ) -> [MeetingSpeakerSegment] {
    let trimmed = cloudText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return [] }
    var trial = self
    let mapped = trial.assign(segments)
    self = trial
    return mapped
  }

  private mutating func matchOrCreate(_ group: Group) -> String {
    if let index = bestMatchIndex(for: group.centroid),
      Self.cosine(speakers[index].centroid, group.centroid) >= Self.matchThreshold
    {
      let speaker = speakers[index]
      speakers[index].centroid = Self.weightedCentroid(
        speaker.centroid, seconds: speaker.speechSeconds,
        group.centroid, seconds: group.speechSeconds)
      speakers[index].speechSeconds += group.speechSeconds
      return speaker.label
    }
    let label = "Speaker \(nextNumber)"
    speakers.append(MeetingSpeaker(
      label: label, centroid: group.centroid, speechSeconds: group.speechSeconds))
    return label
  }

  private func nearestExistingLabel(to centroid: [Float]) -> String? {
    guard let index = bestMatchIndex(for: centroid) else { return nil }
    return speakers[index].label
  }

  private func bestMatchIndex(for centroid: [Float]) -> Int? {
    var best: (index: Int, score: Float)?
    for (index, speaker) in speakers.enumerated() {
      let score = Self.cosine(speaker.centroid, centroid)
      if best == nil || score > best!.score {
        best = (index, score)
      }
    }
    return best?.index
  }

  private var nextNumber: Int {
    let numbers = speakers.compactMap { speaker -> Int? in
      let prefix = "Speaker "
      guard speaker.label.hasPrefix(prefix) else { return nil }
      return Int(speaker.label.dropFirst(prefix.count))
    }
    return (numbers.max() ?? 0) + 1
  }

  private struct Group {
    var localSpeakerId: String
    var centroid: [Float]
    var speechSeconds: Double
    var firstStart: TimeInterval
  }

  private static func groups(in segments: [LocalSpeakerSegment]) -> [Group] {
    struct Acc {
      var parts: [(embedding: [Float], seconds: Double)] = []
      var firstStart: TimeInterval = .infinity
    }
    var order: [String] = []
    var acc: [String: Acc] = [:]
    for segment in segments {
      let seconds = segment.end - segment.start
      guard seconds > 0, !segment.embedding.isEmpty else { continue }
      var item = acc[segment.localSpeakerId] ?? Acc()
      if acc[segment.localSpeakerId] == nil {
        order.append(segment.localSpeakerId)
      }
      item.parts.append((Self.normalize(segment.embedding), seconds))
      item.firstStart = min(item.firstStart, segment.start)
      acc[segment.localSpeakerId] = item
    }
    return order.compactMap { id in
      guard let item = acc[id],
        let centroid = weightedParts(item.parts)
      else { return nil }
      let seconds = item.parts.reduce(0.0) { $0 + $1.seconds }
      return Group(
        localSpeakerId: id, centroid: centroid, speechSeconds: seconds, firstStart: item.firstStart)
    }
  }

  /// Duration-weighted mean of already-normalised vectors, normalised again.
  static func weightedCentroid(
    _ left: [Float], seconds leftSeconds: Double,
    _ right: [Float], seconds rightSeconds: Double
  ) -> [Float] {
    weightedParts([(left, leftSeconds), (right, rightSeconds)]) ?? left
  }

  private static func weightedParts(_ parts: [(embedding: [Float], seconds: Double)]) -> [Float]? {
    guard let dim = parts.first?.embedding.count, dim > 0 else { return nil }
    var sum = [Float](repeating: 0, count: dim)
    var weight = 0.0
    for part in parts {
      guard part.embedding.count == dim, part.seconds > 0 else { continue }
      let scale = Float(part.seconds)
      for index in 0..<dim {
        sum[index] += part.embedding[index] * scale
      }
      weight += part.seconds
    }
    guard weight > 0 else { return nil }
    return Self.normalize(sum)
  }

  static func normalize(_ vector: [Float]) -> [Float] {
    var squares: Float = 0
    for value in vector { squares += value * value }
    let norm = sqrt(squares)
    guard norm > 0 else { return vector }
    return vector.map { $0 / norm }
  }

  static func cosine(_ left: [Float], _ right: [Float]) -> Float {
    guard left.count == right.count, !left.isEmpty else { return -1 }
    var dot: Float = 0
    for index in 0..<left.count {
      dot += left[index] * right[index]
    }
    return dot
  }
}

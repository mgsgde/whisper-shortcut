import Foundation

/// Decides when the recording pill says that it is still recording although nobody speaks.
///
/// Six recordings of one to ten minutes were left running by accident in December 2026 and came
/// back with almost no words (ledger I31). The level alone cannot tell them apart, because most
/// had a video or a room in the background. What was *recognised* can: the recorder cuts at every
/// pause and the pieces are transcribed while the recording runs.
///
/// The hint shows when the last `window` seconds held fewer than `minWords` recognised words. A
/// piece without a result (still in flight, failed, or a model that only transcribes after Stop)
/// is unknown, and an unknown piece never produces the hint. It never stops the recording: long
/// pauses for thinking are normal.
///
/// Pure, all times in seconds since the recording started.
struct RecordingSpeechWatch {
  static let window: TimeInterval = 45
  static let minWords = 3

  private struct Piece {
    let url: URL
    let end: TimeInterval
    var words: Int?
  }
  private var pieces: [Piece] = []

  /// The recorder cut a piece at a pause. A silent one is never transcribed, so it counts as heard.
  mutating func pieceEnded(_ url: URL, at end: TimeInterval, isSilent: Bool) {
    pieces.append(Piece(url: url, end: end, words: isSilent ? 0 : nil))
  }

  /// The piece came back; `text` is "" when it held no speech. An unknown URL belongs to an
  /// earlier recording and is ignored.
  mutating func pieceHeard(_ url: URL, text: String) {
    guard let index = pieces.firstIndex(where: { $0.url == url }) else { return }
    pieces[index].words = text.split(whereSeparator: \.isWhitespace).count
  }

  var showsHint: Bool {
    guard let now = pieces.last(where: { $0.words != nil })?.end, now >= Self.window else {
      return false
    }
    // `<= now` leaves out a piece that ended later and is still in flight.
    let recent = pieces.filter { $0.end > now - Self.window && $0.end <= now }
    guard recent.allSatisfy({ $0.words != nil }) else { return false }
    return recent.reduce(0) { $0 + ($1.words ?? 0) } < Self.minWords
  }
}

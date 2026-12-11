import Foundation

/// Decides when a live meeting is receiving speech but appending no transcript text.
///
/// The session owns the clock and the audio totals. This type only remembers whether the
/// current gap has already been announced, so a stall is reported once and a later gap can
/// be reported again after text comes back.
struct MeetingStallWatchdog {
  /// No appended transcript text for this long, with speech in the same gap, is a stall.
  static let noTextThreshold: TimeInterval = 180
  /// Speech-level audio (above the meeting silence threshold) required inside that gap.
  static let minimumSpeechSeconds: TimeInterval = 10
  /// How often the session asks. The notice can trail the threshold by one poll.
  static let pollInterval: TimeInterval = 15

  enum Decision: Equatable {
    case ok
    case stalled
    case recovered
  }

  private enum Phase {
    case watching
    case stalled
  }

  private var phase: Phase = .watching

  mutating func evaluate(now: Date, lastTextAt: Date, speechSecondsSinceText: TimeInterval) -> Decision {
    let elapsed = now.timeIntervalSince(lastTextAt)
    switch phase {
    case .stalled:
      // Text is back once the gap since the last append is shorter than a stall.
      if elapsed < Self.noTextThreshold {
        phase = .watching
        return .recovered
      }
      return .ok
    case .watching:
      guard elapsed >= Self.noTextThreshold,
        speechSecondsSinceText >= Self.minimumSpeechSeconds
      else { return .ok }
      phase = .stalled
      return .stalled
    }
  }
}

import Foundation
import Testing
@testable import WhisperShortcut_AppStore

/// One real diarizer plus Parakeet pass over two synthetic voices. Cloud text is the script,
/// injected through the labeler's existing closure, so the run does not call a transcription API.
///
/// Run it with `scripts/speaker-labels-live-test.sh`, not by hand. Enabled by
/// `build/speaker-live/config.json` while that file is younger than six hours, for the same
/// reason as `CohereLiveTranscriptionTests`: a shell export does not reach this sandboxed host,
/// and a leftover config must not download models inside `run-tests.sh`.
@Suite("Speaker labels live (opt-in)", .serialized)
struct SpeakerLabelsLiveTests {

  struct Config: Decodable {
    let audio: String
    let script: String
    let allowDownload: Bool
  }

  struct Turn: Decodable {
    let voice: String
    let text: String
    let start: Double
    let end: Double
  }

  private static let repoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent()
  private static let configURL = repoRoot.appendingPathComponent("build/speaker-live/config.json")

  private static var configIsFresh: Bool {
    guard
      let attributes = try? FileManager.default.attributesOfItem(atPath: configURL.path),
      let modified = attributes[.modificationDate] as? Date
    else { return false }
    return Date().timeIntervalSince(modified) < 6 * 3600
  }

  @Test(
    "Two synthetic voices alternate Speaker 1 and Speaker 2",
    .enabled(if: configIsFresh, "Run scripts/speaker-labels-live-test.sh to enable"),
    .timeLimit(.minutes(20)))
  @MainActor
  func live() async throws {
    setvbuf(stdout, nil, _IONBF, 0)
    let config = try JSONDecoder().decode(Config.self, from: Data(contentsOf: Self.configURL))
    let turns = try JSONDecoder().decode([Turn].self, from: Data(contentsOf: URL(fileURLWithPath: config.script)))
    for turn in turns {
      let start = String(format: "%.3f", turn.start)
      let end = String(format: "%.3f", turn.end)
      print("SPEAKER-LIVE\tscript\t\(turn.voice)\t\(start)\t\(end)\t\(turn.text)")
    }

    guard ParakeetBackend.isDownloaded else {
      let message = "Parakeet Ultra is not installed in the test host's container "
        + "(\(ParakeetBackend.ultraDirectory.path)). This test does not download it."
      print("SPEAKER-LIVE\tskip\t\(message)")
      Issue.record(Comment(rawValue: message))
      return
    }

    if !MeetingSpeakerDiarizer.modelsAreInstalled() {
      guard config.allowDownload else {
        Issue.record("speaker-diarization models are not installed, and this run does not allow a download.")
        return
      }
      print("SPEAKER-LIVE\tdownload\tstart")
      try await MeetingSpeakerDiarizer().ensureModelsInstalled()
      print("SPEAKER-LIVE\tdownload\tdone")
    }
    guard MeetingSpeakerDiarizer.modelsAreInstalled() else {
      Issue.record("speaker-diarization models are still not installed after the download helper ran.")
      return
    }

    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("speaker-live-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    MeetingListService.transcriptDirectoryOverride = directory
    defer {
      MeetingListService.transcriptDirectoryOverride = nil
      try? FileManager.default.removeItem(at: directory)
    }

    let stem = "speaker-live-\(UUID().uuidString)"
    let transcript = MeetingListService.transcriptURL(forStem: stem)
    let meetingsRoot = AppSupportPaths.whisperShortcutApplicationSupportURL()
      .appendingPathComponent(AppConstants.liveMeetingTranscriptDirectory).path
    guard transcript.path.hasPrefix(directory.path + "/"),
      !transcript.path.hasPrefix(meetingsRoot + "/")
    else {
      Issue.record("refusing to write a transcript outside the temp directory: \(transcript.path)")
      return
    }
    FileManager.default.createFile(atPath: transcript.path, contents: Data())

    let defaults = UserDefaults.standard
    let speakersKey = UserDefaultsKeys.liveMeetingRecognizeSpeakers
    let languageKey = UserDefaultsKeys.whisperLanguage
    let hadSpeakers = defaults.object(forKey: speakersKey) != nil
    let previousSpeakers = defaults.bool(forKey: speakersKey)
    let hadLanguage = defaults.object(forKey: languageKey) != nil
    let previousLanguage = defaults.string(forKey: languageKey)
    defaults.set(true, forKey: speakersKey)
    defaults.set(WhisperLanguage.de.rawValue, forKey: languageKey)
    defer {
      if hadSpeakers {
        defaults.set(previousSpeakers, forKey: speakersKey)
      } else {
        defaults.removeObject(forKey: speakersKey)
      }
      if hadLanguage, let previousLanguage {
        defaults.set(previousLanguage, forKey: languageKey)
      } else {
        defaults.removeObject(forKey: languageKey)
      }
      defaults.synchronize()
    }

    let scriptText = turns.map(\.text).joined(separator: " ")
    let audioURL = URL(fileURLWithPath: config.audio)
    let labeler = MeetingSpeakerLabeler()
    let labeled: String
    do {
      labeled = try await labeler.transcribe(
        audioURL: audioURL,
        chunkStart: 0,
        stem: stem,
        prompted: { _ in scriptText },
        plain: { _ in scriptText })
    } catch {
      await labeler.discard(stem: stem)
      throw error
    }

    let lines = labeled.split(separator: "\n", omittingEmptySubsequences: false)
      .map(String.init)
      .filter { !$0.isEmpty }
    for line in lines {
      print("SPEAKER-LIVE\t\(line)")
    }

    #expect(turns.count == 6, "the fixture has \(turns.count) turns")
    for turn in turns {
      #expect(turn.end > turn.start, "\(turn.voice) has no duration")
    }
    #expect(lines.count >= 4, "only \(lines.count) labeled lines:\n\(labeled)")
    for line in lines {
      #expect(
        line.range(of: #"^Speaker \d+: "#, options: .regularExpression) != nil,
        "line does not match ^Speaker \\d+: : \(line)")
    }
    let lineLabels = lines.compactMap(Self.speakerLabel)
    #expect(Set(lineLabels).count == 2, "labels: \(Set(lineLabels).sorted())")

    let outputWords = lines.flatMap { Self.words(of: Self.body(of: $0)) }
    let scriptWords = turns.flatMap { Self.words(of: $0.text) }
    #expect(
      outputWords == scriptWords,
      "labeled words diverged from the injected script\n\(labeled)")

    let assigned = Self.turnLabels(turns: turns, lines: lines)
    let voices = Self.voiceOrder(turns)
    #expect(voices.count == 2, "voices: \(voices)")
    let byVoice = Self.labelsByVoice(turns: turns, assigned: assigned)
    let modes = voices.map { Self.strictMajority(byVoice[$0] ?? []) }
    #expect(modes.allSatisfy { $0 != nil } && Set(modes.compactMap { $0 }).count == 2,
      "voice labels \(modes) from \(byVoice)")
    var matches = 0
    for (index, turn) in turns.enumerated() {
      guard let voiceIndex = voices.firstIndex(of: turn.voice),
        voiceIndex < modes.count,
        let expected = modes[voiceIndex],
        assigned.indices.contains(index),
        assigned[index] == expected
      else { continue }
      matches += 1
    }
    print("SPEAKER-LIVE\tmatches\t\(matches)/\(turns.count)")
    #expect(
      matches >= 5,
      "\(matches) of \(turns.count) turns followed the script. Assigned \(assigned). Output:\n\(labeled)")

    let document = try #require(
      MeetingSpeakerSidecar.load(stem: stem),
      "no sidecar was written for \(stem)")
    let sidecarLabels = document.speakers.map(\.label)
    print("SPEAKER-LIVE\tsidecar\t\(sidecarLabels.joined(separator: ","))")
    #expect(document.speakers.count == 2, "sidecar speakers: \(sidecarLabels)")
    #expect(Set(sidecarLabels).count == 2)

    await labeler.discard(stem: stem)
    #expect(!MeetingSpeakerSidecar.exists(stem: stem))
  }

  private static func speakerLabel(_ line: String) -> String? {
    guard let range = line.range(of: #"^Speaker \d+"#, options: .regularExpression) else { return nil }
    return String(line[range])
  }

  private static func body(of line: String) -> String {
    guard let colon = line.firstIndex(of: ":") else { return "" }
    return line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
  }

  private static func words(of text: String) -> [String] {
    text.split(whereSeparator: \.isWhitespace).map(String.init)
  }

  /// Majority label of each turn's words, in script order. Nil when the turn is split evenly
  /// or the labeled words ran out.
  private static func turnLabels(turns: [Turn], lines: [String]) -> [String?] {
    let labeled = lines.flatMap { line -> [(String, String)] in
      guard let label = speakerLabel(line) else { return [] }
      return words(of: body(of: line)).map { (label, $0) }
    }
    var cursor = 0
    return turns.map { turn in
      let count = words(of: turn.text).count
      guard count > 0, cursor + count <= labeled.count else { return nil }
      let slice = labeled[cursor..<(cursor + count)]
      cursor += count
      return strictMajority(slice.map(\.0))
    }
  }

  private static func voiceOrder(_ turns: [Turn]) -> [String] {
    var order: [String] = []
    for turn in turns where !order.contains(turn.voice) {
      order.append(turn.voice)
    }
    return order
  }

  private static func labelsByVoice(turns: [Turn], assigned: [String?]) -> [String: [String]] {
    var grouped: [String: [String]] = [:]
    for (turn, label) in zip(turns, assigned) {
      guard let label else { continue }
      grouped[turn.voice, default: []].append(label)
    }
    return grouped
  }

  private static func strictMajority(_ labels: [String]) -> String? {
    var counts: [String: Int] = [:]
    for label in labels {
      counts[label, default: 0] += 1
    }
    let sorted = counts.sorted { lhs, rhs in
      if lhs.value == rhs.value { return lhs.key < rhs.key }
      return lhs.value > rhs.value
    }
    guard let first = sorted.first else { return nil }
    if sorted.count > 1, sorted[1].value == first.value { return nil }
    return first.key
  }
}

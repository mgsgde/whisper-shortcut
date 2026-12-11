import Foundation
import Testing
@testable import WhisperShortcut_AppStore

/// Downloads Cohere Transcribe 2 and Nano into the app's model folder and transcribes the
/// practice dictations through `SpeechService.transcribe`, the same entry dictation uses.
///
/// Run it with `scripts/cohere-live-test.sh`, not by hand. Enabled by
/// `build/cohere-live/config.json` while that file is younger than six hours, for the same
/// reason as `DictationBenchmarkTests`: a shell export does not reach this sandboxed host, and
/// a leftover config must not start a multi-gigabyte download inside `run-tests.sh`.
@Suite("Cohere live transcription (opt-in)", .serialized)
struct CohereLiveTranscriptionTests {

  struct Config: Decodable {
    let models: [String]
    let audio: [String]
    let out: String
  }

  private static let anchorWords = ["Patient", "Befund", "Diagnose", "GdB", "Schulter"]

  private static let repoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent()
  private static let configURL = repoRoot.appendingPathComponent("build/cohere-live/config.json")

  private static var configIsFresh: Bool {
    guard
      let attributes = try? FileManager.default.attributesOfItem(atPath: configURL.path),
      let modified = attributes[.modificationDate] as? Date
    else { return false }
    return Date().timeIntervalSince(modified) < 6 * 3600
  }

  private static func seconds(_ value: TimeInterval) -> String {
    String(format: "%.3f", value)
  }

  /// The sandboxed host can read the checkout but not write it, and not an arbitrary path under
  /// the home directory. Prefer `preferred`. If that probe fails, use the test process's temp
  /// directory. The script copies that fallback to the requested output folder.
  private static func resolveOutDirectory(_ preferredPath: String) throws -> URL {
    let preferred = URL(fileURLWithPath: preferredPath, isDirectory: true)
    if writeProbe(in: preferred) { return preferred }
    let fallback = FileManager.default.temporaryDirectory
      .appendingPathComponent("cohere-live-transcripts", isDirectory: true)
    if writeProbe(in: fallback) {
      print("COHERE-LIVE\tout\tfallback\t\(fallback.path)")
      return fallback
    }
    throw NSError(
      domain: "CohereLiveTranscriptionTests", code: 1,
      userInfo: [NSLocalizedDescriptionKey:
        "cannot write transcripts to \(preferredPath) or \(fallback.path)"])
  }

  private static func writeProbe(in directory: URL) -> Bool {
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      let probe = directory.appendingPathComponent(".write-probe")
      try Data("ok".utf8).write(to: probe)
      try? FileManager.default.removeItem(at: probe)
      return true
    } catch {
      return false
    }
  }

  private static func unload(_ types: [CohereModelType]) async {
    for type in types {
      await CohereTranscribeModelLoader.shared.unload(type)
    }
  }

  @Test(
    "Practice dictations through SpeechService",
    .enabled(if: configIsFresh, "Run scripts/cohere-live-test.sh to enable"),
    .timeLimit(.minutes(120)))
  @MainActor
  func live() async throws {
    setvbuf(stdout, nil, _IONBF, 0)
    let config = try JSONDecoder().decode(Config.self, from: Data(contentsOf: Self.configURL))
    let outRoot = try Self.resolveOutDirectory(config.out)
    print("COHERE-LIVE\tout\t\(outRoot.path)")

    // The path reads `whisperLanguage` and does not take a language argument. "de" and "auto"
    // both stay. Anything else is set to German for this test only. Tests share the Dev
    // defaults, so the previous value is restored even when a file fails.
    let languageKey = UserDefaultsKeys.whisperLanguage
    let previousLanguage = UserDefaults.standard.string(forKey: languageKey)
    print("COHERE-LIVE\tlanguage\t\(previousLanguage ?? "(nil)")")
    let language = WhisperLanguage(rawValue: previousLanguage ?? "") ?? .auto
    let changedLanguage = language != .de && language != .auto
    if changedLanguage {
      UserDefaults.standard.set(WhisperLanguage.de.rawValue, forKey: languageKey)
      print("COHERE-LIVE\tlanguage\tset\tde")
    }
    defer {
      if changedLanguage {
        if let previousLanguage {
          UserDefaults.standard.set(previousLanguage, forKey: languageKey)
        } else {
          UserDefaults.standard.removeObject(forKey: languageKey)
        }
      }
    }

    // MenuBarController owns one SpeechService, built as SpeechService(clipboardManager:).
    // Transcription does not use the clipboard. The live roundtrip tests construct SpeechService()
    // the same way.
    let speech = SpeechService()
    var loaded: [CohereModelType] = []
    do {
      for raw in config.models {
        let model = try #require(TranscriptionModel(rawValue: raw), "unknown model \(raw)")
        let type = try #require(model.cohereModelType, "\(raw) is not a Cohere model")
        loaded.append(type)

        let alreadyOnDisk = CohereModelManager.shared.isModelAvailable(type)
        print("COHERE-LIVE\tdownload\t\(raw)\tstart\talreadyOnDisk=\(alreadyOnDisk)")
        let downloadStart = Date()
        try await CohereModelManager.shared.ensureReady(type)
        let downloadSeconds = Date().timeIntervalSince(downloadStart)
        let bytes = CohereModelManager.shared.getModelSize(type) ?? 0
        let megabytes = Double(bytes) / 1_048_576
        print(
          "COHERE-LIVE\tdownload\t\(raw)\t\(String(format: "%.1f", megabytes)) MB\t\(Self.seconds(downloadSeconds)) s")

        // ensureReady also loads the weights. Drop them so the first transcribe pays the cold
        // load. Later files of this model stay warm. The first file is not run a second time.
        await CohereTranscribeModelLoader.shared.unload(type)

        var combined = ""
        var reportedColdLoad = false
        for path in config.audio {
          let url = URL(fileURLWithPath: path)
          let name = url.lastPathComponent
          let audioSeconds = try #require(
            speech.getAudioDuration(url: url), "no duration for \(name)")
          let start = Date()
          let transcript = try await speech.transcribe(
            audioURL: url,
            preferredModel: model,
            cancellable: false,
            reportsProgress: false,
            punctuationMode: .spokenOnly)
          let wall = Date().timeIntervalSince(start)
          // MenuBarController applies OfflineTranscriptFinisher after transcribe
          // (the dictation job), not inside SpeechService.transcribe. Same call here.
          let finished = OfflineTranscriptFinisher.finish(
            transcript, model: model, mode: .spokenOnly)
          if !reportedColdLoad {
            // This wall is the cold load plus this file's decode. They are one call.
            print("COHERE-LIVE\tload\t\(raw)\tcold\t\(Self.seconds(wall)) s")
            reportedColdLoad = true
          }
          let chars = finished.count
          print(
            "COHERE-LIVE\t\(raw)\t\(name)\t\(Self.seconds(audioSeconds))\t\(Self.seconds(wall))\t\(chars)")
          let destination = outRoot
            .appendingPathComponent(raw, isDirectory: true)
            .appendingPathComponent(url.deletingPathExtension().lastPathComponent)
            .appendingPathExtension("txt")
          try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
          try finished.write(to: destination, atomically: true, encoding: .utf8)
          #expect(
            !finished.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            "\(raw) \(name) returned empty text")
          combined += finished + "\n"
        }
        let hit = Self.anchorWords.contains {
          combined.range(of: $0, options: .caseInsensitive) != nil
        }
        #expect(
          hit,
          "\(raw) transcript missed \(Self.anchorWords.joined(separator: ", "))")
      }
    } catch {
      await Self.unload(loaded)
      throw error
    }
    await Self.unload(loaded)
  }
}

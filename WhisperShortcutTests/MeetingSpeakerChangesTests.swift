import Foundation
import Testing

@testable import WhisperShortcut_AppStore

/// Rename, discard and resume come from the main thread. They must not wait for the labeler actor,
/// and the labeler must still apply them in the order they were made.
@MainActor
@Suite("Meeting speaker changes from the main thread", .serialized)
struct MeetingSpeakerChangesTests {

  @Test("Ending a meeting with a name does not wait for a busy labeler")
  func renameDoesNotWaitForTheLabeler() async throws {
    try await withPreservedRecordingMarker {
      let files = try MeetingFiles()
      defer { files.remove() }
      let labeler = MeetingSpeakerLabeler()
      await labeler.labelChunkForTesting(stem: files.stem, text: "one", chunkStart: 0)
      #expect(MeetingSpeakerSidecar.exists(stem: files.stem))

      var finished = 0
      let session = makeSession(labeler: labeler) { finished += 1 }
      session.beginSessionWithoutRecorder(transcriptFile: files.transcript)
      let busy = await BusyLabeler.occupy(labeler)
      session.end(preferredName: "Named", discard: false)
      session.stopSafetyNetForTesting?.perform()

      #expect(!busy.timedOut)
      #expect(finished == 1)
      // The files are in place when `finish()` returns, which starts post-processing from them.
      #expect(!FileManager.default.fileExists(atPath: files.transcript.path))
      #expect(!MeetingSpeakerSidecar.exists(stem: files.stem))
      #expect(FileManager.default.fileExists(atPath: files.renamedTranscript.path))
      #expect(MeetingSpeakerSidecar.exists(stem: files.renamedStem))
      await busy.release()
    }
  }

  @Test("Discarding does not wait for a busy labeler, and a late chunk does not bring the sidecar back")
  func discardDoesNotWaitForTheLabeler() async throws {
    try await withPreservedRecordingMarker {
      let files = try MeetingFiles()
      defer { files.remove() }
      let labeler = MeetingSpeakerLabeler()
      await labeler.labelChunkForTesting(stem: files.stem, text: "one", chunkStart: 0)

      var finished = 0
      let session = makeSession(labeler: labeler) { finished += 1 }
      session.beginSessionWithoutRecorder(transcriptFile: files.transcript)
      let busy = await BusyLabeler.occupy(labeler)
      session.end(preferredName: nil, discard: true)
      session.stopSafetyNetForTesting?.perform()

      #expect(!busy.timedOut)
      #expect(finished == 1)
      #expect(!FileManager.default.fileExists(atPath: files.transcript.path))
      #expect(!MeetingSpeakerSidecar.exists(stem: files.stem))
      await busy.release()

      await labeler.labelChunkForTesting(stem: files.stem, text: "late", chunkStart: 15)
      #expect(!MeetingSpeakerSidecar.exists(stem: files.stem))
    }
  }

  @Test("A resume followed by a rename is applied in that order")
  func resumeThenRenameKeepsTheirOrder() async throws {
    try await withSpeakerSetting(false) {
      let files = try MeetingFiles()
      defer { files.remove() }
      let labeler = MeetingSpeakerLabeler()
      await labeler.labelChunkForTesting(stem: files.stem, text: "one", chunkStart: 0)
      #expect(MeetingSpeakerSidecar.load(stem: files.stem)?.fullyLocal == true)

      let busy = await BusyLabeler.occupy(labeler)
      labeler.noteResume(stem: files.stem)
      #expect(labeler.rename(from: files.stem, to: files.renamedStem))
      #expect(!busy.timedOut)
      await busy.release()

      // Applied the other way round, the rename's sidecar would keep claiming that every chunk was
      // labeled locally: the resume would find no meeting under the old stem.
      await labeler.applyChanges()
      #expect(MeetingSpeakerSidecar.load(stem: files.renamedStem)?.fullyLocal == false)
      #expect(!MeetingSpeakerSidecar.exists(stem: files.stem))

      // The meeting moved with its history.
      await labeler.labelChunkForTesting(stem: files.renamedStem, text: "two", chunkStart: 15)
      #expect(MeetingSpeakerSidecar.load(stem: files.renamedStem)?.chunks.map(\.startTime) == [0, 15])
      #expect(!MeetingSpeakerSidecar.exists(stem: files.stem))
    }
  }

  @Test("A discard after a rename drops the renamed meeting")
  func renameThenDiscardKeepsTheirOrder() async throws {
    let files = try MeetingFiles()
    defer { files.remove() }
    let labeler = MeetingSpeakerLabeler()
    await labeler.labelChunkForTesting(stem: files.stem, text: "one", chunkStart: 0)

    let busy = await BusyLabeler.occupy(labeler)
    #expect(labeler.rename(from: files.stem, to: files.renamedStem))
    labeler.discard(stem: files.renamedStem)
    #expect(!busy.timedOut)
    await busy.release()

    #expect(!MeetingSpeakerSidecar.exists(stem: files.renamedStem))
    // A new meeting under that name starts without the discarded one's chunks.
    await labeler.labelChunkForTesting(stem: files.renamedStem, text: "new", chunkStart: 30)
    #expect(MeetingSpeakerSidecar.load(stem: files.renamedStem)?.chunks.map(\.startTime) == [30])
  }

  @Test("Renaming a meeting without a sidecar removes the one left at the new name")
  func renameRemovesAStaleTargetSidecar() throws {
    let files = try MeetingFiles()
    defer { files.remove() }
    try "[0:00] replaced\n\n".write(
      to: files.renamedTranscript, atomically: true, encoding: .utf8)
    try MeetingSpeakerSidecar.save(.init(fullyLocal: true), stem: files.renamedStem)

    #expect(MeetingSpeakerLabeler().rename(from: files.stem, to: files.renamedStem))

    #expect(FileManager.default.fileExists(atPath: files.renamedTranscript.path))
    #expect(!MeetingSpeakerSidecar.exists(stem: files.renamedStem))
  }

  @Test("Renaming a meeting with a sidecar replaces the one at the new name")
  func renameReplacesATargetSidecar() throws {
    let files = try MeetingFiles()
    defer { files.remove() }
    try MeetingSpeakerSidecar.save(.init(fullyLocal: true), stem: files.renamedStem)
    try MeetingSpeakerSidecar.save(.init(fullyLocal: false), stem: files.stem)

    #expect(MeetingSpeakerLabeler().rename(from: files.stem, to: files.renamedStem))

    #expect(!MeetingSpeakerSidecar.exists(stem: files.stem))
    #expect(MeetingSpeakerSidecar.load(stem: files.renamedStem)?.fullyLocal == false)
  }
}

// MARK: - Helpers

/// One transcript in the test host's meeting folder, plus the name `end(preferredName: "Named")`
/// gives it.
private struct MeetingFiles {
  let stem = "Meeting-speaker-changes-\(UUID().uuidString)"
  var renamedStem: String { "\(stem)-Named" }
  var transcript: URL { MeetingListService.transcriptURL(forStem: stem) }
  var renamedTranscript: URL { MeetingListService.transcriptURL(forStem: renamedStem) }

  init() throws {
    try FileManager.default.createDirectory(
      at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
    try "[0:00] Speaker 1: one\n\n".write(to: transcript, atomically: true, encoding: .utf8)
  }

  func remove() {
    for url in [transcript, renamedTranscript] {
      MeetingSpeakerSidecar.remove(beside: url)
      try? FileManager.default.removeItem(at: url)
    }
  }
}

extension MeetingSpeakerLabeler {
  /// Holds the actor's executor, as a long synchronous decode does.
  fileprivate func block(entered: @Sendable () -> Void, until release: DispatchSemaphore) {
    entered()
    _ = release.wait(timeout: .now() + BusyLabeler.limit)
  }
}

/// A labeler whose actor is stuck until `release()`. Gives up after `limit`, so code that waits for
/// the actor on the main thread fails the test instead of hanging it.
private final class BusyLabeler: @unchecked Sendable {
  static let limit: TimeInterval = 5
  private let semaphore = DispatchSemaphore(value: 0)
  private let deadline = Date().addingTimeInterval(limit)
  private var task: Task<Void, Never>?

  var timedOut: Bool { Date() >= deadline }

  static func occupy(_ labeler: MeetingSpeakerLabeler) async -> BusyLabeler {
    let busy = BusyLabeler()
    let semaphore = busy.semaphore
    await withCheckedContinuation { (entered: CheckedContinuation<Void, Never>) in
      busy.task = Task.detached {
        await labeler.block(entered: { entered.resume() }, until: semaphore)
      }
    }
    return busy
  }

  func release() async {
    semaphore.signal()
    await task?.value
  }
}

@MainActor
private func makeSession(
  labeler: MeetingSpeakerLabeler, onFinished: @escaping () -> Void
) -> LiveMeetingSession {
  LiveMeetingSession(
    transcribeChunk: { _ in "" },
    cleanUpAudioFile: { _ in },
    appStateIsRecordingMeeting: { false },
    onStopping: {},
    onFinished: onFinished,
    onBacklogChanged: {},
    stopSafetyNetDelay: 3600,
    postProcessingOverride: { _, _ in },
    presentEndedMeetingAlert: { _ in },
    speakerLabeler: labeler)
}

@MainActor
private func withSpeakerSetting(_ on: Bool, _ body: () async throws -> Void) async throws {
  let key = UserDefaultsKeys.liveMeetingRecognizeSpeakers
  let before = UserDefaults.standard.object(forKey: key)
  UserDefaults.standard.set(on, forKey: key)
  defer {
    if let before {
      UserDefaults.standard.set(before, forKey: key)
    } else {
      UserDefaults.standard.removeObject(forKey: key)
    }
  }
  try await body()
}

/// `stop()` deletes the recording marker. Put back whatever was there.
@MainActor
private func withPreservedRecordingMarker(_ body: () async throws -> Void) async throws {
  let url = AppSupportPaths.whisperShortcutApplicationSupportURL()
    .appendingPathComponent("live-meeting-recording.json")
  let before = try? Data(contentsOf: url)
  LiveMeetingTranscriptStore.shared.clearForNewMeeting()
  defer {
    LiveMeetingTranscriptStore.shared.clearForNewMeeting()
    if (try? Data(contentsOf: url)) == nil, let before {
      try? before.write(to: url, options: .atomic)
    }
  }
  try await body()
}

import Foundation

/// Whether a resumed meeting keeps the local path. The setting is read again on resume.
/// A local meeting stays local when the setting is still on, including when a chunk had no label.
enum MeetingSpeakerModeDecision {
  struct Resume: Equatable {
    var useLocal: Bool
    var fullyLocal: Bool
  }

  static func resume(fullyLocal: Bool, settingOn: Bool) -> Resume {
    if !settingOn { return Resume(useLocal: false, fullyLocal: false) }
    return Resume(useLocal: fullyLocal, fullyLocal: fullyLocal)
  }

  /// Cloud consolidation is skipped only for a fully local transcript that never picked up
  /// a letter label (`Speaker A:`). Digit labels (`Speaker 1:`) are the local path's own.
  static func skipsConsolidation(fullyLocal: Bool, transcript: String) -> Bool {
    fullyLocal && !hasCloudLetterLabel(in: transcript)
  }

  static func hasCloudLetterLabel(in transcript: String) -> Bool {
    guard let regex = try? NSRegularExpression(pattern: #"Speaker\s+[A-Z]\s*:"#) else {
      return false
    }
    let range = NSRange(transcript.startIndex..., in: transcript)
    return regex.firstMatch(in: transcript, range: range) != nil
  }
}

/// One label for a chunk the diarizer could not split. The previous chunk's last speaker,
/// or "Speaker 1" when the meeting has none yet.
enum MeetingChunkLabel {
  static let defaultSpeaker = "Speaker 1"

  static func speaker(previous: String?) -> String {
    previous ?? defaultSpeaker
  }

  static func text(cloud: String, previousSpeaker: String?) -> String {
    let label = speaker(previous: previousSpeaker)
    let collapsed = cloud.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    return "\(label): \(collapsed)"
  }
}

/// One meeting's speaker labels. The session owns one instance for the life of the app
/// and hands it every chunk (live and retry). Cloud transcription stays the caller's closure;
/// this type runs diarization and, when a chunk has two voices, Parakeet word times beside it.
actor MeetingSpeakerLabeler {
  private let diarizer = MeetingSpeakerDiarizer()
  private var meetings: [String: Meeting] = [:]
  private var parakeet: ParakeetBackend?
  private var ownsParakeet = false
  private var parakeetBusy = false
  private var parakeetWaiters: [CheckedContinuation<Void, Never>] = []
  private let lifetime = ModelLifetimeGuards()
  private nonisolated let changes = MeetingSpeakerChanges()

  /// Transcribes `audioURL` and, when local speaker recognition is on for `stem`, returns
  /// `Speaker n:` lines. Otherwise returns today's prompted transcript.
  func transcribe(
    audioURL: URL,
    chunkStart: TimeInterval,
    stem: String,
    prompted: (URL) async throws -> String,
    plain: (URL) async throws -> String
  ) async throws -> String {
    let meeting = synced { self.meeting(stem) }
    guard await useLocalLabels(meeting) else {
      return try await prompted(audioURL)
    }
    if !MeetingSpeakerDiarizer.modelsAreInstalled() {
      await diarizer.downloadInBackgroundIfMissing()
      logChunkFallback(meeting, reason: "speaker-diarization models are not installed")
      let cloud = try await plain(audioURL)
      return await labeledText(
        cloud: cloud, mapped: [], audioURL: audioURL, chunkStart: chunkStart, meeting: meeting)
    }

    let ticket = enqueue(meeting, start: chunkStart)
    async let cloudTask = plain(audioURL)
    let local: [LocalSpeakerSegment]
    do {
      local = try await diarizer.segments(of: audioURL)
    } catch {
      // One chunk's failure does not switch the meeting. Later chunks stay on the local path.
      release(ticket, in: meeting)
      logChunkFallback(meeting, reason: "diarization failed: \(error.logDescription)")
      let cloud = try await cloudTask
      return await labeledText(
        cloud: cloud, mapped: [], audioURL: audioURL, chunkStart: chunkStart, meeting: meeting)
    }
    await waitForTurn(ticket, in: meeting)
    let cloud: String
    do {
      cloud = try await cloudTask
    } catch {
      release(ticket, in: meeting)
      throw error
    }
    let trimmed = cloud.trimmingCharacters(in: .whitespacesAndNewlines)
    // Failed and empty (noSpeechDetected) chunks do not move the registry.
    let mapped = trimmed.isEmpty ? [] : meeting.registry.commit(local, cloudText: trimmed)
    release(ticket, in: meeting)
    guard !trimmed.isEmpty else { return cloud }
    return await labeledText(
      cloud: cloud, mapped: mapped, audioURL: audioURL,
      chunkStart: chunkStart, meeting: meeting)
  }

  /// Moves the transcript and the sidecar together. The in-memory meeting follows on the actor.
  ///
  /// `rename`, `discard` and `noteResume` are called on the main thread and must not wait for the
  /// actor, which may be deep in a decode. They change the files at once and record what they did;
  /// the actor applies the records in call order before it next looks up a meeting or writes a
  /// sidecar (see `synced`).
  nonisolated func rename(from oldStem: String, to newStem: String) -> Bool {
    guard oldStem != newStem else { return true }
    let oldURL = MeetingListService.transcriptURL(forStem: oldStem)
    let newURL = MeetingListService.transcriptURL(forStem: newStem)
    do {
      try changes.record(.renamed(from: oldStem, to: newStem)) {
        if FileManager.default.fileExists(atPath: newURL.path) {
          try FileManager.default.removeItem(at: newURL)
        }
        try FileManager.default.moveItem(at: oldURL, to: newURL)
        MeetingSpeakerSidecar.move(from: oldURL, to: newURL)
      }
    } catch {
      DebugLogger.logError(
        "MEETING-SPEAKERS: Could not rename meeting files: \(error.logDescription)")
      return false
    }
    applyChangesSoon()
    return true
  }

  /// Drops the meeting and deletes its sidecar. In-flight chunks see `discarded` and do not write.
  nonisolated func discard(stem: String) {
    changes.record(.discarded(stem: stem)) { MeetingSpeakerSidecar.remove(stem: stem) }
    applyChangesSoon()
  }

  /// A resume while this meeting is still in memory. The setting is read again: turning it off
  /// sends new chunks down the legacy path and clears `fullyLocal`.
  nonisolated func noteResume(stem: String) {
    changes.record(.resumed(stem: stem, settingOn: Self.settingIsOn)) {}
    applyChangesSoon()
  }

  /// Post-processing is done. The next chunk, if the meeting is resumed, reloads from the sidecar
  /// and reads the setting again.
  func finished(stem: String) {
    synced {
      for key in keys(for: stem) { meetings[key] = nil }
    }
    if meetings.isEmpty { releaseOwnedParakeet() }
  }

  /// Brings memory and sidecar up to date when no chunk follows to do it.
  func applyChanges() {
    synced {}
    if meetings.isEmpty { releaseOwnedParakeet() }
  }

  // MARK: - Changes from the main thread

  private nonisolated func applyChangesSoon() {
    Task { await self.applyChanges() }
  }

  /// Applies the recorded changes, then runs `body` before another one can be recorded. Every
  /// meeting lookup and sidecar write goes through here, so neither uses a stem that was renamed or
  /// discarded meanwhile. The main thread can wait for `body`: keep it to file work. Not reentrant.
  private func synced<T>(_ body: () -> T) -> T {
    changes.withPending { pending in
      pending.forEach(apply)
      // Only now: the files already carry the names after the last change.
      for meeting in meetings.values where meeting.needsPersist {
        meeting.needsPersist = false
        persistDocument(meeting)
      }
      return body()
    }
  }

  private func apply(_ change: MeetingSpeakerChanges.Change) {
    switch change {
    case .renamed(let oldStem, let newStem):
      rekey(from: oldStem, to: newStem)
    case .discarded(let stem):
      for key in keys(for: stem) {
        meetings[key]?.discarded = true
        meetings[key] = nil
      }
    case .resumed(let stem, let settingOn):
      guard let meeting = meetings[stem] ?? meetings.values.first(where: { $0.fileStem == stem }),
        meeting.mode != .pending
      else { return }
      let decision = MeetingSpeakerModeDecision.resume(
        fullyLocal: meeting.fullyLocal, settingOn: settingOn)
      let wasLocal = meeting.mode == .local
      meeting.fullyLocal = decision.fullyLocal
      meeting.document.fullyLocal = decision.fullyLocal
      meeting.mode = decision.useLocal ? .local : .legacy
      if wasLocal && !decision.useLocal {
        logFallback(meeting, reason: "setting is off")
        meeting.needsPersist = true
      }
    }
  }

  private func keys(for stem: String) -> [String] {
    meetings.filter { $0.key == stem || $0.value.fileStem == stem }.map(\.key)
  }

  #if DEBUG
  /// The label-and-save half of a chunk on the local path, without the diarization models.
  func labelChunkForTesting(stem: String, text: String, chunkStart: TimeInterval) async {
    let meeting = synced { self.meeting(stem) }
    if meeting.mode == .pending {
      meeting.mode = .local
      meeting.fullyLocal = true
    }
    _ = await labeledText(
      cloud: text, mapped: [], audioURL: URL(fileURLWithPath: "/dev/null"),
      chunkStart: chunkStart, meeting: meeting)
  }
  #endif

  // MARK: - Activation

  /// Decided once per meeting. A later chunk does not flip the mode. Resume reads the sidecar
  /// and the setting, not whether some earlier chunk lacked a label.
  private func useLocalLabels(_ meeting: Meeting) async -> Bool {
    switch meeting.mode {
    case .local: return true
    case .legacy: return false
    case .pending: break
    }
    if meeting.resumedFromSidecar {
      let decision = MeetingSpeakerModeDecision.resume(
        fullyLocal: meeting.document.fullyLocal, settingOn: Self.settingIsOn)
      meeting.fullyLocal = decision.fullyLocal
      meeting.document.fullyLocal = decision.fullyLocal
      if decision.useLocal {
        meeting.mode = .local
        return true
      }
      meeting.mode = .legacy
      if !Self.settingIsOn {
        logFallback(meeting, reason: "setting is off")
        synced { persistDocument(meeting) }
      }
      return false
    }
    let hasUnlabeledText = synced {
      !MeetingSpeakerSidecar.exists(stem: meeting.fileStem)
        && Self.transcriptHasText(stem: meeting.fileStem)
    }
    if hasUnlabeledText {
      meeting.mode = .legacy
      meeting.fullyLocal = false
      logFallback(meeting, reason: "meeting already has an unlabeled transcript")
      return false
    }
    if !Self.settingIsOn {
      meeting.mode = .legacy
      meeting.fullyLocal = false
      logFallback(meeting, reason: "setting is off")
      return false
    }
    if !ParakeetBackend.isDownloaded {
      meeting.mode = .legacy
      meeting.fullyLocal = false
      logFallback(meeting, reason: "Parakeet Ultra is not installed")
      return false
    }
    if !MeetingSpeakerDiarizer.modelsAreInstalled() {
      meeting.mode = .legacy
      meeting.fullyLocal = false
      logFallback(meeting, reason: "speaker-diarization models are not installed")
      await diarizer.downloadInBackgroundIfMissing()
      return false
    }
    meeting.mode = .local
    meeting.fullyLocal = true
    meeting.document.fullyLocal = true
    return true
  }

  private static func transcriptHasText(stem: String) -> Bool {
    let url = MeetingListService.transcriptURL(forStem: stem)
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { return false }
    return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  private static var settingIsOn: Bool {
    let key = UserDefaultsKeys.liveMeetingRecognizeSpeakers
    guard UserDefaults.standard.object(forKey: key) != nil else {
      return SettingsDefaults.liveMeetingRecognizeSpeakers
    }
    return UserDefaults.standard.bool(forKey: key)
  }

  private func logFallback(_ meeting: Meeting, reason: String) {
    guard !meeting.loggedFallback else { return }
    meeting.loggedFallback = true
    DebugLogger.log("MEETING-SPEAKERS: Falling back to cloud speaker labels (\(reason))")
  }

  private func logChunkFallback(_ meeting: Meeting, reason: String) {
    guard !meeting.loggedChunkFallback else { return }
    meeting.loggedChunkFallback = true
    DebugLogger.log("MEETING-SPEAKERS: Keeping the previous speaker for a chunk (\(reason))")
  }

  // MARK: - Label

  private func labeledText(
    cloud: String,
    mapped: [MeetingSpeakerSegment],
    audioURL: URL,
    chunkStart: TimeInterval,
    meeting: Meeting
  ) async -> String {
    let trimmed = cloud.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return cloud }
    if mapped.isEmpty {
      let previous = previousSpeaker(in: meeting)
      let label = MeetingChunkLabel.speaker(previous: previous)
      let text = MeetingChunkLabel.text(cloud: trimmed, previousSpeaker: previous)
      appendChunk(
        meeting: meeting, chunkStart: chunkStart,
        segments: [MeetingSpeakerSegment(start: 0, end: 0, label: label)], words: nil)
      DebugLogger.log(
        "MEETING-SPEAKERS: Labeled chunk at \(Int(chunkStart))s (kept \(label))")
      return text
    }

    let distinct = Set(mapped.map(\.label))
    let parakeetWords: [(text: String, start: TimeInterval, end: TimeInterval)]
    if distinct.count >= 2 {
      do {
        parakeetWords = try await wordTimings(audioURL: audioURL)
      } catch {
        logChunkFallback(meeting, reason: "Parakeet word timings failed: \(error.logDescription)")
        parakeetWords = []
      }
    } else {
      parakeetWords = []
    }

    let labeled = SpeakerWordAligner.label(
      cloudText: trimmed, parakeetWords: parakeetWords, segments: mapped)
    appendChunk(
      meeting: meeting, chunkStart: chunkStart, segments: mapped, words: labeled.words)
    let count = Set(mapped.map(\.label)).count
    DebugLogger.log(
      "MEETING-SPEAKERS: Labeled chunk at \(Int(chunkStart))s (\(count) speaker\(count == 1 ? "" : "s"))")
    return labeled.text
  }

  private func previousSpeaker(in meeting: Meeting) -> String? {
    meeting.document.chunks.last?.segments.last?.label
  }

  private func appendChunk(
    meeting: Meeting,
    chunkStart: TimeInterval,
    segments: [MeetingSpeakerSegment],
    words: [AlignedWord]?
  ) {
    synced {
      saveChunk(meeting: meeting, chunkStart: chunkStart, segments: segments, words: words)
    }
  }

  /// Call inside `synced`.
  private func saveChunk(
    meeting: Meeting,
    chunkStart: TimeInterval,
    segments: [MeetingSpeakerSegment],
    words: [AlignedWord]?
  ) {
    guard !meeting.discarded else { return }
    let transcript = MeetingListService.transcriptURL(forStem: meeting.fileStem)
    guard FileManager.default.fileExists(atPath: transcript.path) else {
      DebugLogger.log("MEETING-SPEAKERS: Dropping speaker state because the transcript is gone")
      drop(meeting)
      return
    }
    let chunk = MeetingSpeakerSidecar.Document.Chunk(
      startTime: chunkStart,
      segments: segments.map {
        MeetingSpeakerSidecar.Document.Segment(
          start: chunkStart + $0.start, end: chunkStart + $0.end, label: $0.label)
      },
      words: words?.map {
        MeetingSpeakerSidecar.Document.Word(
          text: $0.text, start: chunkStart + $0.start, end: chunkStart + $0.end, label: $0.label)
      })
    meeting.document.fullyLocal = meeting.fullyLocal
    meeting.document.speakers = MeetingSpeakerSidecar.speakers(from: meeting.registry)
    meeting.document.chunks.append(chunk)
    do {
      try MeetingSpeakerSidecar.save(meeting.document, stem: meeting.fileStem)
    } catch {
      DebugLogger.logError(
        "MEETING-SPEAKERS: Could not write speaker sidecar: \(error.logDescription)")
    }
  }

  /// Call inside `synced`.
  private func persistDocument(_ meeting: Meeting) {
    guard MeetingSpeakerSidecar.exists(stem: meeting.fileStem) || !meeting.document.chunks.isEmpty
    else { return }
    guard FileManager.default.fileExists(
      atPath: MeetingListService.transcriptURL(forStem: meeting.fileStem).path)
    else { return }
    meeting.document.fullyLocal = meeting.fullyLocal
    do {
      try MeetingSpeakerSidecar.save(meeting.document, stem: meeting.fileStem)
    } catch {
      DebugLogger.logError(
        "MEETING-SPEAKERS: Could not write speaker sidecar: \(error.logDescription)")
    }
  }

  private func drop(_ meeting: Meeting) {
    meeting.discarded = true
    meetings = meetings.filter { $0.value !== meeting }
  }

  // MARK: - Commit order

  /// Chunks transcribe at the same time. Speaker numbers follow chunk start time, so a later
  /// chunk waits until every earlier in-flight chunk has updated the registry.
  private func enqueue(_ meeting: Meeting, start: TimeInterval) -> UUID {
    let id = UUID()
    meeting.tickets.append(Ticket(id: id, start: start, committed: false))
    return id
  }

  private func waitForTurn(_ id: UUID, in meeting: Meeting) async {
    while blocks(id, in: meeting) {
      await withCheckedContinuation { meeting.turnWaiters.append($0) }
    }
  }

  private func blocks(_ id: UUID, in meeting: Meeting) -> Bool {
    guard let me = meeting.tickets.first(where: { $0.id == id }),
      let myIndex = meeting.tickets.firstIndex(where: { $0.id == id })
    else { return false }
    return meeting.tickets.enumerated().contains { index, other in
      guard other.id != id, !other.committed else { return false }
      if other.start < me.start { return true }
      return other.start == me.start && index < myIndex
    }
  }

  private func release(_ id: UUID, in meeting: Meeting) {
    if let index = meeting.tickets.firstIndex(where: { $0.id == id }) {
      meeting.tickets[index].committed = true
    }
    let waiting = meeting.turnWaiters
    meeting.turnWaiters.removeAll()
    waiting.forEach { $0.resume() }
  }

  // MARK: - Parakeet

  private func wordTimings(
    audioURL: URL
  ) async throws -> [(text: String, start: TimeInterval, end: TimeInterval)] {
    if let tokens = try await LocalSpeechService.shared.tokenTimingsFromResidentParakeet(
      audioURL: audioURL, language: Self.parakeetLanguage)
    {
      releaseOwnedParakeet()
      return SpeakerWordAligner.words(fromTokens: tokens)
    }
    await acquireParakeet()
    do {
      if parakeet == nil {
        parakeet = try await ParakeetBackend.load()
        ownsParakeet = true
      }
      guard let parakeet else {
        releaseParakeet()
        return []
      }
      scheduleIdleUnload()
      let timings = try await parakeet.rawTokenTimings(
        audioURL: audioURL, language: Self.parakeetLanguage)
      releaseParakeet()
      return SpeakerWordAligner.words(fromTokens: timings.tokens)
    } catch {
      releaseParakeet()
      throw error
    }
  }

  private static var parakeetLanguage: String? {
    let raw = UserDefaults.standard.string(forKey: UserDefaultsKeys.whisperLanguage)
    guard let raw, raw != WhisperLanguage.auto.rawValue else { return nil }
    return raw
  }

  private func acquireParakeet() async {
    if !parakeetBusy {
      parakeetBusy = true
      return
    }
    await withCheckedContinuation { parakeetWaiters.append($0) }
  }

  private func releaseParakeet() {
    if parakeetWaiters.isEmpty {
      parakeetBusy = false
    } else {
      parakeetWaiters.removeFirst().resume()
    }
  }

  private func scheduleIdleUnload() {
    lifetime.scheduleIdleUnload(after: LocalSpeechService.idleUnloadAfter) {
      await self.releaseOwnedParakeet()
    }
  }

  /// Drops the labeler's own Parakeet. A decode still inside `wordTimings` keeps the object
  /// alive until it returns. The resident model in `LocalSpeechService` is not this copy.
  private func releaseOwnedParakeet() {
    guard ownsParakeet else { return }
    guard !parakeetBusy, parakeetWaiters.isEmpty else {
      scheduleIdleUnload()
      return
    }
    parakeet = nil
    ownsParakeet = false
    lifetime.cancelIdleUnload()
  }

  private func rekey(from oldStem: String, to newStem: String) {
    if let meeting = meetings.removeValue(forKey: oldStem) {
      meeting.fileStem = newStem
      meetings[newStem] = meeting
    }
    let aliases = meetings.filter { $0.key != newStem && $0.value.fileStem == oldStem }.map(\.key)
    for key in aliases {
      guard let meeting = meetings.removeValue(forKey: key) else { continue }
      meeting.fileStem = newStem
      meetings[newStem] = meeting
    }
  }

  // MARK: - Per meeting

  /// Call inside `synced`.
  private func meeting(_ stem: String) -> Meeting {
    if let existing = meetings[stem] { return existing }
    let created = Meeting(fileStem: stem)
    if let document = MeetingSpeakerSidecar.load(stem: stem) {
      created.document = document
      created.registry = MeetingSpeakerSidecar.registry(from: document)
      created.fullyLocal = document.fullyLocal
      created.resumedFromSidecar = true
    }
    meetings[stem] = created
    return created
  }
}

/// Renames, discards and resumes the main thread asked for and the labeler has not applied yet.
/// The lock covers short file work only, never a transcription or a decode.
private final class MeetingSpeakerChanges: @unchecked Sendable {
  enum Change {
    case renamed(from: String, to: String)
    case discarded(stem: String)
    case resumed(stem: String, settingOn: Bool)
  }

  private let lock = NSLock()
  private var pending: [Change] = []

  /// Runs `fileWork` and records `change` as one step. Nothing is recorded when it throws.
  func record(_ change: Change, fileWork: () throws -> Void) rethrows {
    try lock.withLock {
      try fileWork()
      pending.append(change)
    }
  }

  func withPending<T>(_ body: ([Change]) -> T) -> T {
    lock.withLock {
      let changes = pending
      pending = []
      return body(changes)
    }
  }
}

private enum SpeakerLabelMode {
  case pending
  case local
  case legacy
}

private struct Ticket {
  var id: UUID
  var start: TimeInterval
  var committed: Bool
}

private final class Meeting {
  var fileStem: String
  var registry = MeetingSpeakerRegistry()
  var document = MeetingSpeakerSidecar.Document()
  var mode: SpeakerLabelMode = .pending
  var fullyLocal = false
  var resumedFromSidecar = false
  var loggedFallback = false
  var loggedChunkFallback = false
  var discarded = false
  /// A resume changed `document`; `synced` writes it once the file names are settled.
  var needsPersist = false
  var tickets: [Ticket] = []
  var turnWaiters: [CheckedContinuation<Void, Never>] = []

  init(fileStem: String) {
    self.fileStem = fileStem
  }
}

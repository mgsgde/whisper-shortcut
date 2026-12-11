import Foundation

/// One meeting's speaker labels. The session owns one instance for the life of the app
/// and hands it every chunk (live and retry). Cloud transcription stays the caller's closure;
/// this type runs diarization and, when a chunk has two voices, Parakeet word times beside it.
actor MeetingSpeakerLabeler {
  private let diarizer = MeetingSpeakerDiarizer()
  private var meetings: [String: Meeting] = [:]
  private var parakeet: ParakeetBackend?
  private var parakeetBusy = false
  private var parakeetWaiters: [CheckedContinuation<Void, Never>] = []

  /// Transcribes `audioURL` and, when local speaker recognition is on for `stem`, returns
  /// `Speaker n:` lines. Otherwise returns today's prompted transcript.
  func transcribe(
    audioURL: URL,
    chunkStart: TimeInterval,
    stem: String,
    prompted: (URL) async throws -> String,
    plain: (URL) async throws -> String
  ) async throws -> String {
    let meeting = self.meeting(stem)
    guard await useLocalLabels(meeting) else {
      return try await prompted(audioURL)
    }

    let ticket = enqueue(meeting, start: chunkStart)
    async let cloudTask = plain(audioURL)
    let local: [LocalSpeakerSegment]
    do {
      local = try await diarizer.segments(of: audioURL)
    } catch {
      release(ticket, in: meeting)
      // One failure drops the rest of this meeting back to the prompted path.
      // This chunk's cloud request is already in flight without that prompt.
      meeting.mode = .legacy
      logFallback(meeting, reason: "diarization failed: \(error.logDescription)")
      return try await cloudTask
    }
    await waitForTurn(ticket, in: meeting)
    let mapped = meeting.registry.assign(local)
    release(ticket, in: meeting)
    let cloud = try await cloudTask
    return await labeledText(
      cloud: cloud, mapped: mapped, audioURL: audioURL,
      chunkStart: chunkStart, meeting: meeting)
  }

  func renamed(from oldStem: String, to newStem: String) {
    guard oldStem != newStem else { return }
    if let meeting = meetings[oldStem] {
      meeting.fileStem = newStem
      meetings[newStem] = meeting
    }
  }

  func discarded(stem: String) {
    meetings[stem]?.discarded = true
    if let fileStem = meetings[stem]?.fileStem {
      meetings[fileStem]?.discarded = true
    }
  }

  // MARK: - Activation

  /// Decided once per meeting, before the cloud request, so a missing model still sends
  /// today's diarization prompt.
  private func useLocalLabels(_ meeting: Meeting) async -> Bool {
    switch meeting.mode {
    case .local: return true
    case .legacy: return false
    case .pending: break
    }
    if !MeetingSpeakerSidecar.exists(stem: meeting.fileStem),
      Self.transcriptHasText(stem: meeting.fileStem)
    {
      // A meeting that already has text and no sidecar was recorded without local labels.
      // Starting them now would mix the two formats in one file.
      meeting.mode = .legacy
      logFallback(meeting, reason: "meeting already has an unlabeled transcript")
      return false
    }
    if !Self.settingIsOn {
      meeting.mode = .legacy
      logFallback(meeting, reason: "setting is off")
      return false
    }
    if !ParakeetBackend.isDownloaded {
      meeting.mode = .legacy
      logFallback(meeting, reason: "Parakeet Ultra is not installed")
      return false
    }
    do {
      try await diarizer.prepare()
    } catch {
      meeting.mode = .legacy
      logFallback(meeting, reason: "diarization models unavailable: \(error.logDescription)")
      return false
    }
    meeting.mode = .local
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
    guard !mapped.isEmpty else { return cloud }

    let distinct = Set(mapped.map(\.label))
    let parakeetWords: [(text: String, start: TimeInterval, end: TimeInterval)]
    if distinct.count >= 2 {
      do {
        parakeetWords = try await wordTimings(audioURL: audioURL)
      } catch {
        logFallback(meeting, reason: "Parakeet word timings failed: \(error.logDescription)")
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

  private func appendChunk(
    meeting: Meeting,
    chunkStart: TimeInterval,
    segments: [MeetingSpeakerSegment],
    words: [AlignedWord]?
  ) {
    guard !meeting.discarded else { return }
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
    meeting.document.speakers = MeetingSpeakerSidecar.speakers(from: meeting.registry)
    meeting.document.chunks.append(chunk)
    do {
      try MeetingSpeakerSidecar.save(meeting.document, stem: meeting.fileStem)
    } catch {
      DebugLogger.logError(
        "MEETING-SPEAKERS: Could not write speaker sidecar: \(error.logDescription)")
    }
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
    await acquireParakeet()
    do {
      if parakeet == nil {
        parakeet = try await ParakeetBackend.load()
      }
      guard let parakeet else {
        releaseParakeet()
        return []
      }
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

  // MARK: - Per meeting

  private func meeting(_ stem: String) -> Meeting {
    if let existing = meetings[stem] { return existing }
    let created = Meeting(fileStem: stem)
    if let document = MeetingSpeakerSidecar.load(stem: stem) {
      created.document = document
      created.registry = MeetingSpeakerSidecar.registry(from: document)
    }
    meetings[stem] = created
    return created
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
  var loggedFallback = false
  var discarded = false
  var tickets: [Ticket] = []
  var turnWaiters: [CheckedContinuation<Void, Never>] = []

  init(fileStem: String) {
    self.fileStem = fileStem
  }
}

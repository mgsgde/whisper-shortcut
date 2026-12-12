import AVFoundation
import Foundation

/// Chunk-capable Dictate recorder — slice 1 of plans/active/streaming-dictate.md.
///
/// Records through double-buffered MicrophoneRecorders that rotate ONLY at silence
/// boundaries (≥ `AppConstants.dictateChunkSilenceDuration` below the threshold, after
/// `AppConstants.dictateChunkMinDuration`), mirroring LiveMeetingRecorder's proven
/// pattern. The rotation silence threshold is relative to the measured noise floor (+10 dB, clamped -45…-30 dB).
/// `.standard` has deliberately no max-duration cut: continuous speech simply keeps growing the
/// current chunk, so seams only ever sit inside real pauses. `.live` adds a soft rule: once the
/// piece is `softCutAfter` long, two quiet 0.2 s decisions (0.4 s) under a relaxed threshold
/// (`+softCutThresholdBoostDB`, capped at -20 dB) cuts, so fluent speech without a clean 0.6 s
/// pause still arrives in pieces of about five seconds instead of 13–30 s lumps.
///
/// In this slice the chunks are merged back into a single WAV on stop and delivered
/// through the same `AudioRecorderDelegate` contract as `AudioRecorder` — externally
/// identical behavior. Slice 2 will consume `onChunkFinalized` to transcribe chunks
/// while the user is still speaking.
class ChunkedDictateRecorder: NSObject, DictationAudioRecording {
  weak var delegate: AudioRecorderDelegate?

  /// Called on the main thread with every metering sample (~20 Hz); drives the
  /// recording indicator's level bars (same contract as `AudioRecorder.onLevelSample`).
  var onLevelSample: ((Float) -> Void)?

  /// Fires on the main thread whenever a chunk is rotated out mid-recording, with the
  /// chunk's URL, index, and whether it was fully silent (peak below the threshold).
  /// DictateStreamingSession consumes this to transcribe chunks while the user speaks.
  var onChunkFinalized: ((URL, Int, Bool) -> Void)?

  /// Fires on the main thread at stop with the tail chunk (the recording since the last
  /// rotation), before the merged WAV is delivered to the delegate. Only meaningful when
  /// at least one rotation happened — single-chunk sessions never call this.
  var onFinalChunk: ((URL, Int, Bool) -> Void)?

  /// When a chunk may be rotated out: at least `minDuration` long, and only after `silenceDuration`
  /// of continuous silence. `.standard` is what Dictate has always used (streaming Dictate wants
  /// few, long chunks); `.live` cuts at every short pause for Dictate Live, where each piece is
  /// inserted at the cursor as soon as it is decoded (plans/active/live-dictate-insert.md).
  struct RotationPolicy: Equatable {
    let minDuration: TimeInterval
    let silenceDuration: TimeInterval
    /// Soft rule: once the piece is this long, `softCutSilenceDuration` below the threshold raised by
    /// `softCutThresholdBoostDB` cuts. nil = no soft rule.
    var softCutAfter: TimeInterval? = nil
    var softCutSilenceDuration: TimeInterval = 0.2
    var softCutThresholdBoostDB: Float = 10

    static let standard = RotationPolicy(
      minDuration: AppConstants.dictateChunkMinDuration,
      silenceDuration: AppConstants.dictateChunkSilenceDuration)
    /// Dragon-like: a piece after ~0.6 s of silence (three 0.2 s samples), never shorter than 1.5 s
    /// — Parakeet rejects audio under 0.3 s, and a fragment of a word decodes badly.
    static let liveWithoutSoftCut = RotationPolicy(minDuration: 1.5, silenceDuration: 0.6)
    /// Live plus the soft rule: from 5 s on, two quiet 0.2 s decisions (0.4 s) under (threshold + 10 dB) cut.
    static let live = RotationPolicy(
      minDuration: 1.5, silenceDuration: 0.6,
      softCutAfter: 5.0, softCutSilenceDuration: 0.4, softCutThresholdBoostDB: 10)

    /// Kill switch: UserDefaults bool `liveSoftCutDisabled` makes Dictate Live cut as before.
    static func currentLive(defaults: UserDefaults = .standard) -> RotationPolicy {
      defaults.bool(forKey: UserDefaultsKeys.liveSoftCutDisabled) ? .liveWithoutSoftCut : .live
    }
  }

  /// What counts as a silent decision for a piece of this length: the threshold, how many
  /// consecutive 0.2 s decisions cut, and whether the soft rule is the one in force. Pure, shared
  /// by the recorder and both offline splitters so the benchmark measures what the app does.
  struct SilenceCriterion: Equatable {
    let thresholdDB: Float
    let decisionsNeeded: Int
    let isSoft: Bool
  }

  /// Never relax the threshold past this: it must stay below speech level.
  static let maxSoftCutThresholdDB: Float = -20

  static func silenceCriterion(
    policy: RotationPolicy, pieceDuration: TimeInterval, baseThresholdDB: Float,
    decisionInterval: TimeInterval
  ) -> SilenceCriterion {
    func needed(_ duration: TimeInterval) -> Int {
      max(1, Int(ceil(duration / decisionInterval - 1e-9)))
    }
    if let after = policy.softCutAfter, pieceDuration + 1e-6 >= after {
      return SilenceCriterion(
        thresholdDB: min(baseThresholdDB + policy.softCutThresholdBoostDB, maxSoftCutThresholdDB),
        decisionsNeeded: needed(policy.softCutSilenceDuration), isSoft: true)
    }
    return SilenceCriterion(
      thresholdDB: baseThresholdDB, decisionsNeeded: needed(policy.silenceDuration), isSoft: false)
  }

  /// The policy for the next recording. Set before `startRecording`; every recording's stop puts it
  /// back to `.standard`, so only the recording it was set for uses another one.
  var rotationPolicy: RotationPolicy = .standard
  /// The policy of the running session, fixed at its start.
  private var sessionRotationPolicy: RotationPolicy = .standard

  // MARK: - Constants
  private enum Constants {
    static let sampleRate: Double = 24000.0
    static let numberOfChannels = 1
    static let bitDepth = 16
    static let errorDomain = "WhisperShortcut"
    static let permissionDeniedCode = 1001
    static let recordingFailedCode = 1002
    static let recordingUnsuccessfulCode = 1003
    static let emptyFileCode = 1004
  }

  private static let silenceThresholdDB: Float = -45
  /// Margin above the measured noise floor that still counts as silence for chunk rotation.
  private static let noiseFloorMarginDB: Float = 10
  /// Upper clamp so very loud rooms never make real speech count as silence.
  private static let maxAdaptiveSilenceThresholdDB: Float = -30
  /// Samples below this are start-up artifacts of a fresh AVAudioRecorder and are ignored.
  private static let noiseFloorIgnoreBelowDB: Float = -90
  /// Max upward drift of the noise floor per decimated sample (0.2 s).
  private static let noiseFloorMaxRisePerSampleDB: Float = 0.05

  /// Fast fall, slow rise: the floor follows the quietest moments and barely moves during speech.
  static func updatedNoiseFloor(current: Float?, sample: Float) -> Float? {
    // A freshly started recorder reports -120…-160 dB for its first samples; not a real floor.
    guard sample >= noiseFloorIgnoreBelowDB else { return current }
    guard let current else { return sample }
    if sample < current { return sample }
    return current + min(sample - current, noiseFloorMaxRisePerSampleDB)
  }

  /// Silence threshold relative to the noise floor, clamped to `silenceThresholdDB`…`maxAdaptiveSilenceThresholdDB`.
  static func adaptiveSilenceThreshold(noiseFloorDB: Float?) -> Float {
    guard let noiseFloorDB else { return silenceThresholdDB }
    return min(max(noiseFloorDB + noiseFloorMarginDB, silenceThresholdDB), maxAdaptiveSilenceThresholdDB)
  }
  /// Metering runs at 20 Hz to drive the live level bars in the recording indicator.
  private static let meteringInterval: TimeInterval = 0.05
  /// Silence-tail and rotation logic run at the 0.2s cadence AudioRecorder was tuned for.
  private static let silenceSampleDecimation = 4
  /// Decimated samples of continuous silence needed to rotate a chunk out under `policy`.
  static func rotationSilenceSamplesNeeded(for policy: RotationPolicy) -> Int {
    max(1, Int(ceil(policy.silenceDuration / (meteringInterval * Double(silenceSampleDecimation)) - 1e-9)))
  }

  /// `AVAudioRecorder.record()` and `.stop()` both block on CoreAudio's I/O thread —
  /// `AudioQueueXPC_Bridge::Start` and `AQ::API::Queue::AwaitAllPendingCallbacks` have each
  /// been caught wedging the main thread for seconds in watchdog hang captures. They run
  /// here instead. The queue is serial on purpose: rotation enqueues the new recorder's
  /// `record()` before the old one's `stop()`, and that order is what keeps capture gap-free.
  private let audioQueue = DispatchQueue(
    label: "com.whispershortcut.chunked-dictate-recorder", qos: .userInitiated)

  // MARK: - State
  private var recorderA: MicrophoneRecorder?
  private var recorderB: MicrophoneRecorder?
  private var activeRecorder: MicrophoneRecorder?
  private var isRecorderAActive = true
  private var isSessionActive = false

  /// Wall time of the latest `startRecording()` request, and whether this process has
  /// already opened the mic once (cold starts block much longer than warm ones).
  private var sessionRequestedAt: Date?
  private static var hasStartedOnceThisProcess = false

  /// URLs of all chunks recorded this session, in order (the active one is appended on stop).
  private var chunkURLs: [URL] = []

  private var meteringTimer: Timer?
  private var meteringTickCount = 0
  /// One `SPEED: PILL fn→firstAudio` line per session, on the first sample above digital silence.
  private var loggedFirstAudio = false
  private var peakPowerDuringRecording: Float = -160
  /// Peak within the current chunk only; reset at rotation. Lets consumers skip
  /// transcribing fully-silent chunks.
  private var peakPowerDuringChunk: Float = -160
  private var lastTwoMeterSamples: (Float, Float) = (-160, -160)
  private var meterSampleCount = 0
  private var consecutiveSilenceSamples = 0
  private var noiseFloorDB: Float?
  private var currentSilenceThresholdDB: Float { Self.adaptiveSilenceThreshold(noiseFloorDB: noiseFloorDB) }
  private var currentChunkWallStart: Date?

  private(set) var lastRecordingWasSilent: Bool = false
  private(set) var lastPeakPowerDb: Float = -160

  /// Bumped on every start and on every stop or cleanup. A permission grant for a start the user
  /// already cancelled (the system prompt was still up, so `stopRecording` found no session) must
  /// not call `beginSession` — the mic would run with the menu bar sitting on idle.
  private var startGeneration = 0

  var hasRecentlyBeenSilent: Bool {
    meterSampleCount >= 2
      && lastTwoMeterSamples.0 < Self.silenceThresholdDB
      && lastTwoMeterSamples.1 < Self.silenceThresholdDB
  }

  override init() {
    super.init()
    DebugLogger.logAudio("🎵 AUDIO: ChunkedDictateRecorder init")
  }

  // MARK: - Public

  func startRecording() {
    startGeneration += 1
    let generation = startGeneration
    sessionRequestedAt = Date()
    requestMicrophonePermission { [weak self] granted in
      guard let self, self.startGeneration == generation else {
        DebugLogger.logAudio("AUDIO: Ignoring microphone permission — the recording start was cancelled")
        return
      }
      if granted {
        self.beginSession()
      } else {
        let error = NSError(
          domain: Constants.errorDomain, code: Constants.permissionDeniedCode,
          userInfo: [NSLocalizedDescriptionKey: String(localized: "Microphone permission denied")])
        self.delegate?.audioRecorderDidFailWithError(error)
      }
    }
  }

  @discardableResult
  func stopRecording() -> Bool {
    SleepAssertion.end(.dictation)
    startGeneration += 1
    meteringTimer?.invalidate()
    meteringTimer = nil

    // Deliberately not gated on `recorder.isRecording`: a stop that lands in the window
    // before the async `record()` has flipped that flag must still end the session.
    // `isSessionActive` is our own state and is the authoritative signal.
    // Reset even when nothing runs: a start that never began (permission prompt still open) must
    // not hand Dictate Live's short-pause cutting to whatever starts the recorder later.
    rotationPolicy = .standard
    guard isSessionActive, let recorder = activeRecorder else { return false }
    isSessionActive = false

    lastRecordingWasSilent = peakPowerDuringRecording < Self.silenceThresholdDB
    lastPeakPowerDb = peakPowerDuringRecording
    DebugLogger.logAudio(
      "AUDIO: Recording peak \(String(format: "%.1f", peakPowerDuringRecording)) dB, threshold \(Self.silenceThresholdDB) dB, noiseFloor=\(String(format: "%.1f", noiseFloorDB ?? -160)) adaptiveThreshold=\(String(format: "%.1f", currentSilenceThresholdDB)) dB, silent=\(lastRecordingWasSilent), chunks=\(chunkURLs.count + 1)"
    )

    // Queued behind any in-flight record()/stop(), so it can never overtake a rotation.
    // Final delivery continues in microphoneRecorderDidFinishRecording.
    audioQueue.async { recorder.stop() }
    return true
  }

  func cleanup() {
    SleepAssertion.end(.dictation)
    startGeneration += 1
    meteringTimer?.invalidate()
    meteringTimer = nil
    isSessionActive = false
    rotationPolicy = .standard
    // Stops go to audioQueue; the closure's own strong refs keep the recorders alive past
    // the nil-out below. The files deleted here are already-rotated chunks — never the
    // recorder's own open file — so the deletion does not race the stop.
    let live = [recorderA, recorderB].compactMap { $0 }
    if !live.isEmpty {
      audioQueue.async { live.forEach { $0.stop() } }
    }
    recorderA = nil
    recorderB = nil
    activeRecorder = nil
    for url in chunkURLs {
      try? FileManager.default.removeItem(at: url)
    }
    chunkURLs = []
  }

  // MARK: - Session

  private func requestMicrophonePermission(completion: @escaping (Bool) -> Void) {
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .authorized:
      completion(true)
    case .notDetermined:
      AVCaptureDevice.requestAccess(for: .audio) { granted in
        DispatchQueue.main.async { completion(granted) }
      }
    case .denied, .restricted:
      DebugLogger.logWarning("Microphone permission denied or restricted")
      completion(false)
    @unknown default:
      completion(false)
    }
  }

  private func beginSession() {
    // Remove the previous session's leftover chunk files (chunks aren't individually delivered to
    // the delegate, so nobody else cleans them up). The delivered file is no longer in this list. Any in-flight streaming reads of these
    // files finished long before a new recording can start.
    for url in chunkURLs {
      try? FileManager.default.removeItem(at: url)
    }
    chunkURLs = []
    peakPowerDuringRecording = -160
    peakPowerDuringChunk = -160
    lastTwoMeterSamples = (-160, -160)
    meterSampleCount = 0
    meteringTickCount = 0
    loggedFirstAudio = false
    consecutiveSilenceSamples = 0
    noiseFloorDB = nil
    lastRecordingWasSilent = false
    sessionRotationPolicy = rotationPolicy
    if sessionRotationPolicy != .standard {
      DebugLogger.logAudio(
        "AUDIO: Chunk rotation for this recording: min \(sessionRotationPolicy.minDuration)s, silence \(sessionRotationPolicy.silenceDuration)s")
    }
    isSessionActive = true
    SleepAssertion.begin(.dictation)

    do {
      try startChunkRecorder(isRecorderA: true)
    } catch {
      isSessionActive = false
      SleepAssertion.end(.dictation)
      delegate?.audioRecorderDidFailWithError(error)
      return
    }

    meteringTimer = Timer.scheduledTimer(
      withTimeInterval: Self.meteringInterval, repeats: true
    ) { [weak self] _ in
      self?.sampleMetering()
    }
  }

  /// Builds a configured recorder. Allocation is cheap and its failure is the one the
  /// callers can still recover from, so it stays synchronous and keeps throwing; only the
  /// blocking `record()` moves to `audioQueue` (see `startChunkRecorder`).
  private func makeChunkRecorder() throws -> MicrophoneRecorder {
    let documentsPath =
      FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
      ?? FileManager.default.temporaryDirectory
    let url = documentsPath.appendingPathComponent(
      "recording_\(Date().timeIntervalSince1970)_chunk\(chunkURLs.count).wav")

    let settings: [String: Any] = [
      AVFormatIDKey: Int(kAudioFormatLinearPCM),
      AVSampleRateKey: Constants.sampleRate,
      AVNumberOfChannelsKey: Constants.numberOfChannels,
      AVLinearPCMBitDepthKey: Constants.bitDepth,
      AVLinearPCMIsFloatKey: false,
      AVLinearPCMIsBigEndianKey: false,
      AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
    ]

    let recorder = try MicrophoneRecorderFactory.make(url: url, settings: settings)
    recorder.delegate = self
    return recorder
  }

  /// Commits the new recorder as active immediately, then starts it on `audioQueue`.
  /// Committing first keeps `sampleMetering` and `rotateChunk` reading consistent state
  /// without having to wait on CoreAudio; the metering guard simply skips the handful of
  /// ticks before `isRecording` flips true.
  private func startChunkRecorder(isRecorderA: Bool) throws {
    let recorder = try makeChunkRecorder()

    if isRecorderA { recorderA = recorder } else { recorderB = recorder }
    activeRecorder = recorder
    isRecorderAActive = isRecorderA
    currentChunkWallStart = Date()
    consecutiveSilenceSamples = 0

    audioQueue.async { [weak self] in
      let recordCallStart = Date()
      if recorder.record() {
        let recordMs = Date().timeIntervalSince(recordCallStart) * 1000
        DispatchQueue.main.async {
          // Only the first chunk of a session is "recording began"; rotations reuse this path.
          guard let self, self.activeRecorder === recorder, self.isSessionActive,
            self.chunkURLs.isEmpty
          else { return }
          let sinceMs = self.sessionRequestedAt.map { Date().timeIntervalSince($0) * 1000 } ?? -1
          let first = !Self.hasStartedOnceThisProcess
          DebugLogger.logAudio(
            "SPEED: MIC-START record()=\(Int(recordMs))ms sinceRequest=\(Int(sinceMs))ms firstInProcess=\(first)")
          Self.hasStartedOnceThisProcess = true
          self.delegate?.audioRecorderDidBeginRecording()
        }
        return
      }
      DispatchQueue.main.async {
        guard let self, self.activeRecorder === recorder, self.isSessionActive else { return }
        let error = NSError(
          domain: Constants.errorDomain, code: Constants.recordingFailedCode,
          userInfo: [NSLocalizedDescriptionKey: String(localized: "Failed to start recording")])
        DebugLogger.logError("AUDIO: Chunk recorder failed to start: \(error.logDescription)")
        self.meteringTimer?.invalidate()
        self.meteringTimer = nil
        self.isSessionActive = false
        SleepAssertion.end(.dictation)
        self.delegate?.audioRecorderDidFailWithError(error)
      }
    }
  }

  // MARK: - Metering & rotation

  private func sampleMetering() {
    guard let recorder = activeRecorder, recorder.isRecording else { return }
    recorder.updateMeters()
    let power = recorder.averagePower(forChannel: 0)
    if power > peakPowerDuringRecording { peakPowerDuringRecording = power }
    if power > peakPowerDuringChunk { peakPowerDuringChunk = power }
    // Digital silence sits at or below −100 dB; the first sample above that is real audio.
    if !loggedFirstAudio, peakPowerDuringRecording > -100 {
      loggedFirstAudio = true
      DebugLogger.logAudio("SPEED: PILL fn→firstAudio=\(StartLatencyTrace.sinceMs())ms")
    }
    onLevelSample?(power)

    meteringTickCount += 1
    guard meteringTickCount % Self.silenceSampleDecimation == 0 else { return }

    lastTwoMeterSamples = (lastTwoMeterSamples.1, power)
    meterSampleCount += 1
    noiseFloorDB = Self.updatedNoiseFloor(current: noiseFloorDB, sample: power)

    guard isSessionActive, let wallStart = currentChunkWallStart else { return }
    let pieceDuration = Date().timeIntervalSince(wallStart)
    guard pieceDuration >= sessionRotationPolicy.minDuration else { return }

    let criterion = Self.silenceCriterion(
      policy: sessionRotationPolicy, pieceDuration: pieceDuration,
      baseThresholdDB: currentSilenceThresholdDB,
      decisionInterval: Self.meteringInterval * Double(Self.silenceSampleDecimation))
    if power < criterion.thresholdDB {
      consecutiveSilenceSamples += 1
      if consecutiveSilenceSamples >= criterion.decisionsNeeded {
        if criterion.isSoft {
          DebugLogger.log(
            "LIVE-DICTATE: soft-cut pieceSec=\(String(format: "%.1f", pieceDuration)) levelDB=\(String(format: "%.1f", power)) thresholdDB=\(String(format: "%.1f", criterion.thresholdDB))")
        }
        rotateChunk()
      }
    } else {
      consecutiveSilenceSamples = 0
    }
  }

  /// Starts the other recorder, then stops the current one and records its URL as a
  /// completed chunk. Start-before-stop keeps the capture gap-free; the seam sits inside
  /// the detected pause, so a few overlapping milliseconds of silence are harmless.
  private func rotateChunk() {
    guard isSessionActive, let current = activeRecorder else { return }
    let completedURL = current.url
    let completedIndex = chunkURLs.count
    let completedWasSilent = peakPowerDuringChunk < currentSilenceThresholdDB
    let wasRecorderAActive = isRecorderAActive

    do {
      try startChunkRecorder(isRecorderA: !wasRecorderAActive)
    } catch {
      // Keep recording on the current chunk; rotation is an optimization, not a requirement.
      DebugLogger.logError("AUDIO: Chunk rotation failed, continuing current chunk: \(error.logDescription)")
      consecutiveSilenceSamples = 0
      return
    }

    peakPowerDuringChunk = -160
    chunkURLs.append(completedURL)

    // `stop()` lands on `audioQueue` behind the new recorder's `record()`, so the seam stays
    // gap-free. `onChunkFinalized` waits for it to return: stop() is what closes the WAV, and
    // DictateStreamingSession starts reading that file the moment it is told about it.
    audioQueue.async { [weak self] in
      current.stop()
      DispatchQueue.main.async {
        guard let self else { return }
        DebugLogger.logAudio(
          "AUDIO: Rotated dictate chunk \(completedIndex) at silence boundary (silent=\(completedWasSilent), noiseFloor=\(String(format: "%.1f", self.noiseFloorDB ?? -160)), threshold=\(String(format: "%.1f", self.currentSilenceThresholdDB)), \(completedURL.lastPathComponent))")
        self.onChunkFinalized?(completedURL, completedIndex, completedWasSilent)
      }
    }
  }

  // MARK: - Final delivery

  /// Merges the session's chunk WAVs into one file. Single-chunk sessions (the common
  /// case for short dictations) skip merging and deliver the chunk untouched.
  private func mergeChunks(_ urls: [URL]) throws -> URL {
    guard urls.count > 1 else { return urls[0] }

    let outputURL = (urls[0].deletingLastPathComponent())
      .appendingPathComponent("recording_\(Date().timeIntervalSince1970)_merged.wav")
    guard let firstFile = try? AVAudioFile(forReading: urls[0]) else {
      throw NSError(
        domain: Constants.errorDomain, code: Constants.recordingUnsuccessfulCode,
        userInfo: [NSLocalizedDescriptionKey: String(localized: "Could not read first chunk for merging")])
    }
    let output = try AVAudioFile(
      forWriting: outputURL,
      settings: firstFile.fileFormat.settings,
      commonFormat: firstFile.processingFormat.commonFormat,
      interleaved: firstFile.processingFormat.isInterleaved
    )
    for url in urls {
      let source = try AVAudioFile(forReading: url)
      guard
        let buffer = AVAudioPCMBuffer(
          pcmFormat: source.processingFormat, frameCapacity: 65_536)
      else { continue }
      while source.framePosition < source.length {
        try source.read(into: buffer)
        guard buffer.frameLength > 0 else { break }
        try output.write(from: buffer)
      }
    }
    output.close()
    return outputURL
  }

  private func finalizeSession(finalChunkURL: URL) {
    // Hand the tail chunk to the streaming session BEFORE merging, so its transcription
    // runs in parallel with the merge. Only fires when rotations happened — single-chunk
    // recordings take the plain path.
    if !chunkURLs.isEmpty {
      let tailWasSilent = peakPowerDuringChunk < currentSilenceThresholdDB
      onFinalChunk?(finalChunkURL, chunkURLs.count, tailWasSilent)
    }
    chunkURLs.append(finalChunkURL)
    let urls = chunkURLs

    // Merge off the main thread: a 5-minute recording is ~14 MB of AVAudioFile I/O.
    // The tail chunk is already in flight via onFinalChunk; the merged WAV is only
    // needed for the usage-log sample and the single-shot fallback.
    audioQueue.async { [weak self] in
      guard let self else { return }
      do {
        let deliveredURL = try self.mergeChunks(urls)
        let fileSize =
          (try FileManager.default.attributesOfItem(atPath: deliveredURL.path)[.size] as? Int64) ?? 0
        guard fileSize > 0 else {
          throw NSError(
            domain: Constants.errorDomain, code: Constants.emptyFileCode,
            userInfo: [NSLocalizedDescriptionKey: String(localized: "Recording file is empty")])
        }
        DispatchQueue.main.async {
          if urls.count > 1 {
            DebugLogger.logAudio(
              "AUDIO: Merged \(urls.count) dictate chunks into \(deliveredURL.lastPathComponent) (\(fileSize) bytes)")
          }
          // The delivered file now belongs to the delegate (its job deletes it, and Retry /
          // "Transcribe Cancelled Recording" may keep it for a long time). Stop tracking it so the
          // next `beginSession` / `cleanup` can never delete a recording that is still referenced.
          self.chunkURLs.removeAll { $0 == deliveredURL }
          self.delegate?.audioRecorderDidFinishRecording(audioURL: deliveredURL)
        }
      } catch {
        DebugLogger.logError("AUDIO: Finalizing dictate recording failed: \(error.logDescription)")
        DispatchQueue.main.async {
          self.delegate?.audioRecorderDidFailWithError(error)
        }
      }
    }
  }
}

// MARK: - MicrophoneRecorderDelegate
extension ChunkedDictateRecorder: MicrophoneRecorderDelegate {
  func microphoneRecorderDidFinishRecording(_ recorder: MicrophoneRecorder, successfully flag: Bool) {
    // Deferred release, identity-checked — same CoreAudio I/O-cycle courtesy as AudioRecorder.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self, weak recorder] in
      guard let self, let recorder else { return }
      if self.recorderA === recorder { self.recorderA = nil }
      if self.recorderB === recorder { self.recorderB = nil }
      if self.activeRecorder === recorder, !self.isSessionActive { self.activeRecorder = nil }
    }

    // Mid-session stops are rotated-out chunks; their URLs are already tracked.
    guard !isSessionActive, recorder === activeRecorder else { return }

    let url = recorder.url
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      if flag {
        self.finalizeSession(finalChunkURL: url)
      } else {
        let error = NSError(
          domain: Constants.errorDomain, code: Constants.recordingUnsuccessfulCode,
          userInfo: [NSLocalizedDescriptionKey: String(localized: "Recording finished unsuccessfully")])
        self.delegate?.audioRecorderDidFailWithError(error)
      }
    }
  }

  func microphoneRecorderEncodeErrorDidOccur(_ recorder: MicrophoneRecorder, error: Error?) {
    if let error {
      delegate?.audioRecorderDidFailWithError(error)
    }
  }
}

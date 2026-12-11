import AVFoundation
import Foundation

/// Delegate protocol for receiving live meeting recording events
protocol LiveMeetingRecorderDelegate: AnyObject {
  /// Called when a chunk has finished recording and is ready for transcription.
  /// `isSilent` is true when the peak audio level during the chunk stayed below the silence threshold.
  /// `isFinal` is true only for the single chunk that is delivered from `stopSession()` —
  /// the delegate uses this to know the recorder will deliver no further chunks.
  func liveMeetingRecorder(didFinishChunk audioURL: URL, chunkIndex: Int, startTime: TimeInterval, isSilent: Bool, isFinal: Bool)

  /// Called when recording fails
  func liveMeetingRecorder(didFailWithError error: Error)

  /// Called when `stopSession()` finished but there is no final chunk to deliver (empty or failed
  /// file). Lets the delegate stop waiting for a final chunk instead of timing out.
  func liveMeetingRecorderDidEndWithoutFinalChunk()
}

/// Double-buffer audio recorder for seamless live meeting transcription.
/// Uses two MicrophoneRecorder instances that alternate to ensure no audio is lost.
/// Chunks are split at silence boundaries (pause ≥ 1.5s) with a fallback max duration.
class LiveMeetingRecorder: NSObject {

  // MARK: - Constants
  private enum Constants {
    static let sampleRate: Double = 24000.0
    static let numberOfChannels = 1
    static let bitDepth = 16
    static let errorDomain = "LiveMeetingRecorder"
    static let permissionDeniedCode = 2001
  }

  // MARK: - Properties
  weak var delegate: LiveMeetingRecorderDelegate?

  /// Main thread. One metering interval of speech: mic `averagePower` or system-audio
  /// `recentPowerDB` (both RMS dB), whichever is higher, was at or above the silence threshold.
  /// The session sums these to notice a recording that hears speech but writes no text.
  var onSpeechAboveSilence: ((TimeInterval) -> Void)?

  /// System audio (the other participants) captured next to the microphone in Online meeting
  /// mode. Nil in person: every code path below then behaves exactly as without it. Main thread.
  /// The tracks stay separate until a chunk is delivered, where `mixSystemAudio` folds the
  /// matching slice into the chunk's WAV.
  var systemAudio: SystemAudioBuffer?

  /// Maximum chunk duration (fallback if no silence detected)
  /// Rotation cadence. Mutable so the session can switch to a responsive cadence while the user is
  /// watching the live view — see `updateMaxChunkDuration`.
  private var maxChunkDuration: TimeInterval
  /// Minimum chunk duration before silence-based rotation is allowed. Mutable for the same reason as
  /// `maxChunkDuration` — see `updateCadence`.
  private var minChunkDuration: TimeInterval
  /// How long silence must last to trigger rotation
  private let silenceDuration: TimeInterval
  /// dB threshold below which audio is considered silence
  private let silenceThresholdDB: Float
  /// How often to poll audio metering
  private let meteringInterval: TimeInterval

  /// `AVAudioRecorder.record()` and `.stop()` block on CoreAudio's I/O thread and have been
  /// caught wedging the main thread for seconds (see `ChunkedDictateRecorder`, same fix).
  /// Serial on purpose: rotation enqueues the new recorder's `record()` before the old one's
  /// `stop()`, and that order is what keeps capture gap-free.
  private let audioQueue = DispatchQueue(
    label: "com.whispershortcut.live-meeting-recorder", qos: .userInitiated)

  /// Double-buffer recorders
  private var recorderA: MicrophoneRecorder?
  private var recorderB: MicrophoneRecorder?

  /// Currently active recorder (points to A or B)
  private var activeRecorder: MicrophoneRecorder?

  /// URL for currently recording audio
  private var activeRecordingURL: URL?

  /// Hard-max fallback timer
  private var chunkTimer: Timer?

  /// Fast-polling timer for silence detection
  private var meteringTimer: Timer?

  /// Current chunk index
  private var chunkIndex: Int = 0

  /// Session start time for calculating timestamps
  private var sessionStartTime: Date?

  /// Current chunk start time (relative to meeting start, including any resume offset)
  private var currentChunkStartTime: TimeInterval = 0

  /// When the current chunk started recording (wall clock)
  private var currentChunkWallStart: Date?

  /// Seconds already elapsed before this recorder started (set when resuming a meeting).
  private var resumeTimeOffset: TimeInterval = 0

  /// The recorder `stopSession()` stopped, with the chunk metadata captured at that moment. Only this
  /// instance (by identity) may be delivered as the final chunk; a recorder stopped by rotation is
  /// delivered by `rotateAndDeliver` as a normal chunk. Main thread only.
  private var finalRecorder: (
    recorder: MicrophoneRecorder, index: Int, startTime: TimeInterval, isSilent: Bool,
    wallStart: Date?, systemAudio: SystemAudioBuffer?
  )?

  /// Chunks cut by rotation whose delivery to the delegate is still queued behind `stop()` and
  /// mixing on `audioQueue`. If the process ends in that window the delegate never sees them;
  /// `stopForTermination` hands them back so the audio is not lost. Main thread only.
  private var undeliveredChunks: [URL: (startTime: TimeInterval, isSilent: Bool)] = [:]

  /// True while a chunk cut by rotation is still queued behind `stop()` / mixing and has not been
  /// handed to the delegate. A failure reported in that window arrives before the chunk does.
  var hasUndeliveredChunks: Bool { !undeliveredChunks.isEmpty }

  #if DEBUG
  func markUndeliveredChunkForTesting(_ url: URL) { undeliveredChunks[url] = (0, false) }
  func clearUndeliveredChunksForTesting() { undeliveredChunks = [:] }
  #endif

  /// Flag indicating if session is active
  private(set) var isSessionActive: Bool = false

  /// Flag indicating which recorder is active (true = A, false = B)
  private var isRecorderAActive: Bool = true

  /// Consecutive silence samples counter
  private var consecutiveSilenceSamples: Int = 0

  /// Peak audio power (dB) observed during the current chunk; used to flag fully-silent chunks
  private var peakPowerDuringChunk: Float = -160

  /// Number of silence samples needed to trigger rotation
  private var silenceSamplesNeeded: Int {
    max(1, Int(ceil(silenceDuration / meteringInterval)))
  }

  // MARK: - Initialization

  init(
    maxChunkDuration: TimeInterval = SettingsDefaults.liveMeetingChunkInterval.rawValue,
    minChunkDuration: TimeInterval = AppConstants.liveMeetingChunkMinDuration,
    silenceDuration: TimeInterval = AppConstants.liveMeetingSilenceDuration,
    silenceThresholdDB: Float = AppConstants.liveMeetingSilenceThresholdDB,
    meteringInterval: TimeInterval = AppConstants.liveMeetingMeteringInterval
  ) {
    self.maxChunkDuration = maxChunkDuration
    self.minChunkDuration = minChunkDuration
    self.silenceDuration = silenceDuration
    self.silenceThresholdDB = silenceThresholdDB
    self.meteringInterval = meteringInterval
    super.init()
  }

  // MARK: - Public Methods

  /// Starts a new live meeting recording session. When resuming, pass the total seconds
  /// already elapsed in the meeting so new chunk timestamps continue from that offset.
  func startSession(resumeTimeOffset: TimeInterval = 0) {
    DebugLogger.log("LIVE-MEETING: Starting session (max=\(maxChunkDuration)s, min=\(minChunkDuration)s, silence=\(silenceDuration)s, resumeOffset=\(resumeTimeOffset)s)")

    self.resumeTimeOffset = max(0, resumeTimeOffset)

    requestMicrophonePermission { [weak self] granted in
      guard let self = self else { return }

      if granted {
        self.beginSession()
      } else {
        let error = NSError(
          domain: Constants.errorDomain,
          code: Constants.permissionDeniedCode,
          userInfo: [NSLocalizedDescriptionKey: String(localized: "Microphone permission denied")]
        )
        self.delegate?.liveMeetingRecorder(didFailWithError: error)
      }
    }
  }

  /// Changes the rotation cadence mid-session (see `AppConstants.liveMeetingFastChunkInterval`).
  ///
  /// Shortening the maximum reschedules the pending rotation so the change takes effect on the
  /// *current* chunk rather than a minute later — the point of switching is that someone just
  /// started watching. Lengthening it applies from the next chunk, since cutting a chunk short
  /// gains nothing. Both keep the running recorder untouched; only the timer moves.
  ///
  /// The minimum moves with it: it gates silence-based rotation, so leaving it at the background
  /// value would swallow most of the benefit of a short maximum.
  func updateCadence(maxChunkDuration newValue: TimeInterval, minChunkDuration newMin: TimeInterval) {
    minChunkDuration = max(1, min(newMin, newValue))
    let clamped = max(minChunkDuration, newValue)
    guard abs(clamped - maxChunkDuration) > 0.5 else { return }
    let shortened = clamped < maxChunkDuration
    maxChunkDuration = clamped
    DebugLogger.logAudio(
      "LIVE-MEETING: Chunk cadence now max=\(Int(clamped))s min=\(Int(minChunkDuration))s")
    guard isSessionActive, shortened, let wallStart = currentChunkWallStart else { return }

    let elapsed = Date().timeIntervalSince(wallStart)
    let remaining = clamped - elapsed
    chunkTimer?.invalidate()
    if remaining <= 0 {
      rotateAndDeliver()
      return
    }
    chunkTimer = Timer.scheduledTimer(withTimeInterval: remaining, repeats: false) { [weak self] _ in
      guard let self, self.isSessionActive else { return }
      DebugLogger.logAudio("LIVE-MEETING: Max chunk duration reached, rotating")
      self.rotateAndDeliver()
    }
  }

  /// Closes the current chunk right now and starts the next one, so audio the user just heard can be
  /// transcribed instead of sitting in a recorder for another cadence interval. Used when they ask
  /// the meeting chat a question — the answer has to cover what was said seconds ago.
  ///
  /// Returns the index of the chunk it cut, so the caller can wait for exactly that chunk's
  /// transcript rather than for whichever chunk happens to finish next. Nil when there is nothing
  /// worth cutting: no session, or a chunk so young that the file would hold little more than the
  /// request itself.
  @discardableResult
  func rotateNow(minimumChunkAge: TimeInterval = 1.0) -> Int? {
    guard isSessionActive, let wallStart = currentChunkWallStart else { return nil }
    guard Date().timeIntervalSince(wallStart) >= minimumChunkAge else { return nil }
    let cutIndex = chunkIndex
    DebugLogger.logAudio("LIVE-MEETING: Rotating on demand (chunk \(cutIndex))")
    rotateAndDeliver()
    return cutIndex
  }

  /// Stops the current session and delivers the final chunk
  func stopSession() {
    DebugLogger.log("LIVE-MEETING: Stopping session")

    isSessionActive = false
    chunkTimer?.invalidate()
    chunkTimer = nil
    meteringTimer?.invalidate()
    meteringTimer = nil

    // Deliberately not gated on `isRecording`: a stop landing in the window before the async
    // `record()` has flipped that flag must still end the session. Queued behind any in-flight
    // record()/stop(), so it can never overtake a rotation.
    if let activeRecorder {
      finalRecorder = (
        activeRecorder, chunkIndex, max(0, currentChunkStartTime),
        peakPowerDuringChunk < silenceThresholdDB, currentChunkWallStart, systemAudio
      )
      audioQueue.async { activeRecorder.stop() }
    } else {
      delegate?.liveMeetingRecorderDidEndWithoutFinalChunk()
    }
  }

  /// Ends the session synchronously because the process is about to exit, and hands back every chunk
  /// that has audio the delegate has not received: the one being recorded (also the final chunk of a
  /// Stop that was still draining) and chunks cut by rotation whose delivery was still queued.
  ///
  /// The delegate is detached first: the normal path delivers chunks asynchronously, which would
  /// race process exit. `stop()` finalizes the WAV before returning, and a barrier
  /// on `audioQueue` waits for queued `stop()`s and mixing, so every returned file is complete.
  /// Chunks under a second or silent are not worth keeping; their files are deleted.
  func stopForTermination() -> [(url: URL, startTime: TimeInterval)] {
    delegate = nil
    isSessionActive = false
    chunkTimer?.invalidate()
    chunkTimer = nil
    meteringTimer?.invalidate()
    meteringTimer = nil

    // A Stop in progress carries the metadata of its final chunk; otherwise the live chunk's.
    let final = finalRecorder
    finalRecorder = nil
    let url = activeRecordingURL
    let startTime = max(0, final?.startTime ?? currentChunkStartTime)
    let wallStart = final?.wallStart ?? currentChunkWallStart
    let age = wallStart.map { Date().timeIntervalSince($0) } ?? 0
    let systemBuffer = final?.systemAudio ?? systemAudio
    activeRecorder?.stop()
    for other in [recorderA, recorderB] where other !== activeRecorder {
      other?.stop()
    }
    activeRecorder = nil
    activeRecordingURL = nil
    // Waits for the rotation work already queued (stop + mixing of the chunks cut before this).
    let drained = DispatchSemaphore(value: 0)
    audioQueue.async { drained.signal() }
    _ = drained.wait(timeout: .now() + 3)

    var kept: [(url: URL, startTime: TimeInterval)] = []
    for (rotatedURL, info) in undeliveredChunks {
      let size = (try? FileManager.default.attributesOfItem(atPath: rotatedURL.path))?[.size] as? Int64 ?? 0
      if size > 0, !info.isSilent {
        kept.append((rotatedURL, info.startTime))
      } else {
        try? FileManager.default.removeItem(at: rotatedURL)
      }
    }
    undeliveredChunks = [:]

    guard let url, !kept.contains(where: { $0.url == url }) else { return kept }
    let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int64 ?? 0
    guard size > 0, age >= 1 else {
      try? FileManager.default.removeItem(at: url)
      return kept
    }
    if let systemBuffer, let wallStart {
      Self.mixSystemAudioLogged(
        into: url, buffer: systemBuffer, wallStart: wallStart, chunkIndex: final?.index ?? chunkIndex)
    }
    kept.append((url, startTime))
    return kept
  }

  // MARK: - System audio mixing

  /// Folds the system audio recorded since `wallStart` into the finished mic WAV at `url`,
  /// in place. The WAV must already be closed (after the recorder's `stop()`).
  static func mixSystemAudio(into url: URL, buffer: SystemAudioBuffer, wallStart: Date) throws {
    _ = try mixSystemAudioReturningPeak(into: url, buffer: buffer, wallStart: wallStart)
  }

  /// Same as `mixSystemAudio`, returning the duration and system peak for logging.
  private static func mixSystemAudioReturningPeak(
    into url: URL, buffer: SystemAudioBuffer, wallStart: Date
  ) throws -> (duration: TimeInterval, peakDB: Float) {
    let file = try AVAudioFile(forReading: url)
    let rate = file.fileFormat.sampleRate
    let duration = Double(file.length) / rate
    let samples = buffer.extract(from: wallStart, duration: duration, outputRate: rate)
    try MeetingAudioMixer.mixInPlace(micURL: url, system: samples)
    return (duration, MeetingAudioMixer.peakPowerDB(samples))
  }

  /// Mixing for delivery points: a failure is logged and the chunk is delivered mic-only.
  private static func mixSystemAudioLogged(
    into url: URL, buffer: SystemAudioBuffer, wallStart: Date, chunkIndex: Int
  ) {
    do {
      let result = try mixSystemAudioReturningPeak(into: url, buffer: buffer, wallStart: wallStart)
      DebugLogger.logAudio(
        "LIVE-MEETING: Mixed system audio into chunk \(chunkIndex) (\(String(format: "%.1f", result.duration))s, system peak \(String(format: "%.1f", result.peakDB)) dB)")
    } catch {
      DebugLogger.logError("LIVE-MEETING: Mixing system audio into chunk \(chunkIndex) failed, delivering microphone only: \(error)")
    }
  }

  // MARK: - Private Methods

  private func requestMicrophonePermission(completion: @escaping (Bool) -> Void) {
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .authorized:
      completion(true)
    case .notDetermined:
      AVCaptureDevice.requestAccess(for: .audio) { granted in
        DispatchQueue.main.async {
          completion(granted)
        }
      }
    case .denied, .restricted:
      DebugLogger.logWarning("LIVE-MEETING: Microphone permission denied or restricted")
      completion(false)
    @unknown default:
      completion(false)
    }
  }

  private func beginSession() {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }

      self.sessionStartTime = Date()
      self.chunkIndex = 0
      self.currentChunkStartTime = self.resumeTimeOffset
      self.currentChunkWallStart = Date()
      self.consecutiveSilenceSamples = 0
      self.isSessionActive = true
      self.isRecorderAActive = true
      self.finalRecorder = nil

      do {
        try self.startRecording(isRecorderA: true)
        self.scheduleTimers()
      } catch {
        DebugLogger.logError("LIVE-MEETING: Failed to start session: \(error)")
        self.delegate?.liveMeetingRecorder(didFailWithError: error)
        return
      }
    }
  }

  private func startRecording(isRecorderA: Bool) throws {
    let url = createRecordingURL(isRecorderA: isRecorderA)
    let settings = createRecordingSettings()

    let recorder = try MicrophoneRecorderFactory.make(url: url, settings: settings)
    recorder.delegate = self

    if isRecorderA {
      recorderA = recorder
    } else {
      recorderB = recorder
    }

    activeRecorder = recorder
    activeRecordingURL = url
    isRecorderAActive = isRecorderA

    // State is committed above so `checkSilence` and `rotateAndDeliver` read a consistent
    // recorder immediately; only the blocking `record()` waits on `audioQueue`. The metering
    // guard simply skips the handful of ticks before `isRecording` flips true.
    let startingChunkIndex = chunkIndex
    audioQueue.async { [weak self] in
      guard recorder.record() else {
        DispatchQueue.main.async {
          guard let self, self.activeRecorder === recorder, self.isSessionActive else { return }
          let error = LiveMeetingRecorderError.recordingFailed(reason: String(localized: "Failed to start recording"))
          DebugLogger.logError("LIVE-MEETING: Recorder failed to start, tearing down session")
          self.isSessionActive = false
          self.chunkTimer?.invalidate()
          self.chunkTimer = nil
          self.meteringTimer?.invalidate()
          self.meteringTimer = nil
          self.delegate?.liveMeetingRecorder(didFailWithError: error)
        }
        return
      }
      // The provisional wall start was taken on main before this queue ran. `record()` can
      // sit here for seconds, and system audio is extracted from that stamp, so replace it
      // with the time capture actually began. Recorder identity, not chunk index:
      // `rotateAndDeliver` increments the index after `startRecording` returns, so an index
      // captured here never matches a rotated chunk.
      let started = Date()
      DebugLogger.logAudio("LIVE-MEETING: Started recording chunk \(startingChunkIndex) with recorder \(isRecorderA ? "A" : "B")")
      DispatchQueue.main.async {
        guard let self, self.activeRecorder === recorder else { return }
        self.currentChunkWallStart = started
      }
    }
  }

  private func createRecordingURL(isRecorderA: Bool) -> URL {
    let documentsPath = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
      ?? FileManager.default.temporaryDirectory
    let suffix = isRecorderA ? "a" : "b"
    return documentsPath.appendingPathComponent("live_meeting_\(Date().timeIntervalSince1970)_\(suffix).wav")
  }

  private func createRecordingSettings() -> [String: Any] {
    return [
      AVFormatIDKey: Int(kAudioFormatLinearPCM),
      AVSampleRateKey: Constants.sampleRate,
      AVNumberOfChannelsKey: Constants.numberOfChannels,
      AVLinearPCMBitDepthKey: Constants.bitDepth,
      AVLinearPCMIsFloatKey: false,
      AVLinearPCMIsBigEndianKey: false,
      AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
    ]
  }

  private func scheduleTimers() {
    chunkTimer?.invalidate()
    meteringTimer?.invalidate()
    consecutiveSilenceSamples = 0
    peakPowerDuringChunk = -160

    chunkTimer = Timer.scheduledTimer(withTimeInterval: maxChunkDuration, repeats: false) { [weak self] _ in
      guard let self, self.isSessionActive else { return }
      DebugLogger.logAudio("LIVE-MEETING: Max chunk duration reached, rotating")
      self.rotateAndDeliver()
    }

    meteringTimer = Timer.scheduledTimer(withTimeInterval: meteringInterval, repeats: true) { [weak self] _ in
      self?.checkSilence()
    }
  }

  private func checkSilence() {
    guard isSessionActive, let recorder = activeRecorder, recorder.isRecording else { return }
    guard let wallStart = currentChunkWallStart else { return }
    let elapsed = Date().timeIntervalSince(wallStart)

    recorder.updateMeters()
    // A remote speaker only shows up in the system audio, so it counts as "not silent" too:
    // otherwise silence rotation would cut them mid-sentence.
    let power = max(
      recorder.averagePower(forChannel: 0),
      systemAudio?.recentPowerDB(window: meteringInterval) ?? -160)
    // Track peak over the ENTIRE chunk (not only after minChunkDuration) so the
    // isSilent flag reflects whether any speech occurred anywhere in the chunk.
    if power > peakPowerDuringChunk { peakPowerDuringChunk = power }

    // Counted before the minimum-chunk guard: that guard only delays silence rotation.
    // The opening seconds of a chunk are still speech the stall watchdog has to hear.
    if power >= silenceThresholdDB {
      onSpeechAboveSilence?(meteringInterval)
    }

    // Silence-based rotation only kicks in after minChunkDuration.
    guard elapsed >= minChunkDuration else { return }

    if power < silenceThresholdDB {
      consecutiveSilenceSamples += 1
      if consecutiveSilenceSamples >= silenceSamplesNeeded {
        DebugLogger.logAudio("LIVE-MEETING: Silence detected after \(String(format: "%.0f", elapsed))s, rotating")
        rotateAndDeliver()
      }
    } else {
      consecutiveSilenceSamples = 0
    }
  }

  /// Rotates to the other recorder and delivers the completed chunk
  private func rotateAndDeliver() {
    guard isSessionActive else { return }

    let completedChunkIndex = chunkIndex
    let completedChunkStartTime = currentChunkStartTime
    let completedRecordingURL = activeRecordingURL
    let wasRecorderAActive = isRecorderAActive
    let chunkWasSilent = peakPowerDuringChunk < silenceThresholdDB
    // Captured now: detaching `systemAudio` later (mode switch, session end) must not lose this chunk's audio.
    let completedWallStart = currentChunkWallStart
    let completedSystemAudio = systemAudio

    let nextChunkStartTime = (sessionStartTime != nil)
      ? resumeTimeOffset + Date().timeIntervalSince(sessionStartTime!)
      : currentChunkStartTime + maxChunkDuration

    do {
      try startRecording(isRecorderA: !wasRecorderAActive)
      chunkIndex += 1
      currentChunkStartTime = nextChunkStartTime
      currentChunkWallStart = Date()
      scheduleTimers()
    } catch {
      DebugLogger.logError("LIVE-MEETING: Failed to start next recorder: \(error)")
      // Tear down cleanly to avoid a zombie session where the old timer keeps
      // firing rotations against a recorder we can no longer advance.
      isSessionActive = false
      chunkTimer?.invalidate()
      chunkTimer = nil
      meteringTimer?.invalidate()
      meteringTimer = nil
      let stopped = wasRecorderAActive ? recorderA : recorderB
      // Still deliver the completed chunk so in-flight audio isn't silently lost.
      // Mark it final because no further chunks will come (session torn down).
      if let url = completedRecordingURL {
        undeliveredChunks[url] = (completedChunkStartTime, chunkWasSilent)
        activeRecordingURL = nil
        // Delivery waits for stop() — it is what closes the WAV, and the delegate reads
        // the file as soon as it is handed the URL.
        audioQueue.async { [weak self] in
          stopped?.stop()
          if let completedSystemAudio, let completedWallStart {
            Self.mixSystemAudioLogged(
              into: url, buffer: completedSystemAudio, wallStart: completedWallStart,
              chunkIndex: completedChunkIndex)
          }
          DispatchQueue.main.async {
            self?.undeliveredChunks.removeValue(forKey: url)
            self?.delegate?.liveMeetingRecorder(
              didFinishChunk: url,
              chunkIndex: completedChunkIndex,
              startTime: completedChunkStartTime,
              isSilent: chunkWasSilent,
              isFinal: true
            )
            self?.delegate?.liveMeetingRecorder(didFailWithError: error)
          }
        }
      } else {
        audioQueue.async { stopped?.stop() }
        DispatchQueue.main.async { [weak self] in
          self?.delegate?.liveMeetingRecorder(didFailWithError: error)
        }
      }
      return
    }

    // Queued behind the new recorder's record(), so the seam stays gap-free. Delivery is
    // chained after stop() because stop() is what closes the WAV the delegate will read.
    let stopped = wasRecorderAActive ? recorderA : recorderB
    if let completedRecordingURL {
      undeliveredChunks[completedRecordingURL] = (completedChunkStartTime, chunkWasSilent)
    }
    audioQueue.async { [weak self] in
      stopped?.stop()
      guard let url = completedRecordingURL else { return }
      if let completedSystemAudio, let completedWallStart {
        Self.mixSystemAudioLogged(
          into: url, buffer: completedSystemAudio, wallStart: completedWallStart,
          chunkIndex: completedChunkIndex)
      }
      DispatchQueue.main.async {
        guard let self else { return }
        self.undeliveredChunks.removeValue(forKey: url)
        // Same empty-file check as the final chunk: a closed WAV with no bytes is deleted,
        // not handed to transcription.
        let fileSize = Self.chunkFileSize(url)
        guard fileSize > 0 else {
          DebugLogger.logWarning(
            "LIVE-MEETING: Rotated chunk \(completedChunkIndex) is empty, skipping")
          try? FileManager.default.removeItem(at: url)
          return
        }
        self.delegate?.liveMeetingRecorder(
          didFinishChunk: url,
          chunkIndex: completedChunkIndex,
          startTime: completedChunkStartTime,
          isSilent: chunkWasSilent,
          isFinal: false
        )
      }
    }
  }

  /// Bytes in a closed chunk WAV. Missing or unreadable counts as empty, so the caller deletes
  /// it instead of delivering a file it could not stat. The deliver threshold stays `> 0`.
  private static func chunkFileSize(_ url: URL) -> Int64 {
    ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int64) ?? 0
  }
}

// MARK: - MicrophoneRecorderDelegate

extension LiveMeetingRecorder: MicrophoneRecorderDelegate {

  func microphoneRecorderDidFinishRecording(_ recorder: MicrophoneRecorder, successfully flag: Bool) {
    let url = recorder.url

    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
      if recorder === self?.recorderA {
        self?.recorderA = nil
      } else if recorder === self?.recorderB {
        self?.recorderB = nil
      }
    }

    // All state is read on main, where it is owned. The recorder delegate may call off-main.
    DispatchQueue.main.async { [weak self] in
      guard let self, !self.isSessionActive, let final = self.finalRecorder,
        final.recorder === recorder
      else {
        // A recorder stopped by rotation: `rotateAndDeliver` delivers it with its own metadata.
        return
      }
      self.finalRecorder = nil
      // This chunk is now the delegate's (or gone); a termination must not keep it a second time.
      if self.activeRecordingURL == url { self.activeRecordingURL = nil }
      // A failed stop still closes a WAV that usually holds the audio up to the failure.
      // Empty either way: delete. Non-empty: deliver, whether or not `stop` reported success.
      let fileSize = Self.chunkFileSize(url)
      var deliver = false
      if fileSize > 0 {
        if flag {
          DebugLogger.log("LIVE-MEETING: Final chunk recorded successfully (\(fileSize) bytes)")
        } else {
          DebugLogger.log(
            "LIVE-MEETING: Final chunk recording failed; delivering \(fileSize) bytes recorded so far")
        }
        deliver = true
      } else if flag {
        DebugLogger.logWarning("LIVE-MEETING: Final chunk is empty, skipping")
        try? FileManager.default.removeItem(at: url)
      } else {
        DebugLogger.logWarning(
          "LIVE-MEETING: Final chunk recording failed and the file is empty, deleting it")
        try? FileManager.default.removeItem(at: url)
      }
      if deliver {
        if let buffer = final.systemAudio, let wallStart = final.wallStart {
          Self.mixSystemAudioLogged(
            into: url, buffer: buffer, wallStart: wallStart, chunkIndex: final.index)
        }
        self.delegate?.liveMeetingRecorder(
          didFinishChunk: url, chunkIndex: final.index, startTime: final.startTime,
          isSilent: final.isSilent, isFinal: true)
      } else {
        self.delegate?.liveMeetingRecorderDidEndWithoutFinalChunk()
      }
    }
  }

  func microphoneRecorderEncodeErrorDidOccur(_ recorder: MicrophoneRecorder, error: Error?) {
    if let error = error {
      DebugLogger.logError("LIVE-MEETING: Encode error: \(error)")
      delegate?.liveMeetingRecorder(didFailWithError: error)
    }
  }
}

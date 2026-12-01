//
//  SpeechActivityGate.swift
//  WhisperShortcut
//
//  Silero VAD (FluidAudio) in front of cloud transcription. A chunk that is noise or a long
//  pause used to be uploaded anyway, and gpt-transcribe answered with the glossary keywords.
//  This gate drops a chunk with almost no speech and trims a long quiet head or tail.
//  Offline Whisper, Parakeet and Qwen never come through here.
//

import AVFoundation
import FluidAudio
import Foundation

private enum SpeechActivityGateError: Error {
  case emptyRange
  case unreadableAudio
}

/// One Silero model for the process. `decide` never waits on the download: until `prepare`
/// has finished, it returns nil and the caller uploads the chunk as before.
actor SpeechActivityGate {
  static let shared = SpeechActivityGate()

  enum Decision: Equatable {
    case noSpeech
    case keep
    /// Keep samples in `[start, end)` of the original file. Times are seconds.
    case trim(start: TimeInterval, end: TimeInterval)
  }

  private enum LoadState {
    case notStarted
    case loading
    case ready(VadManager)
    case failed
  }

  private var loadState: LoadState = .notStarted

  private static func isSettled(_ state: LoadState) -> Bool {
    switch state {
    case .ready, .failed: return true
    case .notStarted, .loading: return false
    }
  }

  /// True only when a cloud dictation may load Silero. The kill switch and Offline Mode
  /// both refuse the download: FluidAudio fetches the model from huggingface.co.
  nonisolated static func shouldPrepare(gateEnabled: Bool, offlineMode: Bool) -> Bool {
    gateEnabled && !offlineMode
  }

  /// Loads `silero-vad-coreml` once. A failure is logged once and the gate stays off
  /// for this launch. Never throws. Does nothing while the kill switch is off or Offline
  /// Mode is on, and leaves the load unstarted so a later cloud dictation can try again.
  func prepare() async {
    guard Self.shouldPrepare(gateEnabled: Self.isEnabled, offlineMode: OfflineMode.isEnabled) else {
      return
    }
    guard case .notStarted = loadState else { return }
    loadState = .loading
    let started = CFAbsoluteTimeGetCurrent()
    do {
      // `VadManager` downloads the model when it is missing; a test profile blocks that.
      // (Folder name differs across FluidAudio versions: "silero-vad", "silero-vad-coreml".)
      if TestProfile.isActive {
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: ParakeetBackend.modelsRoot.path)) ?? []
        if !entries.contains(where: { $0.hasPrefix("silero-vad") }) {
          try TestProfile.checkModelDownloadAllowed("silero-vad")
        }
      }
      // 0.5 is Silero's standard threshold. The package default (0.85) drops quiet speech,
      // and this gate's job is to drop audio, so a miss here is a lost dictation.
      let manager = try await VadManager(config: VadConfig(defaultThreshold: 0.5))
      loadState = .ready(manager)
      let milliseconds = Int(((CFAbsoluteTimeGetCurrent() - started) * 1000).rounded())
      DebugLogger.log("SPEECH-GATE: Silero VAD ready (\(milliseconds)ms)")
    } catch {
      loadState = .failed
      DebugLogger.logWarning("SPEECH-GATE: Silero VAD failed to load: \(error.logDescription)")
    }
  }

  /// nil means the gate is off, not loaded yet, or could not read this file. The caller
  /// then does what it did before this gate existed. `waitForLoad` > 0 waits up to that many
  /// seconds for the model (starting the load itself when needed) before giving up.
  func decide(for url: URL, waitForLoad: TimeInterval = 0) async -> Decision? {
    // Offline Mode and the kill switch never download. Without a wait, the first cloud
    // dictation starts the load and still uploads this chunk.
    guard Self.shouldPrepare(gateEnabled: Self.isEnabled, offlineMode: OfflineMode.isEnabled) else {
      return nil
    }
    if case .notStarted = loadState {
      if waitForLoad > 0 {
        // Bounded: a hung download must not hold the prompt longer than `waitForLoad`.
        Task { await self.prepare() }
        let deadline = Date().addingTimeInterval(waitForLoad)
        while !Self.isSettled(loadState), Date() < deadline {
          try? await Task.sleep(nanoseconds: 50_000_000)
        }
      } else {
        Task { await self.prepare() }
      }
    } else if case .loading = loadState, waitForLoad > 0 {
      let deadline = Date().addingTimeInterval(waitForLoad)
      while !Self.isSettled(loadState), Date() < deadline {
        try? await Task.sleep(nanoseconds: 50_000_000)
      }
    }
    // Without a wait, a chunk recorded before the model is ready uploads.
    guard case .ready(let vad) = loadState else { return nil }
    let started = CFAbsoluteTimeGetCurrent()
    do {
      let samples = try AudioConverter().resampleAudioFile(url)
      let vadSegments = try await vad.segmentSpeech(
        samples, config: VadSegmentationConfig(speechPadding: 0.1))
      let duration = Double(samples.count) / 16000
      let segments = vadSegments.map { (start: $0.startTime, end: $0.endTime) }
      let speech = segments.reduce(0.0) { $0 + ($1.end - $1.start) }
      let decision = Self.decision(segments: segments, duration: duration)
      let milliseconds = Int(((CFAbsoluteTimeGetCurrent() - started) * 1000).rounded())
      DebugLogger.logSpeech(
        "SPEECH-GATE: \(Self.label(decision)) (audio \(Self.seconds(duration))s, speech \(Self.seconds(speech))s, \(segments.count) segments, \(milliseconds)ms)")
      return decision
    } catch {
      DebugLogger.logWarning("SPEECH-GATE: could not classify audio: \(error.logDescription)")
      return nil
    }
  }

  /// Pure rule, no audio and no model.
  ///
  /// Under 0.25 s of speech is not a dictation. Otherwise keep a 0.4 s lead-in and a 0.6 s
  /// tail; trim only when that still removes at least 1.5 s. `segments` are in time order
  /// (first start, last end), which is what Silero returns.
  nonisolated static func decision(
    segments: [(start: TimeInterval, end: TimeInterval)],
    duration: TimeInterval
  ) -> Decision {
    let speech = segments.reduce(0.0) { $0 + ($1.end - $1.start) }
    guard speech >= 0.25, let first = segments.first, let last = segments.last else {
      return .noSpeech
    }
    let start = max(0, first.start - 0.4)
    let end = min(duration, last.end + 0.6)
    if (start + (duration - end)) >= 1.5 {
      return .trim(start: start, end: end)
    }
    return .keep
  }

  /// Frames `[start, end)` in the file's own format, written as a new WAV under the temp directory.
  nonisolated static func writeTrimmedCopy(of url: URL, start: TimeInterval, end: TimeInterval) throws -> URL {
    let input = try AVAudioFile(forReading: url)
    let rate = input.fileFormat.sampleRate
    guard rate > 0, end > start else { throw SpeechActivityGateError.emptyRange }
    let startFrame = max(0, min(input.length, AVAudioFramePosition((start * rate).rounded(.down))))
    let endFrame = max(startFrame, min(input.length, AVAudioFramePosition((end * rate).rounded(.down))))
    guard endFrame > startFrame else { throw SpeechActivityGateError.emptyRange }

    let destination = FileManager.default.temporaryDirectory
      .appendingPathComponent("speechgate-\(UUID().uuidString).wav")
    let output: AVAudioFile
    do {
      output = try AVAudioFile(
        forWriting: destination,
        settings: input.fileFormat.settings,
        commonFormat: input.processingFormat.commonFormat,
        interleaved: input.processingFormat.isInterleaved
      )
    } catch {
      try? FileManager.default.removeItem(at: destination)
      throw error
    }

    input.framePosition = startFrame
    let chunk: AVAudioFrameCount = 65_536
    guard let buffer = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: chunk) else {
      output.close()
      try? FileManager.default.removeItem(at: destination)
      throw SpeechActivityGateError.unreadableAudio
    }
    var remaining = endFrame - startFrame
    do {
      while remaining > 0 {
        let count = AVAudioFrameCount(min(AVAudioFramePosition(chunk), remaining))
        try input.read(into: buffer, frameCount: count)
        guard buffer.frameLength > 0 else { throw SpeechActivityGateError.unreadableAudio }
        try output.write(from: buffer)
        remaining -= AVAudioFramePosition(buffer.frameLength)
      }
      output.close()
      return destination
    } catch {
      output.close()
      try? FileManager.default.removeItem(at: destination)
      throw error
    }
  }

  /// Unset means on. No Settings row; this is a kill switch only.
  private nonisolated static var isEnabled: Bool {
    let key = UserDefaultsKeys.speechActivityGateEnabled
    guard UserDefaults.standard.object(forKey: key) != nil else { return true }
    return UserDefaults.standard.bool(forKey: key)
  }

  private nonisolated static func label(_ decision: Decision) -> String {
    switch decision {
    case .noSpeech: return "noSpeech"
    case .keep: return "keep"
    case .trim(let start, let end):
      return "trim(\(seconds(start))-\(seconds(end)))"
    }
  }

  private nonisolated static func seconds(_ value: TimeInterval) -> String {
    String(format: "%.1f", value)
  }
}

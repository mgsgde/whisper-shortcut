import Foundation
import FluidAudio

/// FluidAudio offline diarization for one meeting chunk.
/// The only new FluidAudio importer besides `ParakeetBackend` and `SpeechActivityGate`.
/// Embeddings leave this type as plain arrays and are never logged.
actor MeetingSpeakerDiarizer {
  private var manager: OfflineDiarizerManager?
  private var loading: Task<OfflineDiarizerManager, Error>?
  private var busy = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  /// True when the ~21 MB `speaker-diarization` models are already on disk.
  static func modelsAreInstalled() -> Bool {
    let directory = MLModelConfigurationUtils.defaultModelsDirectory(for: .diarizer)
    return ModelNames.OfflineDiarizer.requiredModels.allSatisfy { name in
      FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path)
    }
  }

  /// Downloads on first use when the models are missing. A test profile with downloads
  /// blocked, and Offline Mode, both refuse the download.
  func prepare() async throws {
    _ = try await loadManager()
  }

  func segments(of audioURL: URL) async throws -> [LocalSpeakerSegment] {
    await acquire()
    do {
      let loaded = try await loadManager()
      let result: DiarizationResult
      do {
        result = try await loaded.process(audioURL)
      } catch OfflineDiarizationError.noSpeechDetected {
        // A quiet chunk is not a broken diarizer. The meeting keeps local labels.
        release()
        return []
      }
      release()
      return Self.segments(from: result)
    } catch {
      release()
      throw error
    }
  }

  private func loadManager() async throws -> OfflineDiarizerManager {
    if let manager { return manager }
    if let loading { return try await loading.value }
    let task = Task { try await self.loadOnce() }
    loading = task
    do {
      let loaded = try await task.value
      manager = loaded
      return loaded
    } catch {
      loading = nil
      throw error
    }
  }

  private func loadOnce() async throws -> OfflineDiarizerManager {
    let created = Self.makeManager()
    if Self.modelsAreInstalled() {
      ModelHub.offlineMode = true
      try await created.prepareModels()
      return created
    }
    if TestProfile.isActive {
      try TestProfile.checkModelDownloadAllowed("speaker-diarization")
    }
    if OfflineMode.isEnabled {
      throw MeetingSpeakerModelError.unavailableOffline
    }
    DebugLogger.log("MEETING-SPEAKERS: Downloading speaker-diarization models")
    // Parakeet keeps FluidAudio's network switch shut. Open it only for this download.
    ModelHub.offlineMode = false
    do {
      try await created.prepareModels()
      ModelHub.offlineMode = true
    } catch {
      ModelHub.offlineMode = true
      throw error
    }
    return created
  }

  private static func makeManager() -> OfflineDiarizerManager {
    var config = OfflineDiarizerConfig()
    // One speaker at each instant, so a word midpoint lands on a single voice.
    config.postProcessing.exclusiveSegments = true
    return OfflineDiarizerManager(config: config)
  }

  private static func segments(from result: DiarizationResult) -> [LocalSpeakerSegment] {
    result.segments.compactMap { segment in
      let start = TimeInterval(segment.startTimeSeconds)
      let end = TimeInterval(segment.endTimeSeconds)
      guard end > start else { return nil }
      var embedding = segment.embedding
      if embedding.isEmpty, let stored = result.speakerDatabase?[segment.speakerId] {
        embedding = stored
      }
      guard !embedding.isEmpty else { return nil }
      return LocalSpeakerSegment(
        start: start, end: end, localSpeakerId: segment.speakerId, embedding: embedding)
    }
  }

  /// `process` awaits, which reenters this actor. The flag keeps a second chunk off the
  /// same `OfflineDiarizerManager` until the first `process` returns.
  private func acquire() async {
    if !busy {
      busy = true
      return
    }
    await withCheckedContinuation { waiters.append($0) }
  }

  private func release() {
    if waiters.isEmpty {
      busy = false
    } else {
      waiters.removeFirst().resume()
    }
  }
}

enum MeetingSpeakerModelError: Error {
  case unavailableOffline
}

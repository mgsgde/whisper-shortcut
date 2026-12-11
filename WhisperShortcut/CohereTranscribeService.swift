//
//  CohereTranscribeService.swift
//  WhisperShortcut
//
//  On-device dictation through Cohere Transcribe 2 and its Nano variant (MLX, `mlx-audio-swift`).
//
//  Both checkpoints stay on the single-shot path, the same way Qwen3-ASR does: one resident
//  model, `generate` is not safe to run twice at once, and streaming would overlap calls.
//

import Foundation
import MLX
import MLXAudioCore
import MLXAudioSTT

/// Errors a Cohere transcription can fail with.
enum CohereTranscribeError: LocalizedError {
  case unsupportedMac
  case modelNotDownloaded
  case emptyAudio

  var errorDescription: String? {
    switch self {
    case .unsupportedMac:
      return String(localized: "On-device Cohere dictation needs a Mac with Apple silicon.")
    case .modelNotDownloaded:
      return String(localized: "The Cohere dictation model is not downloaded yet. Download it in Settings → Dictate.")
    case .emptyAudio:
      return String(localized: "The recording contained no audio.")
    }
  }
}

/// Owns the loaded Cohere model. One resident checkpoint at a time, same lifetime as Qwen3-ASR.
actor CohereTranscribeModelLoader {
  static let shared = CohereTranscribeModelLoader()

  private var loadedType: CohereModelType?
  private var loaded: CohereTranscribe2Model?
  private var inFlightType: CohereModelType?
  private var inFlight: Task<CohereTranscribe2Model, Error>?
  private let lifetime = ModelLifetimeGuards()

  /// Multi-gigabyte weights must not stay resident between dictations. Same window as Qwen3-ASR.
  private static let idleUnloadAfter: TimeInterval = 5 * 60

  /// Loads (or returns) the checkpoint for `type`. Switching between the 2B model and Nano
  /// unloads the other one: one MLX model is resident.
  func model(_ type: CohereModelType) async throws -> CohereTranscribe2Model {
    if let loaded, loadedType == type {
      scheduleIdleUnload()
      return loaded
    }
    if let inFlight, inFlightType == type { return try await inFlight.value }
    if let inFlight {
      _ = try? await inFlight.value
    }

    let task = Task<CohereTranscribe2Model, Error> {
      guard type.isOfferable else { throw CohereTranscribeError.unsupportedMac }
      guard let local = CohereModelManager.shared.resolveModelPath(for: type) else {
        throw CohereTranscribeError.modelNotDownloaded
      }
      DebugLogger.log("COHERE-TRANSCRIBE: loading \(type.rawValue) from \(local.path)")
      let start = Date()
      // `fromPretrained` takes a repo id and would download into the shared HuggingFace cache;
      // the app's own folder is already there, so load it directly.
      let model = try await CohereTranscribe2Model.fromModelDirectory(local)
      DebugLogger.log(
        "COHERE-TRANSCRIBE: loaded \(type.rawValue) in "
          + "\(String(format: "%.1f", Date().timeIntervalSince(start)))s")
      // The first generate compiles MLX/Metal kernels once. Pay that on 1 s of silence
      // so the first dictation is not the one that waits. A failure here still returns the model.
      let warmUpStart = Date()
      do {
        _ = try model.generate(
          audio: MLXArray.zeros([16_000]),
          generationParameters: STTGenerateParameters(maxTokens: 8, temperature: 0, language: "de"),
          options: CohereTranscribe2Options(transcriptMode: .clean, wordTimestamps: false))
        DebugLogger.log(
          "COHERE-TRANSCRIBE: warm-up \(type.rawValue) in "
            + "\(String(format: "%.1f", Date().timeIntervalSince(warmUpStart)))s")
      } catch {
        DebugLogger.log("COHERE-TRANSCRIBE: warm-up failed: \(error.logDescription)")
      }
      return model
    }
    inFlight = task
    inFlightType = type
    defer {
      if inFlightType == type {
        inFlight = nil
        inFlightType = nil
      }
    }
    let model = try await task.value
    loaded = model
    loadedType = type
    startLifetimeGuardsIfNeeded()
    scheduleIdleUnload()
    return model
  }

  /// Loads (or reuses) the model and runs `generate` on this actor. `generate` is not safe to
  /// call twice at once on the one MLX model.
  func generate(audioURL: URL, type: CohereModelType, language: String) async throws -> String {
    let model = try await model(type)
    let (sampleRate, audio) = try loadAudioArray(from: audioURL, sampleRate: 16_000)
    guard audio.size > 0 else { throw CohereTranscribeError.emptyAudio }

    let seconds = Double(audio.size) / Double(max(sampleRate, 1))
    // The library cuts audio into pieces of at most 35 s and applies `maxTokens` to each
    // piece. The cap is a per-piece safety margin, not something long audio needs in order to finish.
    let maxTokens = max(1024, Int((seconds * 12).rounded(.up)))
    let parameters = STTGenerateParameters(maxTokens: maxTokens, temperature: 0, language: language)
    let options = CohereTranscribe2Options(transcriptMode: .clean, wordTimestamps: false)

    let start = Date()
    let output = try model.generate(audio: audio, generationParameters: parameters, options: options)
    DebugLogger.log(
      "COHERE-TRANSCRIBE: \(type.rawValue) transcribed \(String(format: "%.1f", seconds))s "
        + "in \(String(format: "%.1f", Date().timeIntervalSince(start)))s → \(output.text.count) chars, "
        + "maxTokens=\(maxTokens) language=\(language)")
    return output.text
  }

  /// Drops `type` when it is the resident checkpoint. A delete of the other checkpoint is a no-op.
  func unload(_ type: CohereModelType) {
    guard loadedType == type else { return }
    loaded = nil
    loadedType = nil
    lifetime.cancelIdleUnload()
  }

  private func startLifetimeGuardsIfNeeded() {
    lifetime.installMemoryPressureHandler {
      Task { await self.unloadLoaded(reason: "memory pressure") }
    }
  }

  private func scheduleIdleUnload() {
    lifetime.scheduleIdleUnload(after: Self.idleUnloadAfter) {
      await self.unloadLoaded(reason: "idle")
    }
  }

  private func unloadLoaded(reason: String) {
    guard loaded != nil else { return }
    DebugLogger.log("COHERE-TRANSCRIBE: unloading \(loadedType?.rawValue ?? "model") (\(reason))")
    loaded = nil
    loadedType = nil
    lifetime.cancelIdleUnload()
  }
}

/// Transcribes a recording with Cohere Transcribe 2 or Nano.
struct CohereTranscribeService {
  static let shared = CohereTranscribeService()

  /// Transcribes `audioURL`. `language` is a Cohere code (`de`, `en`, …) or `"auto"`.
  ///
  /// The model wants a mono float waveform at 16 kHz. `loadAudioArray` decodes and resamples,
  /// and mixes stereo down to mono, so a user-supplied file need not already match.
  func transcribe(audioURL: URL, type: CohereModelType, language: String) async throws -> String {
    try await CohereTranscribeModelLoader.shared.generate(
      audioURL: audioURL, type: type, language: language)
  }
}

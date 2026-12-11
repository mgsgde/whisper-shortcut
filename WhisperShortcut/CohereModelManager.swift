//
//  CohereModelManager.swift
//  WhisperShortcut
//
//  Download and availability for the on-device Cohere Transcribe 2 checkpoints
//  (the 2B model and Nano), loaded through `mlx-audio-swift`.
//
//  Same store shape as `Qwen3ModelManager`: its own folder, the shared download row,
//  and a RAM gate so a Mac that cannot run the weights never starts the download.
//

import Combine
import Foundation
import Hub

/// The on-device Cohere Transcribe 2 checkpoints. Raw values match `TranscriptionModel`.
enum CohereModelType: String, CaseIterable, DownloadableModel {
  case transcribe2 = "cohere-transcribe-2"
  case nano = "cohere-transcribe-2-nano"

  var displayName: String {
    switch self {
    case .transcribe2: return "Cohere Transcribe 2"
    case .nano: return "Cohere Transcribe 2 Nano"
    }
  }

  /// Hugging Face repo id. One constant per model, used by both the downloader and the loader.
  var huggingFaceID: String {
    switch self {
    case .transcribe2: return "nativ-community/cohere-transcribe-2.0-8bit"
    case .nano: return "nativ-community/cohere-transcribe-2.0-nano-8bit"
    }
  }

  /// 8-bit weights: the 2B checkpoint is about 2.6 GB; Nano (450M) is about 0.5 GB.
  var estimatedSizeMB: Int {
    switch self {
    case .transcribe2: return 2570
    case .nano: return 500
    }
  }

  var estimatedSizeLabel: String {
    String(format: "~%.1f GB", Double(estimatedSizeMB) / 1000)
  }

  /// Physical RAM (GiB) a Mac needs before this entry is offered. Both 8-bit checkpoints
  /// fit on 16 GB; this is not Qwen3-ASR's 32 GB gate.
  var minimumPhysicalMemoryGB: Int { 16 }

  /// MLX needs Apple silicon. Intel Macs keep the cloud and own-server paths.
  static var isSupportedOnThisMac: Bool {
    #if arch(arm64)
    return true
    #else
    return false
    #endif
  }

  /// Whether Settings and the pickers may offer this entry on this Mac: Apple Silicon plus the
  /// RAM floor. A 16 GB Mac reports exactly 16 << 30 bytes, hence `>=`.
  var isOfferable: Bool {
    Self.isSupportedOnThisMac
      && ProcessInfo.processInfo.physicalMemory >= UInt64(minimumPhysicalMemoryGB) << 30
  }
}

/// Errors the Cohere model store can refuse with before any download starts.
enum CohereModelError: LocalizedError {
  case unsupportedMac(CohereModelType)

  var errorDescription: String? {
    switch self {
    case .unsupportedMac(let model):
      return String(
        localized: "\(model.displayName) needs a Mac with Apple silicon and at least \(model.minimumPhysicalMemoryGB) GB of memory.")
    }
  }
}

/// Download bookkeeping for the Cohere Transcribe checkpoints. Same shape as `Qwen3ModelManager`.
final class CohereModelManager: ModelStore<CohereModelType> {
  static let shared = CohereModelManager()

  private init() {
    super.init(logPrefix: "COHERE-MODEL-MANAGER")
  }

  /// Refuses the whole download-and-load path on a Mac the model cannot run on. The pickers and
  /// Settings rows already hide these entries (`CohereModelType.isOfferable`), but a selection can
  /// also arrive from a restored preference or a synced defaults file.
  override func ensureReady(
    _ model: CohereModelType, onProgress: ((String) -> Void)? = nil
  ) async throws {
    guard model.isOfferable else { throw CohereModelError.unsupportedMac(model) }
    try await super.ensureReady(model, onProgress: onProgress)
  }

  // MARK: - Paths

  /// Its own root, not `Qwen3Models`: the two families are unrelated downloads.
  override nonisolated var rootDirectory: URL {
    AppSupportPaths.whisperShortcutApplicationSupportURL()
      .appendingPathComponent("CohereModels")
      .appendingPathComponent("hub")
  }

  /// The checkpoint ships `config.json`. The shard-index rule is the shared one: a cancelled
  /// sharded download is not installed.
  nonisolated var layout: HubSnapshotLayout {
    HubSnapshotLayout(root: rootDirectory, requiredFiles: ["config.json"])
  }

  override nonisolated func resolveModelPath(for type: CohereModelType) -> URL? {
    layout.localDirectory(for: type.huggingFaceID)
  }

  override nonisolated func importDestination(for type: CohereModelType) -> URL {
    layout.importDestination(for: type.huggingFaceID)
  }

  override nonisolated func deletionTarget(for modelPath: URL) -> URL {
    layout.deletionTarget(for: modelPath)
  }

  // MARK: - Load

  override func load(_ type: CohereModelType) async throws {
    _ = try await CohereTranscribeModelLoader.shared.model(type)
  }

  override func unload(_ type: CohereModelType) async {
    await CohereTranscribeModelLoader.shared.unload(type)
  }

  // MARK: - Download

  override func fetch(
    _ type: CohereModelType, onProgress: @escaping (Double) -> Void
  ) async throws {
    let downloader = TransformersHubDownloader(api: HubApi(downloadBase: rootDirectory, cache: nil))
    let filePatterns = ["*.safetensors", "*.json", "*.txt", "*.jinja", "*.model"]
    _ = try await downloader.download(
      id: type.huggingFaceID,
      revision: nil,
      matching: filePatterns,
      useLatest: false
    ) { progress in onProgress(progress.fractionCompleted) }
  }
}

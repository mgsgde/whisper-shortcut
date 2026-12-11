//
//  LocalLLMModelManager.swift
//  WhisperShortcut
//
//  Catalogue, download, and load path for in-process MLX chat models.
//  Mirrors OfflineModelType / ModelManager for Dictate Prompt and Chat.
//

import Combine
import Foundation
import Hub
import MLX
import MLXLLM
import MLXLMCommon

// MARK: - Model catalogue

enum LocalLLMModelType: String, CaseIterable, DownloadableModel {
  case qwen34BInstruct2507 = "qwen3-4b-instruct-2507"
  case qwen359B = "qwen3.5-9b"
  case gemma426BA4B = "gemma-4-26b-a4b"
  // Qwen3 8B was removed 2026-09-30: on the offline Dictate Prompt benchmark it scored 30/36 rule
  // checks vs 34/36 for 4B Instruct, appended instead of editing on every round of
  // `edit-not-append`, and ran at twice the latency (plans/model-audits/2026-09-30-offline-prompt.md).
  // Persisted selections forward via `PromptModel.migrateLegacyPromptRawValue`; its weights are
  // removed by `MLXModelPaths.removeRetiredWeights`.

  var displayName: String {
    switch self {
    case .qwen34BInstruct2507: return "Qwen3 4B Instruct"
    case .qwen359B: return "Qwen3.5 9B"
    case .gemma426BA4B: return "Gemma 4 26B A4B"
    }
  }

  /// Hugging Face repo id passed to mlx-swift-lm's loader.
  var huggingFaceID: String {
    switch self {
    case .qwen34BInstruct2507: return "mlx-community/Qwen3-4B-Instruct-2507-4bit"
    case .qwen359B: return "mlx-community/Qwen3.5-9B-MLX-4bit"
    case .gemma426BA4B: return "mlx-community/gemma-4-26B-A4B-it-qat-4bit"
    }
  }

  var estimatedSizeMB: Int {
    switch self {
    case .qwen34BInstruct2507: return 2300
    case .qwen359B: return 5600
    case .gemma426BA4B: return 15600
    }
  }

  /// Derived, not a second list: two hand-maintained copies of one number drift.
  var estimatedSizeLabel: String {
    String(format: "~%.1f GB", Double(estimatedSizeMB) / 1000)
  }

  var isRecommended: Bool {
    self == .qwen34BInstruct2507
  }

  static var defaultModel: LocalLLMModelType { .qwen34BInstruct2507 }

  /// MLX is Apple Silicon only. Intel Macs keep the HTTP local-server path.
  static var isSupportedOnThisMac: Bool {
    #if arch(arm64)
    return true
    #else
    return false
    #endif
  }

  /// Every catalogue entry can power Dictate Prompt, but only the 4B is recommended for it.
  ///
  /// The larger entries used to be hidden from the Dictate Prompt picker. That took a choice away
  /// from users who already have the weights on disk and would rather spend latency than download
  /// another model. They are offered now, without the star, and their description says why:
  /// on the 2026-09-30 offline Dictate Prompt benchmark Qwen3.5 9B scored 28/36 rule checks vs
  /// 34/36 for the 4B, formalised casual text and translated EN→DE
  /// (plans/model-audits/2026-09-30-offline-prompt.md). Gemma 4 26B A4B has no Dictate Prompt
  /// measurement at all — it is offered on the strength of being a 26B MoE, not on evidence.
  /// For Chat Q&A the larger models win (plans/model-audits/2026-10-18-offline-chat-larger-model.md).
  ///
  /// `byPreference` still lists only the 4B: Offline Mode's automatic choice must not silently
  /// become the slower, weaker model.
  var supportsDictatePrompt: Bool {
    switch self {
    case .qwen34BInstruct2507, .qwen359B, .gemma426BA4B: return true
    }
  }

  /// Physical RAM (GiB) a Mac needs before this entry is offered.
  var minimumPhysicalMemoryGB: Int {
    switch self {
    case .qwen34BInstruct2507: return 0
    case .qwen359B: return 16
    case .gemma426BA4B: return 32
    }
  }

  /// Whether Settings / pickers may offer this catalogue entry on this Mac: Apple Silicon plus the
  /// per-model RAM floor. A 16 GB Mac reports exactly 16 << 30 bytes, hence `>=`.
  var isOfferable: Bool {
    Self.isSupportedOnThisMac
      && ProcessInfo.processInfo.physicalMemory >= UInt64(minimumPhysicalMemoryGB) << 30
  }

  /// Preference order for Offline Mode: larger models last so a downloaded smaller model wins
  /// when both exist, and the recommended default is chosen when none are on disk yet.
  static var byPreference: [LocalLLMModelType] {
    // Chat-only entries (see `supportsDictatePrompt`) are deliberately absent: this is the Dictate Prompt fallback.
    [.qwen34BInstruct2507].filter(\.isOfferable)
  }

  static var offerable: [LocalLLMModelType] { allCases.filter(\.isOfferable) }

  var promptModel: PromptModel {
    PromptModel.forLocalLLMModel(self)
  }
}

// MARK: - Paths

/// The order in which a Hub repo's snapshot hashes are tried, shared by the importer and the
/// loader so both pick the same snapshot: the one `refs/main` names first (Hub keeps it pointed at
/// the default revision), then every other snapshot, newest-modified first. Raw directory listing
/// order could land on an older, stale snapshot when a repo has more than one.
enum HubSnapshotOrder {
  /// `repoFolder` contains `snapshots/` and possibly `refs/main`.
  static func preferred(in repoFolder: URL, among hashes: [String]) -> [String] {
    let pinned = (try? String(contentsOf: repoFolder.appendingPathComponent("refs/main"), encoding: .utf8))?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let snapshots = repoFolder.appendingPathComponent("snapshots")
    let rest = hashes.filter { $0 != pinned }.sorted { a, b in
      modificationDate(of: snapshots.appendingPathComponent(a))
        > modificationDate(of: snapshots.appendingPathComponent(b))
    }
    guard let pinned, hashes.contains(pinned) else { return rest }
    return [pinned] + rest
  }

  static func modificationDate(of url: URL) -> Date {
    (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
      ?? .distantPast
  }
}

/// Hugging Face hub snapshot layout shared by the MLX chat models and the Qwen3 audio models.
///
/// `requiredFiles` is the only difference: MLX chat needs `tokenizer.json` (a cancelled snapshot
/// can land `config.json` and a shard without it), Qwen3 audio does not. The shard-index rule is
/// the same for both — a download cancelled between shards used to count as installed, and MLX
/// then trapped in `Module.update` instead of throwing.
struct HubSnapshotLayout {
  let root: URL
  let requiredFiles: [String]

  /// The complete on-disk copy of `repoID`, or nil while it is missing or half-downloaded.
  func localDirectory(for repoID: String) -> URL? {
    let models = root.appendingPathComponent("models")
    var candidates = [models.appendingPathComponent(repoID)]
    let parts = repoID.split(separator: "/").map(String.init)
    if parts.count == 2 {
      candidates.append(models.appendingPathComponent(parts[0]).appendingPathComponent(parts[1]))
    }
    for repoPath in candidates {
      if hasRequiredFiles(at: repoPath) { return repoPath }
      let snapshots = repoPath.appendingPathComponent("snapshots")
      guard let hashes = try? FileManager.default.contentsOfDirectory(atPath: snapshots.path) else {
        continue
      }
      for hash in HubSnapshotOrder.preferred(in: repoPath, among: hashes) {
        let snap = snapshots.appendingPathComponent(hash)
        if hasRequiredFiles(at: snap) { return snap }
      }
    }
    return nil
  }

  func hasRequiredFiles(at directory: URL) -> Bool {
    let fileManager = FileManager.default
    guard requiredFiles.allSatisfy({
      fileManager.fileExists(atPath: directory.appendingPathComponent($0).path)
    }) else { return false }

    // A sharded repo must have every shard its index names. A download cancelled mid-way leaves
    // one shard finished and the other as `.incomplete`; "any .safetensors" accepted that folder,
    // and MLX then trapped in `Module.update(modules:)` on the missing weights instead of
    // throwing (2026-10-18, Qwen3.5 9B: shard 2 of 2 on disk, shard 1 at 3.7 of ~5 GB).
    let index = directory.appendingPathComponent("model.safetensors.index.json")
    if let data = try? Data(contentsOf: index) {
      guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let weightMap = json["weight_map"] as? [String: String],
        !weightMap.isEmpty
      else { return false }
      return Set(weightMap.values).allSatisfy {
        fileManager.fileExists(atPath: directory.appendingPathComponent($0).path)
      }
    }

    guard let contents = try? fileManager.contentsOfDirectory(atPath: directory.path) else {
      return false
    }
    return contents.contains { $0.hasSuffix(".safetensors") }
  }

  /// `models/<repoID>`, the folder a download writes. A finished snapshot may also sit at
  /// `snapshots/<hash>` under that folder; `localDirectory` accepts both, an import writes here.
  func importDestination(for repoID: String) -> URL {
    Self.importDestination(for: repoID, under: root)
  }

  /// Same path under an explicit root, so discovery can aim at a temp folder in tests.
  static func importDestination(for repoID: String, under root: URL) -> URL {
    root.appendingPathComponent("models").appendingPathComponent(repoID)
  }

  /// Delete the repo, not just the snapshot folder — otherwise the blobs stay on disk while
  /// Settings reports the space as reclaimed.
  func deletionTarget(for modelPath: URL) -> URL {
    modelPath.deletingLastPathComponent().lastPathComponent == "snapshots"
      ? modelPath.deletingLastPathComponent().deletingLastPathComponent()
      : modelPath
  }
}

/// Where MLX weights live on disk.
///
/// Free-standing on purpose: the `@MainActor` manager and the `MLXModelLoader` actor both need it,
/// and reaching across that boundary for a path forced a `fileprivate` accessor whose only job was
/// to smuggle a URL out of one isolation domain into the other.
enum MLXModelPaths {
  /// Hub cache root — same layout swift-transformers uses for snapshots.
  static var hubDirectory: URL {
    AppSupportPaths.whisperShortcutApplicationSupportURL()
      .appendingPathComponent("MLXModels")
      .appendingPathComponent("hub")
  }

  /// `tokenizer.json` is required because Hub snapshot can finish `config.json` + the
  /// `.safetensors` shard and still be cancelled before the tokenizer lands. Treating that
  /// half-repo as "available" made Delete appear and the first load fail.
  static var layout: HubSnapshotLayout {
    HubSnapshotLayout(root: hubDirectory, requiredFiles: ["config.json", "tokenizer.json"])
  }

  /// The complete on-disk copy of `type`, or nil while it is missing or half-downloaded.
  static func localDirectory(for type: LocalLLMModelType) -> URL? {
    layout.localDirectory(for: type.huggingFaceID)
  }

  /// Weights of catalogue entries that were removed. Nothing in Settings can reach them any more,
  /// so without this a user who had downloaded one keeps gigabytes they cannot see or delete.
  private static let retiredHuggingFaceIDs = ["mlx-community/Qwen3-8B-4bit"]

  /// Deletes the weights of removed catalogue entries. Cheap when there is nothing to do (one
  /// `fileExists` per entry), so it runs on every launch.
  static func removeRetiredWeights() {
    let models = hubDirectory.appendingPathComponent("models")
    for id in retiredHuggingFaceIDs {
      let dir = models.appendingPathComponent(id)
      guard FileManager.default.fileExists(atPath: dir.path) else { continue }
      do {
        try FileManager.default.removeItem(at: dir)
        DebugLogger.log("MLX: removed weights of retired model \(id)")
      } catch {
        DebugLogger.logWarning("MLX: could not remove retired model \(id): \(error.logDescription)")
      }
    }
  }

  static func hasRequiredFiles(at directory: URL) -> Bool {
    layout.hasRequiredFiles(at: directory)
  }
}

// MARK: - Manager

/// MLX weights: Hub snapshots under `Application Support/MLXModels/hub`, loaded in-process by
/// `MLXModelLoader`. Downloads, cancellation, readiness and deletion are `ModelStore`.
final class LocalLLMModelManager: ModelStore<LocalLLMModelType> {
  static let shared = LocalLLMModelManager()

  private let loader = MLXModelLoader()
  private init() {
    super.init(logPrefix: "LOCAL-LLM-MANAGER")
  }

  // MARK: - Paths

  override nonisolated var rootDirectory: URL { MLXModelPaths.hubDirectory }

  override nonisolated func resolveModelPath(for type: LocalLLMModelType) -> URL? {
    MLXModelPaths.localDirectory(for: type)
  }

  override nonisolated func importDestination(for type: LocalLLMModelType) -> URL {
    MLXModelPaths.layout.importDestination(for: type.huggingFaceID)
  }

  /// Delete the repo, not just the snapshot. `resolveModelPath` may land on
  /// `…/<repo>/snapshots/<hash>`, and removing only that leaves the rest of the repo directory —
  /// gigabytes that Settings then reports as reclaimed while the disk says otherwise.
  override nonisolated func deletionTarget(for modelPath: URL) -> URL {
    MLXModelPaths.layout.deletionTarget(for: modelPath)
  }

  // MARK: - Load

  override func load(_ type: LocalLLMModelType) async throws {
    _ = try await container(for: type)
  }

  override func unload(_ type: LocalLLMModelType) async {
    await loader.unloadIfLoaded(type)
  }

  // MARK: - Download

  override func fetch(_ type: LocalLLMModelType, onProgress: @escaping (Double) -> Void) async throws {
    let downloader = TransformersHubDownloader(api: HubApi(downloadBase: rootDirectory, cache: nil))
    // Files only. Instantiating weights is `MLXModelLoader.container` so RAM is paid once.
    let filePatterns = ["*.safetensors", "*.json", "*.jinja"]
    _ = try await downloader.download(
      id: type.huggingFaceID,
      revision: nil,
      matching: filePatterns,
      useLatest: false
    ) { progress in onProgress(progress.fractionCompleted) }
  }
}

// MARK: - In-process loader

struct MLXUnsupportedMacError: LocalizedError {
  var errorDescription: String? {
    String(localized: "Offline models need a Mac with Apple silicon. On this Mac, use a cloud model or a Local Server (Ollama / LM Studio).")
  }
}

/// Owns the loaded MLX model container. Join-in-flight per model type.
actor MLXModelLoader {
  private var loadedType: LocalLLMModelType?
  private var loaded: ModelContainer?
  private var inFlight: [LocalLLMModelType: Task<ModelContainer, Error>] = [:]
  private let lifetime = ModelLifetimeGuards()

  /// Prefill regresses several-fold under memory pressure when the GPU cache is unbounded
  /// (`LocalLLMBenchmarkTests`, 2026-09-02, the last open item in `plans/active/local-llm-mlx.md`).
  /// 256 MB is a conservative cap so Whisper Turbo and MLX can coexist. `GPU.set(cacheLimit:)`
  /// is the mlx-swift-lm call; it forwards to `Memory.cacheLimit`.
  private static let gpuCacheLimitBytes = 256 * 1024 * 1024
  /// Matches typical Ollama `keep_alive` so a menu-bar app does not hold ~2 GB forever.
  private static let idleUnloadAfter: TimeInterval = 5 * 60

  private var gpuConfigured = false

  /// No MLX call in `init`: `LocalLLMModelManager.shared` builds this loader as soon as any
  /// Settings model picker appears, and on an Intel Mac `GPU.set(cacheLimit:)` brings up the
  /// Metal device MLX cannot run on and aborts the app (customer report 2026-10-17, v8.40:
  /// Settings → Smart Improvement quit the app on an Intel MacBook Pro).
  private func configureGPUIfNeeded() {
    guard !gpuConfigured else { return }
    gpuConfigured = true
    MLX.GPU.set(cacheLimit: Self.gpuCacheLimitBytes)
    DebugLogger.log("MLX: GPU cacheLimit=\(Self.gpuCacheLimitBytes) bytes")
  }

  func isLoaded(_ type: LocalLLMModelType) -> Bool {
    loadedType == type && loaded != nil
  }

  func container(for type: LocalLLMModelType) async throws -> ModelContainer {
    guard LocalLLMModelType.isSupportedOnThisMac else { throw MLXUnsupportedMacError() }
    configureGPUIfNeeded()
    startLifetimeGuardsIfNeeded()
    if loadedType == type, let loaded {
      scheduleIdleUnload()
      return loaded
    }

    if let existing = inFlight[type] {
      return try await existing.value
    }

    let task = Task {
      // `ModelStore.fetch` is the only downloader (disk check, progress, cancel).
      guard let directory = MLXModelPaths.localDirectory(for: type) else {
        DebugLogger.logWarning("MLX: \(type.huggingFaceID) is not on disk, refusing to download in the loader")
        throw ModelStoreError.fileError("\(type.displayName) is not downloaded")
      }
      // Load the folder. The Hub downloader asks huggingface.co for the repo's
      // file list on every load, even with the model complete and Offline Mode on — seen as a
      // 2.9 MB exchange at each launch in the 2026-09-29 offline capture.
      DebugLogger.log("MLX: loading \(type.huggingFaceID) from disk")
      let context: ModelContext
      do {
        context = try await loadModel(from: directory, using: TransformersTokenizerLoader())
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        // Corrupt weights, memory pressure: typed so the recording is kept and Retry offered.
        DebugLogger.logError("MLX: load of \(type.huggingFaceID) failed: \(error.logDescription)")
        throw TranscriptionError.localModelFailed(String(localized: "Failed to load \(type.displayName): \(error.localizedDescription). The model may be incomplete or corrupted. Please try downloading it again in Settings."))
      }
      DebugLogger.log("MLX: ready \(type.huggingFaceID)")
      return ModelContainer(context: context)
    }

    inFlight[type] = task
    do {
      let value = try await task.value
      loaded = value
      loadedType = type
      inFlight[type] = nil
      scheduleIdleUnload()
      return value
    } catch {
      inFlight[type] = nil
      throw error
    }
  }

  func unloadIfLoaded(_ type: LocalLLMModelType) {
    guard loadedType == type else { return }
    unloadLoaded(reason: "delete")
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
    guard loadedType != nil else { return }
    DebugLogger.log("MLX: unloading \(loadedType?.huggingFaceID ?? "model") (\(reason))")
    loaded = nil
    loadedType = nil
    lifetime.cancelIdleUnload()
    Task { await MLXPromptCache.shared.dropAll() }
  }
}

extension LocalLLMModelManager {
  /// True when this model's container is already in memory, so a caller can report `loadMs` 0
  /// instead of the few milliseconds a cache hit takes.
  func isContainerLoaded(_ type: LocalLLMModelType) async -> Bool {
    await loader.isLoaded(type)
  }

  /// The one in-process container. Chat and Dictate Prompt both go through here
  /// so Qwen 4B is never instantiated twice.
  func container(for type: LocalLLMModelType) async throws -> ModelContainer {
    try await loader.container(for: type)
  }
}

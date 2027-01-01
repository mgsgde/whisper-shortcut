import Foundation

/// Slice 2 of plans/active/streaming-dictate.md: transcribes dictate chunks while the
/// user is still speaking, so pressing Stop only leaves the tail chunk to process.
///
/// One session is created per Dictate recording when the selected transcription model is
/// a cloud STT provider — Gemini, OpenAI, or xAI — or a downloaded on-device WhisperKit
/// model (`makeIfEligible`). Parakeet, Qwen3-ASR and Cohere Transcribe stay on the single-shot
/// path. It consumes
/// `ChunkedDictateRecorder`'s chunk callbacks and transcribes each rotated-out chunk
/// immediately through the regular `SpeechService.transcribe` pipeline, which routes per
/// provider and brings FLAC transcoding (Gemini), retries, and SPEED logging for free.
/// `finalTranscript()` joins the per-chunk transcripts in order.
///
/// Streaming is an optimization, never a correctness dependency: if anything goes wrong —
/// a chunk fails, the session is cancelled, a chunk is missing — `finalTranscript()`
/// returns nil and the caller falls back to single-shot transcription of the merged WAV.
///
/// Threading: `addChunk`/`addFinalChunk`/`cancel` are called on the main thread (recorder
/// callbacks and MenuBarController paths); `finalTranscript()` runs on a background task
/// strictly after all adds (the recorder fires `onFinalChunk` before the delegate
/// delivery that spawns it). `chunkTasks` is never mutated after that point — `cancel()`
/// only cancels the tasks — and the cancel flag is lock-protected.
final class DictateStreamingSession {
  private let speechService: SpeechService
  /// Transcription task per chunk index. Silent chunks get a pre-completed empty task.
  private var chunkTasks: [Int: Task<String, Error>] = [:]
  private var finalChunkIndex: Int?
  private let cancelLock = NSLock()
  private var _isCancelled = false
  private var isCancelled: Bool {
    cancelLock.lock()
    defer { cancelLock.unlock() }
    return _isCancelled
  }
  /// Main thread, while the recording runs: what a piece said, "" when it held no speech.
  /// A piece that failed is not reported.
  var onChunkText: ((URL, String) -> Void)?
  private let sessionStart = CFAbsoluteTimeGetCurrent()
  /// When this recording's session was created, before the first chunk was sent.
  let startedAt = Date()
  /// Chunk indices whose transcription task has finished (either way). Guarded by `cancelLock`.
  private var finishedChunks: Set<Int> = []

  /// Chunk transcriptions still in flight — reported on a cancel signal so usage-review can
  /// tell "cancelled while the last chunk was still uploading" from "cancelled after every
  /// chunk was back" (queue #8).
  var pendingChunkCount: Int {
    cancelLock.lock()
    defer { cancelLock.unlock() }
    return chunkTasks.count - finishedChunks.count
  }

  private func markFinished(_ index: Int) {
    cancelLock.lock()
    finishedChunks.insert(index)
    cancelLock.unlock()
  }

  /// True when part of a chunk failed for good and `finalTranscript()` therefore has a gap. The
  /// caller tries the whole recording again and uses the text only if that fails too.
  var hasGap: Bool {
    cancelLock.lock()
    defer { cancelLock.unlock() }
    return _hasGap
  }
  private var _hasGap = false

  init(speechService: SpeechService) {
    self.speechService = speechService
  }

  /// Creates a session when streaming can help: the chunked recorder is active and the selected
  /// Dictate model is either a cloud STT provider (Gemini, OpenAI, xAI) with a credential or an
  /// on-device Whisper whose weights are already downloaded. Self-hosted endpoints stay out —
  /// unknown latency and rate-limit semantics — and keep the single-shot path.
  ///
  /// Offline Whisper was excluded until slice 4 (2026-09-02) over "whisper.cpp concurrency during
  /// recording untested". It is not actually concurrent: `LocalSpeechService` is an actor, so chunk
  /// decodes serialise behind one another, and at the measured rtf ≈ 0.15 a chunk decodes about six
  /// times faster than it was spoken — in-flight chunks cannot pile up behind the speaker.
  /// That assumption is WhisperKit only. Qwen3-ASR and Cohere `generate` are not on that actor.
  ///
  /// The **downloaded** check is the load-bearing half of the offline gate: an in-flight chunk must
  /// never be what triggers a multi-gigabyte download, mid-recording, behind the user's back. When
  /// the model is absent this returns nil and `SpeechService` still offers the download, with
  /// progress, at dictation time — exactly as before.
  static func makeIfEligible(speechService: SpeechService) -> DictateStreamingSession? {
    guard AppConstants.useChunkedDictateRecorder else { return nil }
    let model = TranscriptionModel.loadSelected()
    guard isEligible(
      model: model,
      hasCredential: model.hasRequiredCredential,
      offlineModelDownloaded: model.isOfflineModelAvailable())
    else { return nil }
    return DictateStreamingSession(speechService: speechService)
  }

  /// The gate's whole decision, with its two pieces of global state passed in.
  ///
  /// Split out the way `OfflineMode.shouldBlock(_:offlineMode:)` is: the real inputs are the
  /// Keychain and the model folder on disk, and a test that had to plant a credential and a
  /// 1.6 GB download to assert "xAI streams, an undownloaded Whisper does not" would assert
  /// nothing useful. Pure, so every model can be checked.
  static func isEligible(
    model: TranscriptionModel, hasCredential: Bool, offlineModelDownloaded: Bool
  ) -> Bool {
    if model.isOffline {
      // Only WhisperKit streams. Parakeet does not (plans/active/parakeet-offline.md, D2): it
      // decodes a whole minute in ~0.5 s after Stop, less than Whisper's tail chunk alone, and
      // its Glossary vocabulary is more accurate on the complete recording than per chunk.
      // Qwen3-ASR and Cohere have no `OfflineModelType`. Streaming them would run `generate`
      // on one MLX model for every in-flight chunk, outside the `LocalSpeechService` actor
      // the gate assumes.
      guard model.offlineModelType?.engine == .whisperKit else { return false }
      return offlineModelDownloaded
    }
    guard model.isGemini || model.isOpenAI || model.isXAI else { return false }
    return hasCredential
  }

  /// Called from `ChunkedDictateRecorder.onChunkFinalized` while recording continues.
  func addChunk(url: URL, index: Int, isSilent: Bool) {
    cancelLock.lock()
    defer { cancelLock.unlock() }
    guard !_isCancelled, chunkTasks[index] == nil else { return }
    if isSilent {
      DebugLogger.logSpeech("STREAMING-DICTATE: Chunk \(index) is silent, skipping API call")
      chunkTasks[index] = Task { "" }
      finishedChunks.insert(index)
      return
    }
    DebugLogger.logSpeech("STREAMING-DICTATE: Transcribing chunk \(index) in flight (\(url.lastPathComponent))")
    chunkTasks[index] = Task { [weak self, speechService] in
      guard let self else { throw CancellationError() }
      defer { self.markFinished(index) }
      // reportsProgress: false — a long chunk (>45s of speech without a silence boundary)
      // gets chunk-split internally; letting that drive the global progress delegate would
      // hijack the app state machine away from `.recording` and strand the main pipeline.
      do {
        let text = try await SpeechService.$requestTraceChunkIndex.withValue(index) {
          try await NoSpeechContext.run(.streamingChunk, audioURL: url) {
            try await self.notingGap {
              try await speechService.transcribe(audioURL: url, cancellable: false, reportsProgress: false)
            }
          }
        }
        self.reportText(text, of: url)
        return text
      } catch TranscriptionError.noSpeechDetected {
        self.reportText("", of: url)
        throw TranscriptionError.noSpeechDetected
      }
    }
  }

  private func reportText(_ text: String, of url: URL) {
    DispatchQueue.main.async { [weak self] in self?.onChunkText?(url, text) }
  }

  private func notingGap(_ transcribe: () async throws -> String) async throws -> String {
    do {
      return try await PartialTranscriptionReport.requiringComplete { try await transcribe() }
    } catch ChunkedTranscriptionError.partialSuccess(let text, _) {
      noteGap()
      return text
    }
  }

  private func noteGap() {
    cancelLock.lock()
    _hasGap = true
    cancelLock.unlock()
  }

  #if DEBUG
  /// A finished recording with these chunk results, without audio or network.
  func setChunksForTesting(_ results: [Result<String, Error>]) {
    for (index, result) in results.enumerated() {
      chunkTasks[index] = Task { try await self.notingGap { try result.get() } }
    }
    finalChunkIndex = results.count - 1
  }
  #endif

  /// Called from `ChunkedDictateRecorder.onFinalChunk` at stop, before the merged WAV is
  /// delivered. Only ever fires when at least one rotation happened.
  func addFinalChunk(url: URL, index: Int, isSilent: Bool) {
    cancelLock.lock()
    let cancelled = _isCancelled
    let hasChunks = !chunkTasks.isEmpty
    cancelLock.unlock()
    guard !cancelled, hasChunks else { return }
    cancelLock.lock()
    finalChunkIndex = index
    cancelLock.unlock()
    addChunk(url: url, index: index, isSilent: isSilent)
  }

  /// Cancels all in-flight chunk transcriptions (recording discarded, processing
  /// cancelled, or the recording failed). The session delivers nothing afterwards.
  /// `chunkTasks` is deliberately left intact — `finalTranscript()` may be iterating it
  /// concurrently; the cancelled tasks throw and the cancel flag turns that into
  /// CancellationError.
  func cancel() {
    cancelLock.lock()
    let alreadyCancelled = _isCancelled
    _isCancelled = true
    let tasks = Array(chunkTasks.values)
    cancelLock.unlock()
    guard !alreadyCancelled else { return }
    for task in tasks { task.cancel() }
    DebugLogger.logSpeech("STREAMING-DICTATE: Session cancelled")
  }

  /// Awaits all chunk transcripts and joins them in recording order. Returns nil whenever
  /// the single-shot fallback should run instead: no rotation happened, a chunk is
  /// missing, every chunk was silent, or a chunk failed with a real error. Throws
  /// CancellationError when the session was cancelled — the caller must NOT fall back
  /// then (the user asked for no result at all).
  func finalTranscript() async throws -> String? {
    cancelLock.lock()
    let finalIndex = finalChunkIndex
    let snapshot = chunkTasks
    cancelLock.unlock()
    guard let finalIndex else { return nil }
    if isCancelled { throw CancellationError() }

    var parts: [String] = []
    for index in 0...finalIndex {
      guard let task = snapshot[index] else {
        DebugLogger.logWarning("STREAMING-DICTATE: Chunk \(index) missing, falling back to single-shot")
        return nil
      }
      do {
        parts.append(try await task.value)
      } catch TranscriptionError.noSpeechDetected {
        DebugLogger.logSpeech("STREAMING-DICTATE: Chunk \(index) contained no speech, skipping")
        // Keeps its place: the join has to know that the chunk before it ended at a cut.
        parts.append("")
      } catch {
        if isCancelled || error is CancellationError {
          throw CancellationError()
        }
        // `String(describing:)` rather than `localizedDescription`: TranscriptionError carries the
        // useful detail in its associated values (`fileError`'s message, `serverError`'s status),
        // and `localizedDescription` renders all of it as "The operation couldn't be completed."
        // A fallback that cannot say why it fell back is the one log line nobody can act on.
        DebugLogger.logWarning(
          "STREAMING-DICTATE: Chunk \(index) failed (\(String(describing: error))), falling back to single-shot")
        return nil
      }
      if isCancelled { throw CancellationError() }
    }

    let transcript = Self.joinChunkTranscripts(parts)
    guard !transcript.isEmpty else {
      DebugLogger.logSpeech("STREAMING-DICTATE: All chunks empty, deferring to single-shot path")
      return nil
    }

    let elapsed = CFAbsoluteTimeGetCurrent() - sessionStart
    DebugLogger.logSpeech(
      "SPEED: STREAMING-DICTATE: Assembled \(finalIndex + 1)-chunk transcript (\(transcript.count) chars, session \(String(format: "%.1f", elapsed))s)")
    return transcript
  }

  /// Joins chunk transcripts in order, without the ellipsis a model writes where its audio was
  /// cut. GPT Transcribe marks a chunk that stops mid-sentence with a detached " …" (or " ..."),
  /// which then sat in the middle of the pasted sentence.
  ///
  /// `chunks` holds every chunk, a silent one as "". A seam is any place where the recorder cut,
  /// also next to a silent chunk: a chunk followed by silence was still transcribed from audio
  /// that ended at our cut. Only the start of the first and the end of the last chunk are the
  /// speaker's own, so an ellipsis there stays.
  ///
  /// Only a **detached** ellipsis goes: one attached to its word ("und dann…") is how a dictated
  /// "drei Pünktchen" is written. Two dots are not an ellipsis ("cd ..").
  ///
  /// Scans characters instead of using a regex: a repeated alternation over dots backtracks
  /// exponentially on a long run of them. This is linear.
  static func joinChunkTranscripts(_ chunks: [String]) -> String {
    chunks.enumerated().map { position, chunk in
      var text = chunk.trimmingCharacters(in: .whitespacesAndNewlines)[...]
      if position > 0 { text = droppingLeadingEllipses(text) }
      if position < chunks.count - 1 { text = droppingTrailingEllipses(text) }
      return text
    }
    .filter { !$0.isEmpty }
    .joined(separator: " ")
  }

  /// "…" or at least three dots, and nothing else.
  private static func isEllipsis(_ word: Substring) -> Bool {
    word.allSatisfy { $0 == "." || $0 == "…" } && (word.contains("…") || word.count >= 3)
  }

  private static func droppingLeadingEllipses(_ text: Substring) -> Substring {
    var rest = text
    while true {
      let end = rest.firstIndex(where: \.isWhitespace) ?? rest.endIndex
      guard isEllipsis(rest[..<end]) else { return rest }
      rest = rest[end...].drop(while: \.isWhitespace)
    }
  }

  private static func droppingTrailingEllipses(_ text: Substring) -> Substring {
    var rest = text
    while true {
      let start = rest.lastIndex(where: \.isWhitespace).map(rest.index(after:)) ?? rest.startIndex
      guard isEllipsis(rest[start...]) else { return rest }
      rest = rest[..<start]
      while rest.last?.isWhitespace == true { rest.removeLast() }
    }
  }
}

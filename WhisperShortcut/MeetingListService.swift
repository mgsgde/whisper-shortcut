import Foundation

/// Metadata for a saved meeting transcript file.
struct MeetingFileInfo: Identifiable, Hashable {
  let url: URL
  let date: Date
  let displayLabel: String
  /// Stable identifier derived from filename (e.g. "Meeting-2025-03-04-143000"), used as session store scope.
  let meetingId: String

  var id: String { meetingId }
}

/// Scans the Meetings/ folder for transcript files, parses them into chunks, and caches results.
final class MeetingListService: ObservableObject {
  static let shared = MeetingListService()

  @Published private(set) var meetings: [MeetingFileInfo] = []

  private var chunkCache: [URL: [LiveMeetingChunk]] = [:]

  private static let filenameRegex = try! NSRegularExpression(
    pattern: #"^Meeting-(\d{4})-(\d{2})-(\d{2})-(\d{2})(\d{2})(\d{2})(?:-(.+))?\.txt$"#)

  private static let displayDateFormatter: DateFormatter = {
    let f = DateFormatter()
    f.setLocalizedDateFormatFromTemplate("EEEE d MMM yyyy HH:mm")
    return f
  }()

  /// Parses `Meeting-YYYY-MM-DD-HHMMSS` stems. Pinned to `en_US_POSIX` and the Gregorian calendar
  /// for the same reason `LiveMeetingTranscriptStore.generateStem()` is: the stem is written with
  /// those, so it must be read with those. A formatter that inherits the user's calendar would read
  /// "2026" as a Buddhist or Japanese era year and date the meeting centuries off.
  private static let timestampFilenameFormatter: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.calendar = Calendar(identifier: .gregorian)
    f.dateFormat = "yyyy-MM-dd-HHmmss"
    return f
  }()

  private init() {}

  /// Parses the meeting date from a session's `meetingStem` / `meetingId`
  /// (e.g. "Meeting-2025-03-04-143000"). Returns nil if the stem isn't in the expected format.
  static func date(fromStem stem: String) -> Date? {
    guard stem.hasPrefix("Meeting-") else { return nil }
    let timestamp = String(stem.dropFirst("Meeting-".count))
    return timestampFilenameFormatter.date(from: timestamp)
  }

  /// Hard cap on transcript characters sent to the summary model. The full transcript is still
  /// scrollable in the UI; this just bounds the LLM request size.
  static let meetingContextMaxChars = 60_000

  // MARK: - List

  /// Scans the Meetings/ directory and updates the published `meetings` list.
  func refresh() {
    let dir = AppSupportPaths.whisperShortcutApplicationSupportURL()
      .appendingPathComponent(AppConstants.liveMeetingTranscriptDirectory)

    guard FileManager.default.fileExists(atPath: dir.path) else {
      meetings = []
      return
    }

    let files: [URL]
    do {
      files = try FileManager.default.contentsOfDirectory(
        at: dir, includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles)
    } catch {
      DebugLogger.logError("MEETING-LIBRARY: Failed to read meetings directory: \(error.logDescription)")
      meetings = []
      return
    }

    Self.removeOrphanSpeakerSidecars(in: files)

    var result: [MeetingFileInfo] = []
    for fileURL in files {
      guard let info = Self.parseMeetingFilename(fileURL) else { continue }
      result.append(info)
    }

    result.sort { $0.date > $1.date }
    meetings = result
  }

  /// `Meeting-<stem>.speakers.json` left behind after the transcript was deleted.
  private static func removeOrphanSpeakerSidecars(in files: [URL]) {
    let suffix = ".speakers.json"
    for fileURL in files {
      let name = fileURL.lastPathComponent
      guard name.hasSuffix(suffix) else { continue }
      let stem = String(name.dropLast(suffix.count))
      guard !stem.isEmpty else { continue }
      let transcript = fileURL.deletingLastPathComponent().appendingPathComponent("\(stem).txt")
      guard !FileManager.default.fileExists(atPath: transcript.path) else { continue }
      do {
        try FileManager.default.removeItem(at: fileURL)
        DebugLogger.log("MEETING-LIBRARY: Removed orphan speaker sidecar \(name)")
      } catch {
        DebugLogger.logError(
          "MEETING-LIBRARY: Could not remove orphan speaker sidecar \(name): \(error.logDescription)")
      }
    }
  }

  // MARK: - Parse

  /// Returns cached chunks for a meeting file, parsing on first access.
  func chunks(for meeting: MeetingFileInfo) -> [LiveMeetingChunk] {
    if let cached = chunkCache[meeting.url] { return cached }
    let parsed = Self.parseTranscriptFile(at: meeting.url)
    chunkCache[meeting.url] = parsed
    return parsed
  }

  /// Clears the chunk cache (e.g. when a meeting file changes on disk).
  func invalidateCache(for url: URL? = nil) {
    if let url = url {
      chunkCache.removeValue(forKey: url)
    } else {
      chunkCache.removeAll()
    }
  }

  // MARK: - Summary

  /// URL for the Markdown summary file next to a transcript file (same stem, `.summary.md` extension).
  static func summaryURL(transcriptFileURL: URL) -> URL {
    transcriptFileURL.deletingPathExtension().appendingPathExtension("summary.md")
  }

  /// What a summary was built from: how many chunks the transcript had and where the last one
  /// starts. Stored beside the summary so a later look can tell that audio was added afterwards
  /// (resume, late chunk, recovered backlog) and the summary no longer covers the transcript.
  struct SummaryMeta: Codable, Equatable {
    var chunkCount: Int
    var lastChunkStart: TimeInterval
  }

  /// `<stem>.summary.meta.json`, next to the summary.
  static func summaryMetaURL(transcriptFileURL: URL) -> URL {
    transcriptFileURL.deletingPathExtension().appendingPathExtension("summary.meta.json")
  }

  static func summaryMeta(forTranscript text: String) -> SummaryMeta {
    summaryMeta(forChunks: LiveMeetingTranscriptStore.parseTranscript(text))
  }

  static func summaryMeta(forChunks chunks: [LiveMeetingChunk]) -> SummaryMeta {
    SummaryMeta(chunkCount: chunks.count, lastChunkStart: chunks.map(\.startTime).max() ?? 0)
  }

  /// True when the summary still covers the transcript. A summary without meta predates this check
  /// and counts as matching, so old meetings are not regenerated wholesale.
  static func summaryMatches(meta: SummaryMeta?, transcript text: String) -> Bool {
    guard let meta else { return true }
    return meta == summaryMeta(forTranscript: text)
  }

  func loadSummaryMeta(transcriptFileURL: URL) -> SummaryMeta? {
    guard let data = try? Data(contentsOf: Self.summaryMetaURL(transcriptFileURL: transcriptFileURL))
    else { return nil }
    return try? JSONDecoder().decode(SummaryMeta.self, from: data)
  }

  /// True when the meeting has a summary built from a transcript that has since changed.
  func summaryIsStale(transcriptFileURL: URL) -> Bool {
    guard let meta = loadSummaryMeta(transcriptFileURL: transcriptFileURL),
      let text = try? String(contentsOf: transcriptFileURL, encoding: .utf8)
    else { return false }
    return !Self.summaryMatches(meta: meta, transcript: text)
  }

  /// Saves summary to the .summary.md file next to the given transcript URL, with the sidecar that
  /// records which transcript it was written for. `meta` describes the transcript the summary was
  /// generated FROM; a chunk that arrived during generation then leaves it flagged stale. Without
  /// it the sidecar reflects the file as it is at save time.
  func saveSummary(_ text: String, transcriptFileURL: URL, meta: SummaryMeta? = nil) {
    let url = Self.summaryURL(transcriptFileURL: transcriptFileURL)
    do {
      try text.write(to: url, atomically: true, encoding: .utf8)
      DebugLogger.log("MEETING-LIBRARY: Saved summary to \(url.lastPathComponent)")
    } catch {
      DebugLogger.logError("MEETING-LIBRARY: Save summary failed: \(error.logDescription)")
      return
    }
    let sourceMeta = meta ?? Self.summaryMeta(
      forTranscript: (try? String(contentsOf: transcriptFileURL, encoding: .utf8)) ?? "")
    if let data = try? JSONEncoder().encode(sourceMeta) {
      try? data.write(to: Self.summaryMetaURL(transcriptFileURL: transcriptFileURL), options: .atomic)
    }
  }

  // MARK: - Live notes

  /// URL for the append-only live-notes file next to a transcript file (`.notes.md`).
  static func notesURL(transcriptFileURL: URL) -> URL {
    transcriptFileURL.deletingPathExtension().appendingPathExtension("notes.md")
  }

  /// Nil in the app. The speaker live test points transcripts and sidecars here so a run never
  /// writes into the user's Meetings folder. The test host shares that folder with the Dev app.
  static var transcriptDirectoryOverride: URL?

  static func transcriptURL(forStem stem: String) -> URL {
    let directory = transcriptDirectoryOverride
      ?? AppSupportPaths.whisperShortcutApplicationSupportURL()
        .appendingPathComponent(AppConstants.liveMeetingTranscriptDirectory)
    return directory.appendingPathComponent("\(stem).txt")
  }

  /// Persists the full note list for a meeting. Rewrites the whole (small) file — notes are
  /// append-only, so this is always the complete history. An empty list removes the file: after a
  /// hand edit deleted the last note, a leftover file would resurrect it on the next read.
  func saveNotes(_ notes: [LiveMeetingNote], transcriptFileURL: URL) {
    let url = Self.notesURL(transcriptFileURL: transcriptFileURL)
    guard !notes.isEmpty else {
      // Deleting is the correct write for "no notes left", but a failure here is not noise: the
      // file would stay behind and the next read would resurrect notes the user just deleted.
      guard FileManager.default.fileExists(atPath: url.path) else { return }
      do {
        try FileManager.default.removeItem(at: url)
      } catch {
        DebugLogger.logError(
          "MEETING-LIBRARY: Removing empty notes file failed: \(error.logDescription)")
      }
      return
    }
    do {
      try LiveMeetingTranscriptStore.notesMarkdown(notes)
        .write(to: url, atomically: true, encoding: .utf8)
    } catch {
      DebugLogger.logError("MEETING-LIBRARY: Save notes failed: \(error.logDescription)")
    }
  }

  /// Loads persisted live notes for a meeting stem; empty when the meeting has none.
  func loadNotes(forStem stem: String) -> [LiveMeetingNote] {
    let url = Self.notesURL(transcriptFileURL: Self.transcriptURL(forStem: stem))
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
    return LiveMeetingTranscriptStore.parseNotes(text)
  }

  /// Generates Markdown summary from the meeting transcript and saves it. Routes to whichever
  /// provider owns the selected meeting-summary model (Gemini / OpenAI / Grok). Returns "" on error.
  func generateAndSaveSummary(for meeting: MeetingFileInfo) async -> String {
    let model = PromptModel.loadSelectedMeetingSummary()
    guard model.hasRequiredCredential else {
      DebugLogger.logWarning("MEETING-LIBRARY: No credential for \(model.rawValue) — cannot generate summary")
      return ""
    }
    let meetingChunks = chunks(for: meeting)
    var transcriptText = meetingChunks.map { "\($0.timestampString) \($0.text)" }.joined(separator: "\n\n")
    if transcriptText.count > Self.meetingContextMaxChars {
      transcriptText = String(transcriptText.suffix(Self.meetingContextMaxChars))
    }
    guard !transcriptText.isEmpty else { return "" }
    do {
      let summaryText = try await Self.generateSummaryText(transcript: transcriptText, model: model)
      let trimmed = summaryText.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty {
        saveSummary(trimmed, transcriptFileURL: meeting.url, meta: Self.summaryMeta(forChunks: meetingChunks))
        return trimmed
      }
    } catch {
      DebugLogger.logError("MEETING-LIBRARY: Generate summary failed: \(error.logDescription)")
    }
    return ""
  }

  // MARK: - Provider-routed generation
  //
  // Meeting summary, rolling summary, and speaker consolidation all route to whichever provider owns
  // the selected meeting-summary model — so a Grok/OpenAI model no longer gets sent to the Gemini
  // endpoint (which fails). Each call retries transient errors via `withRetry`.

  /// Final post-meeting summary for the given transcript + model. `.low` thinking: summarizing
  /// benefits from some reasoning, but the model default (`medium` on 3.5/3.6 Flash) bills
  /// thinking tokens at the output rate for little visible gain on this task.
  static func generateSummaryText(transcript: String, model: PromptModel) async throws -> String {
    try await generate(
      prompt: AppConstants.meetingSummaryPrompt(transcript: transcript),
      model: model, label: "MEETING-SUMMARY", thinkingLevel: .low)
  }

  /// Refines an existing summary per a user instruction, grounded in the transcript. Provider-routed.
  static func refineSummaryText(currentSummary: String, transcript: String, instruction: String, model: PromptModel) async throws -> String {
    try await generate(
      prompt: AppConstants.meetingSummaryRefinePrompt(
        currentSummary: currentSummary, transcript: transcript, instruction: instruction),
      model: model,
      label: "MEETING-SUMMARY-REFINE",
      thinkingLevel: .low)
  }

  /// One append-only live note for a fresh segment of a running meeting. Sees only the new segment
  /// plus the last few note lines (so it doesn't repeat itself), which keeps both the request and
  /// the response tiny — this runs every ~1–2 minutes for the whole meeting.
  static func generateLiveNote(segment: String, recentNotes: [String], model: PromptModel) async throws -> String {
    try await generate(
      prompt: AppConstants.meetingLiveNotePrompt(segment: segment, recentNotes: recentNotes),
      model: model,
      label: "MEETING-LIVE-NOTE",
      thinkingLevel: .minimal)
  }

  /// Consolidates speaker labels across the full transcript for the given model. Mechanical
  /// relabeling that echoes the whole transcript back — thinking would multiply the already
  /// output-heavy pass, so it stays at `.minimal`.
  static func consolidateSpeakerLabels(transcript: String, model: PromptModel) async throws -> String {
    try await generate(prompt: AppConstants.meetingConsolidationPrompt(transcript: transcript), model: model, label: "MEETING-CONSOLIDATE", thinkingLevel: .minimal)
  }

  /// Counts distinct `Speaker X` labels in a transcript (`Speaker A`, `Speaker 1`, `Speaker 12`).
  /// Consolidation only reconciles labels across chunks, so with 0–1 distinct speakers there's
  /// nothing to reconcile and the (paid, full-transcript-output) consolidation pass can be skipped.
  static func distinctSpeakerCount(in transcript: String) -> Int {
    // The colon is required so prose like "Speaker of the House" is not a label.
    // One letter (Speaker A:) or up to three digits (Speaker 12:). The previous pattern
    // matched "Speaker" only, not "Sprecher".
    guard let regex = try? NSRegularExpression(pattern: #"Speaker\s+([A-Z]|\d{1,3})\s*:"#) else {
      return 0
    }
    let range = NSRange(transcript.startIndex..., in: transcript)
    var labels = Set<String>()
    regex.enumerateMatches(in: transcript, range: range) { match, _, _ in
      guard let match, let r = Range(match.range(at: 1), in: transcript) else { return }
      labels.insert(transcript[r].uppercased())
    }
    return labels.count
  }

  /// Shared "route prompt → provider, with transient-error retry" helper for meeting-summary work.
  private static func generate(prompt: String, model: PromptModel, label: String, thinkingLevel: ThinkingLevel) async throws -> String {
    let provider = LLMProviderFactory.provider(for: model)
    return try await withRetry(label: label) {
      try await provider.generateText(model: model.rawValue, prompt: prompt, thinkingLevel: thinkingLevel)
    }
  }

  /// Recovers a summary for a meeting identified by its filename stem (e.g. the end-of-meeting
  /// generation failed on a transient Gemini 503 and never wrote a `.summary.md`). Builds the
  /// transcript URL from the stem, parses it, and regenerates. Returns "" if the transcript is
  /// missing/unparseable or generation fails.
  func generateAndSaveSummary(forStem stem: String) async -> String {
    let transcriptURL = AppSupportPaths.whisperShortcutApplicationSupportURL()
      .appendingPathComponent(AppConstants.liveMeetingTranscriptDirectory)
      .appendingPathComponent("\(stem).txt")
    guard let info = Self.parseMeetingFilename(transcriptURL) else {
      DebugLogger.logWarning("MEETING-LIBRARY: Cannot recover summary — unparseable stem \(stem)")
      return ""
    }
    return await generateAndSaveSummary(for: info)
  }

  /// Runs an async throwing API op, retrying on transient (retryable) `TranscriptionError`s with
  /// exponential backoff (2s, 4s, …). Non-retryable errors — or exhausting `maxAttempts` — re-throw.
  /// Used so a single transient Gemini 503 doesn't permanently lose a meeting summary or title.
  static func withRetry<T>(
    maxAttempts: Int = 4,
    label: String,
    _ op: () async throws -> T
  ) async throws -> T {
    var attempt = 0
    while true {
      attempt += 1
      do {
        return try await op()
      } catch {
        let retryable = (error as? TranscriptionError)?.isRetryable ?? false
        guard retryable, attempt < maxAttempts else { throw error }
        let seconds = RetryBackoff.delay(
          attempt: attempt, retryAfter: (error as? TranscriptionError)?.retryAfter,
          base: 2, exponential: true)  // 2, 4, 8 without a retryAfter
        DebugLogger.logWarning(
          "\(label): attempt \(attempt)/\(maxAttempts) failed (\(error.localizedDescription)); retrying in \(Int(seconds.rounded()))s")
        await RetryBackoff.sleep(seconds)
      }
    }
  }

  /// Speaker consolidation echoes the whole transcript back. A small on-device model cuts that
  /// off at its output cap, and the truncated reply would replace the transcript with a
  /// fragment; offline transcripts carry no reliable speaker labels to reconcile anyway.
  static func skipsSpeakerConsolidation(provider: ChatModelProvider) -> Bool {
    provider.isLocal
  }

  // MARK: - Private

  static func parseMeetingFilename(_ url: URL) -> MeetingFileInfo? {
    let filename = url.lastPathComponent
    let range = NSRange(filename.startIndex..., in: filename)
    guard let match = filenameRegex.firstMatch(in: filename, range: range) else { return nil }

    guard let yearRange = Range(match.range(at: 1), in: filename),
          let monthRange = Range(match.range(at: 2), in: filename),
          let dayRange = Range(match.range(at: 3), in: filename),
          let hourRange = Range(match.range(at: 4), in: filename),
          let minRange = Range(match.range(at: 5), in: filename),
          let secRange = Range(match.range(at: 6), in: filename) else { return nil }

    var components = DateComponents()
    components.year = Int(filename[yearRange])
    components.month = Int(filename[monthRange])
    components.day = Int(filename[dayRange])
    components.hour = Int(filename[hourRange])
    components.minute = Int(filename[minRange])
    components.second = Int(filename[secRange])

    guard let date = Calendar.current.date(from: components) else { return nil }

    let meetingId = String(filename.dropLast(4))
    let displayLabel: String
    if match.numberOfRanges > 7, let suffixRange = Range(match.range(at: 7), in: filename), !suffixRange.isEmpty {
      displayLabel = String(filename[suffixRange]).trimmingCharacters(in: .whitespacesAndNewlines)
    } else {
      displayLabel = displayDateFormatter.string(from: date)
    }
    return MeetingFileInfo(url: url, date: date, displayLabel: displayLabel, meetingId: meetingId)
  }

  static func parseTranscriptFile(at url: URL) -> [LiveMeetingChunk] {
    guard let content = try? String(contentsOf: url, encoding: .utf8) else { return [] }
    return LiveMeetingTranscriptStore.parseTranscript(content)
  }
}

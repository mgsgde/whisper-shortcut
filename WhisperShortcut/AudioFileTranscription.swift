import AppKit
import Foundation
import UniformTypeIdentifiers

/// "Transcribe Audio File…": pick a recording and a model, then hand the file to the normal
/// `SpeechService` pipeline. This type owns the parts around that call: the file picker with its
/// model popup, which models are offered, and how a finished transcript becomes a Meetings entry.
/// `MenuBarController` only wires the menu item, the processing pill and the clipboard.
enum AudioFileTranscription {

  // MARK: - File types

  /// Extensions the transcription pipeline accepts. `SpeechService.validateAudioFileFormat` also
  /// lists ogg and webm, but the offline engines decode through `AVAudioFile`, which reads neither,
  /// so they are not offered. Video containers (mp4, mov) are refused by that validation too.
  static let supportedExtensions = ["wav", "mp3", "m4a", "aac", "aiff", "flac"]

  static var allowedContentTypes: [UTType] {
    var types: [UTType] = [.wav, .mp3, .mpeg4Audio, .aiff]
    for identifier in ["public.aac-audio"] {
      if let type = UTType(identifier) { types.append(type) }
    }
    if let flac = UTType(filenameExtension: "flac") { types.append(flac) }
    return types
  }

  // MARK: - Models

  /// Models the user can run right now: selectable for dictation, with an API key (cloud) or the
  /// files on disk (offline). Same gate as the "Needs key" badge in the Dictate picker. Offline
  /// Mode is already applied by `selectableForDictation`.
  static func availableModels(
    candidates: [TranscriptionModel] = TranscriptionModel.selectableForDictation,
    isAvailable: (TranscriptionModel) -> Bool = { $0.hasRequiredCredential }
  ) -> [TranscriptionModel] {
    candidates.filter(isAvailable)
  }

  /// The remembered choice, else the Dictate model, else the first model that can run.
  static func initialSelection(
    stored: TranscriptionModel?, dictate: TranscriptionModel, available: [TranscriptionModel]
  ) -> TranscriptionModel? {
    if let stored, available.contains(stored) { return stored }
    if available.contains(dictate) { return dictate }
    return available.first
  }

  static func storedModel() -> TranscriptionModel? {
    UserDefaults.standard.string(forKey: UserDefaultsKeys.transcribeFileModel)
      .flatMap(TranscriptionModel.init(rawValue:))
  }

  // MARK: - Meeting entry

  /// Longest title kept in a transcript file name.
  private static let maxTitleLength = 80

  /// The recording's own name as a meeting title: file name without extension, with characters a
  /// file name cannot carry replaced. Empty when nothing usable is left.
  static func meetingTitle(forFileName fileName: String) -> String {
    let base = (fileName as NSString).deletingPathExtension
    let cleaned = base.unicodeScalars.map { scalar -> Character in
      if scalar == "/" || scalar == ":" || CharacterSet.controlCharacters.contains(scalar) {
        return "-"
      }
      return Character(scalar)
    }
    let title = String(cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
    return String(title.prefix(maxTitleLength)).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// When the recording was made: creation date, else modification date, else now.
  static func recordingDate(of url: URL) -> Date {
    let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
    return values?.creationDate ?? values?.contentModificationDate ?? Date()
  }

  /// `Meeting-yyyy-MM-dd-HHmmss-<title>`: the stem the Meetings library parses (date from the
  /// timestamp, display name from the suffix). Written with the same pinned formatter as
  /// `LiveMeetingTranscriptStore.generateStem`.
  static func meetingStem(title: String, date: Date) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.dateFormat = "yyyy-MM-dd-HHmmss"
    let stem = "Meeting-\(formatter.string(from: date))"
    return title.isEmpty ? stem : "\(stem)-\(title)"
  }

  /// Writes the transcript into the Meetings folder as a finished meeting, so it shows up in the
  /// library, in search and through the MCP meeting tools. Returns the file written. Never
  /// overwrites: a second import of the same recording gets a numbered name.
  @discardableResult
  static func saveMeeting(text: String, title: String, date: Date, directory: URL? = nil) throws -> URL {
    let dir = directory
      ?? AppSupportPaths.whisperShortcutApplicationSupportURL()
      .appendingPathComponent(AppConstants.liveMeetingTranscriptDirectory)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

    let stem = meetingStem(title: title, date: date)
    var url = dir.appendingPathComponent("\(stem).txt")
    var counter = 2
    while FileManager.default.fileExists(atPath: url.path) {
      url = dir.appendingPathComponent("\(stem) \(counter).txt")
      counter += 1
    }
    let body = MeetingAudioBacklog.transcriptText([LiveMeetingChunk(startTime: 0, text: text)])
    try body.write(to: url, atomically: true, encoding: .utf8)
    return url
  }

  // MARK: - Transcription

  /// The transcription call the menu item runs: the normal `SpeechService` entry, then the offline
  /// finisher, trimmed. May be empty when the recording holds no speech.
  static func transcribeAndFinish(
    speechService: SpeechService, audioURL: URL, model: TranscriptionModel
  ) async throws -> String {
    let raw = try await speechService.transcribe(
      audioURL: audioURL, preferredModel: model, cancellable: true, reportsProgress: true,
      punctuationMode: .automatic)
    return OfflineTranscriptFinisher.finish(raw, model: model, mode: .automatic)
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  // MARK: - Staging

  /// The pipeline deletes the audio it was given when it finishes or is cancelled. Working on a
  /// copy (a clone on APFS, so cheap) keeps the user's original out of that path.
  static func stagedCopy(of source: URL) throws -> URL {
    let ext = source.pathExtension.lowercased()
    let target = FileManager.default.temporaryDirectory
      .appendingPathComponent("audio-file-\(UUID().uuidString)")
      .appendingPathExtension(ext)
    try FileManager.default.copyItem(at: source, to: target)
    return target
  }

  // MARK: - Picker

  struct Pick {
    let url: URL
    let model: TranscriptionModel
  }

  /// Runs the open panel with a model popup in its accessory view. Nil when cancelled, or when no
  /// model can run (the caller has shown why).
  @MainActor
  static func pickFile(models: [TranscriptionModel], selected: TranscriptionModel) -> Pick? {
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = false
    panel.canChooseDirectories = false
    panel.allowedContentTypes = allowedContentTypes
    panel.message = String(localized: "Choose a recording to transcribe")
    panel.prompt = String(localized: "Transcribe File")
    if let lastPath = UserDefaults.standard.string(forKey: UserDefaultsKeys.lastTranscribeFileDirectoryPath) {
      panel.directoryURL = URL(fileURLWithPath: lastPath)
    }

    let label = NSTextField(labelWithString: String(localized: "Model:"))
    let popup = NSPopUpButton(frame: .zero, pullsDown: false)
    for model in models {
      popup.addItem(withTitle: model.displayName)
      popup.lastItem?.representedObject = model.rawValue
    }
    if let index = models.firstIndex(of: selected) { popup.selectItem(at: index) }
    popup.sizeToFit()
    let row = NSStackView(views: [label, popup])
    row.orientation = .horizontal
    row.spacing = 8
    row.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
    row.setFrameSize(row.fittingSize)
    panel.accessoryView = row
    panel.isAccessoryViewDisclosed = true

    guard panel.runModal() == .OK, let url = panel.url else { return nil }
    UserDefaults.standard.set(
      url.deletingLastPathComponent().path, forKey: UserDefaultsKeys.lastTranscribeFileDirectoryPath)
    let chosen =
      (popup.selectedItem?.representedObject as? String).flatMap(TranscriptionModel.init(rawValue:))
      ?? selected
    UserDefaults.standard.set(chosen.rawValue, forKey: UserDefaultsKeys.transcribeFileModel)
    return Pick(url: url, model: chosen)
  }
}

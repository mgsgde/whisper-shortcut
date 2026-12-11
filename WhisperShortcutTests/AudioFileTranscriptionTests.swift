import Foundation
import Testing
import UniformTypeIdentifiers

@testable import WhisperShortcut_AppStore

@Suite("Transcribe Audio File")
struct AudioFileTranscriptionTests {

  @Test("Every supported extension is covered by an allowed content type")
  func allowedTypesCoverExtensions() {
    let allowed = AudioFileTranscription.allowedContentTypes
    for ext in AudioFileTranscription.supportedExtensions {
      let type = UTType(filenameExtension: ext)
      #expect(type != nil, "no type for \(ext)")
      if let type {
        #expect(allowed.contains { type.conforms(to: $0) }, "\(ext) not offered")
      }
    }
  }

  @Test("Only available models are listed, in candidate order")
  func availableModelsFilters() {
    let candidates: [TranscriptionModel] = [.openAIGPTTranscribe, .parakeetUltra, .gemini31FlashLite]
    let list = AudioFileTranscription.availableModels(
      candidates: candidates, isAvailable: { $0 != .openAIGPTTranscribe })
    #expect(list == [.parakeetUltra, .gemini31FlashLite])
  }

  @Test("Selection: stored, then Dictate model, then first available")
  func initialSelection() {
    let available: [TranscriptionModel] = [.parakeetUltra, .gemini31FlashLite]
    #expect(
      AudioFileTranscription.initialSelection(
        stored: .gemini31FlashLite, dictate: .parakeetUltra, available: available) == .gemini31FlashLite)
    #expect(
      AudioFileTranscription.initialSelection(
        stored: .openAIGPTTranscribe, dictate: .parakeetUltra, available: available) == .parakeetUltra)
    #expect(
      AudioFileTranscription.initialSelection(
        stored: nil, dictate: .openAIGPTTranscribe, available: available) == .parakeetUltra)
    #expect(
      AudioFileTranscription.initialSelection(stored: nil, dictate: .parakeetUltra, available: []) == nil)
  }

  @Test("Title is the file name without extension, unsafe characters replaced")
  func title() {
    #expect(AudioFileTranscription.meetingTitle(forFileName: "Konsultation Müller.m4a") == "Konsultation Müller")
    #expect(AudioFileTranscription.meetingTitle(forFileName: "a/b:c.wav") == "a-b-c")
  }

  @Test("Stem carries the date and the title and is parsed by the Meetings library")
  func stem() {
    var c = DateComponents()
    c.year = 2026; c.month = 12; c.day = 3; c.hour = 14; c.minute = 5; c.second = 9
    let date = Calendar(identifier: .gregorian).date(from: c)!
    let stem = AudioFileTranscription.meetingStem(title: "Memo", date: date)
    #expect(stem == "Meeting-2026-12-03-140509-Memo")
    #expect(AudioFileTranscription.meetingStem(title: "", date: date) == "Meeting-2026-12-03-140509")
  }

  @Test("Saving writes a parsable transcript and never overwrites")
  func save() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("af-test-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let date = Date(timeIntervalSince1970: 1_800_000_000)
    let first = try AudioFileTranscription.saveMeeting(text: "Hallo Welt", title: "Memo", date: date, directory: dir)
    let second = try AudioFileTranscription.saveMeeting(text: "Zweite", title: "Memo", date: date, directory: dir)
    #expect(first != second)
    let chunks = LiveMeetingTranscriptStore.parseTranscript(try String(contentsOf: first, encoding: .utf8))
    #expect(chunks.map(\.text) == ["Hallo Welt"])
  }

  @Test("Saved meeting is read back by the Meetings library")
  func savedMeetingIsListed() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("af-test-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let date = Date(timeIntervalSince1970: 1_800_000_000)
    let url = try AudioFileTranscription.saveMeeting(text: "Hallo Welt", title: "Memo", date: date, directory: dir)
    let info = MeetingListService.parseMeetingFilename(url)
    #expect(info != nil)
    #expect(info.map { abs($0.date.timeIntervalSince(date)) < 2 } == true)
    #expect(MeetingListService.parseTranscriptFile(at: url).map(\.text) == ["Hallo Welt"])
  }

  @Test("End to end: transcribe a German WAV with an installed offline model")
  func endToEnd() async throws {
    let candidates: [TranscriptionModel] = [.cohereTranscribe2Nano, .parakeetUltra]
    guard let model = candidates.first(where: { $0.isOfflineModelAvailable() }) else {
      print("AUDIO-FILE E2E: skipped, no Cohere Nano / Parakeet Ultra installed in the test host")
      return
    }
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("af-e2e-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let source = dir.appendingPathComponent("lf-free-schulter.wav")
    let original = URL(fileURLWithPath:
      "/Users/mgsgde/whisper-shortcut-private/business/pilot-praxis/benchmark-audio/longform/lf-free-schulter.wav")
    if (try? FileManager.default.copyItem(at: original, to: source)) == nil {
      let say = Process()
      say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
      say.arguments = ["-v", "Anna", "-o", source.path, "--data-format=LEI16@16000",
                       "Widerspruch gegen GdB zwanzig wegen rechter Schulter"]
      try say.run(); say.waitUntilExit()
    }
    let staged = try AudioFileTranscription.stagedCopy(of: source)
    let text = try await AudioFileTranscription.transcribeAndFinish(
      speechService: SpeechService(), audioURL: staged, model: model)
    print("AUDIO-FILE E2E (\(model.rawValue)) transcript: \(text)")
    #expect(text.localizedCaseInsensitiveContains("Schulter"))
    let saved = try AudioFileTranscription.saveMeeting(
      text: text, title: AudioFileTranscription.meetingTitle(forFileName: source.lastPathComponent),
      date: AudioFileTranscription.recordingDate(of: source), directory: dir)
    #expect(MeetingListService.parseTranscriptFile(at: saved).map(\.text) == [text])
  }
}

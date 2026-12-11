import Foundation

/// `Meeting-<stem>.speakers.json` beside the transcript. Centroids are biometric:
/// this type never logs them, and nothing in MCP or `report_problem` reads the file.
enum MeetingSpeakerSidecar {
  static let schemaVersion = 1
  static let embeddingModel = "wespeaker_v2"
  static let fileExtension = "speakers.json"

  struct Document: Codable, Equatable, Sendable {
    var schemaVersion: Int = MeetingSpeakerSidecar.schemaVersion
    var embeddingModel: String = MeetingSpeakerSidecar.embeddingModel
    var speakers: [Speaker] = []
    var chunks: [Chunk] = []

    struct Speaker: Codable, Equatable, Sendable {
      var label: String
      var centroid: [Float]
      var speechSeconds: Double
    }

    struct Chunk: Codable, Equatable, Sendable {
      var startTime: Double
      var segments: [Segment]
      var words: [Word]?
    }

    struct Segment: Codable, Equatable, Sendable {
      var start: Double
      var end: Double
      var label: String
    }

    struct Word: Codable, Equatable, Sendable {
      var text: String
      var start: Double
      var end: Double
      var label: String
    }
  }

  static func url(forTranscript transcript: URL) -> URL {
    transcript.deletingPathExtension().appendingPathExtension(fileExtension)
  }

  static func url(stem: String) -> URL {
    url(forTranscript: MeetingListService.transcriptURL(forStem: stem))
  }

  static func exists(stem: String) -> Bool {
    FileManager.default.fileExists(atPath: url(stem: stem).path)
  }

  static func load(stem: String) -> Document? {
    guard let data = try? Data(contentsOf: url(stem: stem)) else { return nil }
    return try? JSONDecoder().decode(Document.self, from: data)
  }

  /// Replaces the file. Callers pass the whole document (speakers plus every chunk so far).
  static func save(_ document: Document, stem: String) throws {
    let destination = url(stem: stem)
    let directory = destination.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let data = try encoder.encode(document)
    try data.write(to: destination, options: .atomic)
  }

  static func remove(beside transcript: URL) {
    let sidecar = url(forTranscript: transcript)
    guard FileManager.default.fileExists(atPath: sidecar.path) else { return }
    do {
      try FileManager.default.removeItem(at: sidecar)
    } catch {
      DebugLogger.logError(
        "MEETING-SPEAKERS: Could not delete speaker sidecar: \(error.logDescription)")
    }
  }

  static func remove(stem: String) {
    remove(beside: MeetingListService.transcriptURL(forStem: stem))
  }

  /// Follows a transcript rename so the sidecar stays next to the file it describes.
  static func move(from oldTranscript: URL, to newTranscript: URL) {
    let source = url(forTranscript: oldTranscript)
    guard FileManager.default.fileExists(atPath: source.path) else { return }
    let destination = url(forTranscript: newTranscript)
    do {
      if FileManager.default.fileExists(atPath: destination.path) {
        try FileManager.default.removeItem(at: destination)
      }
      try FileManager.default.moveItem(at: source, to: destination)
    } catch {
      DebugLogger.logError(
        "MEETING-SPEAKERS: Could not move speaker sidecar: \(error.logDescription)")
    }
  }

  static func registry(from document: Document) -> MeetingSpeakerRegistry {
    MeetingSpeakerRegistry(speakers: document.speakers.map {
      MeetingSpeaker(label: $0.label, centroid: $0.centroid, speechSeconds: $0.speechSeconds)
    })
  }

  static func speakers(from registry: MeetingSpeakerRegistry) -> [Document.Speaker] {
    registry.speakers.map {
      Document.Speaker(label: $0.label, centroid: $0.centroid, speechSeconds: $0.speechSeconds)
    }
  }
}

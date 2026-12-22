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
    /// True while every chunk so far came from the local path. Files written before this field
    /// existed are local-path sidecars, so a missing key decodes as true.
    var fullyLocal: Bool = false

    init(
      schemaVersion: Int = MeetingSpeakerSidecar.schemaVersion,
      embeddingModel: String = MeetingSpeakerSidecar.embeddingModel,
      speakers: [Speaker] = [],
      chunks: [Chunk] = [],
      fullyLocal: Bool = false
    ) {
      self.schemaVersion = schemaVersion
      self.embeddingModel = embeddingModel
      self.speakers = speakers
      self.chunks = chunks
      self.fullyLocal = fullyLocal
    }

    private enum CodingKeys: String, CodingKey {
      case schemaVersion, embeddingModel, speakers, chunks, fullyLocal
    }

    init(from decoder: Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion)
        ?? MeetingSpeakerSidecar.schemaVersion
      embeddingModel = try container.decodeIfPresent(String.self, forKey: .embeddingModel)
        ?? MeetingSpeakerSidecar.embeddingModel
      speakers = try container.decodeIfPresent([Speaker].self, forKey: .speakers) ?? []
      chunks = try container.decodeIfPresent([Chunk].self, forKey: .chunks) ?? []
      fullyLocal = try container.decodeIfPresent(Bool.self, forKey: .fullyLocal) ?? true
    }

    func encode(to encoder: Encoder) throws {
      var container = encoder.container(keyedBy: CodingKeys.self)
      try container.encode(schemaVersion, forKey: .schemaVersion)
      try container.encode(embeddingModel, forKey: .embeddingModel)
      try container.encode(speakers, forKey: .speakers)
      try container.encode(chunks, forKey: .chunks)
      try container.encode(fullyLocal, forKey: .fullyLocal)
    }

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
    let file = url(stem: stem)
    guard let data = try? Data(contentsOf: file) else { return nil }
    do {
      return normalized(try JSONDecoder().decode(Document.self, from: data))
    } catch {
      DebugLogger.logError(
        "MEETING-SPEAKERS: Could not read speaker sidecar: \(error.logDescription)")
      return nil
    }
  }

  /// A different schema or embedding model cannot be matched against the current centroids.
  /// The registry starts empty. Chunk rows stay, so the file's history is not thrown away.
  static func normalized(_ document: Document) -> Document {
    guard document.schemaVersion != schemaVersion || document.embeddingModel != embeddingModel
    else { return document }
    var fresh = document
    fresh.speakers = []
    fresh.schemaVersion = schemaVersion
    fresh.embeddingModel = embeddingModel
    return fresh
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

  /// Follows a transcript rename so the sidecar stays next to the file it describes. A sidecar
  /// already at the new name described the transcript that was replaced, so it goes even when the
  /// renamed meeting has none of its own.
  static func move(from oldTranscript: URL, to newTranscript: URL) {
    let source = url(forTranscript: oldTranscript)
    let destination = url(forTranscript: newTranscript)
    guard source != destination else { return }
    do {
      if FileManager.default.fileExists(atPath: destination.path) {
        try FileManager.default.removeItem(at: destination)
      }
      guard FileManager.default.fileExists(atPath: source.path) else { return }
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

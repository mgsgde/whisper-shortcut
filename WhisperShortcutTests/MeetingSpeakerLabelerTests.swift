import Foundation
import Testing

@testable import WhisperShortcut_AppStore

@Suite("Meeting speaker labeler")
struct MeetingSpeakerLabelerTests {
  @Test("An empty diarization result keeps the previous speaker")
  func emptyMappingUsesPreviousSpeaker() {
    #expect(MeetingChunkLabel.text(cloud: "hello there", previousSpeaker: "Speaker 2") == "Speaker 2: hello there")
    #expect(MeetingChunkLabel.text(cloud: "hello\nthere", previousSpeaker: nil) == "Speaker 1: hello there")
    #expect(MeetingChunkLabel.speaker(previous: nil) == "Speaker 1")
  }

  @Test("Consolidation is skipped only while every chunk stayed local and unlabeled by letter")
  func fullyLocalSkipsConsolidation() {
    let digits = "Speaker 1: one\nSpeaker 2: two"
    #expect(MeetingSpeakerModeDecision.skipsConsolidation(fullyLocal: true, transcript: digits))
    #expect(!MeetingSpeakerModeDecision.skipsConsolidation(
      fullyLocal: true, transcript: "Speaker A: one\nSpeaker 1: two"))
    #expect(!MeetingSpeakerModeDecision.skipsConsolidation(fullyLocal: false, transcript: digits))

    let stayed = MeetingSpeakerModeDecision.resume(fullyLocal: true, settingOn: true)
    #expect(stayed.useLocal)
    #expect(stayed.fullyLocal)

    let turnedOff = MeetingSpeakerModeDecision.resume(fullyLocal: true, settingOn: false)
    #expect(!turnedOff.useLocal)
    #expect(!turnedOff.fullyLocal)

    let alreadyMixed = MeetingSpeakerModeDecision.resume(fullyLocal: false, settingOn: true)
    #expect(!alreadyMixed.useLocal)
    #expect(!alreadyMixed.fullyLocal)
  }

  @Test("A different embedding model drops centroids and keeps chunk rows")
  func schemaMismatchStartsAFreshRegistry() {
    let chunk = MeetingSpeakerSidecar.Document.Chunk(
      startTime: 4,
      segments: [
        MeetingSpeakerSidecar.Document.Segment(start: 4, end: 5, label: "Speaker 1")
      ],
      words: nil)
    let speaker = MeetingSpeakerSidecar.Document.Speaker(
      label: "Speaker 1", centroid: [1, 0], speechSeconds: 2)
    let foreign = MeetingSpeakerSidecar.Document(
      schemaVersion: 99, embeddingModel: "other", speakers: [speaker], chunks: [chunk],
      fullyLocal: true)
    let normalized = MeetingSpeakerSidecar.normalized(foreign)
    #expect(normalized.speakers.isEmpty)
    #expect(normalized.chunks == [chunk])
    #expect(normalized.fullyLocal)
    #expect(normalized.schemaVersion == MeetingSpeakerSidecar.schemaVersion)
    #expect(normalized.embeddingModel == MeetingSpeakerSidecar.embeddingModel)

    let current = MeetingSpeakerSidecar.Document(
      speakers: [speaker], chunks: [chunk], fullyLocal: true)
    #expect(MeetingSpeakerSidecar.normalized(current).speakers == [speaker])
  }

  @Test("A sidecar written before fullyLocal decodes as local")
  func missingFullyLocalDecodesTrue() throws {
    let json = """
    {"chunks":[{"segments":[{"end":1,"label":"Speaker 1","start":0}],"startTime":3}],"embeddingModel":"wespeaker_v2","schemaVersion":1,"speakers":[{"centroid":[1,0],"label":"Speaker 1","speechSeconds":2}]}
    """
    let document = try JSONDecoder().decode(
      MeetingSpeakerSidecar.Document.self, from: Data(json.utf8))
    #expect(document.fullyLocal)
    #expect(document.chunks.count == 1)
    #expect(document.speakers.count == 1)
  }
}

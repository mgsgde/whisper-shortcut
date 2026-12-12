import Foundation
import Testing

@testable import WhisperShortcut_AppStore

@Suite("Meeting speaker registry")
struct MeetingSpeakerRegistryTests {
  @Test("The same voice in two chunks keeps one label")
  func sameVoiceStaysOneSpeaker() {
    var registry = MeetingSpeakerRegistry()
    let voice = unit(1, 0)
    let first = registry.assign([span("a", 0, 2, voice)])
    let second = registry.assign([span("b", 0, 3, voice)])
    #expect(first.map(\.label) == ["Speaker 1"])
    #expect(second.map(\.label) == ["Speaker 1"])
    #expect(registry.speakers.count == 1)
    #expect(registry.speakers[0].speechSeconds == 5)
  }

  @Test("A different voice becomes the next speaker")
  func differentVoiceIsANewSpeaker() {
    var registry = MeetingSpeakerRegistry()
    _ = registry.assign([span("a", 0, 2, unit(1, 0))])
    let other = registry.assign([span("b", 0, 2, unit(0, 1))])
    #expect(other.map(\.label) == ["Speaker 2"])
    #expect(registry.speakers.map(\.label) == ["Speaker 1", "Speaker 2"])
  }

  @Test("Under a second of speech is not a new speaker")
  func shortVoiceIsNotCreated() {
    var registry = MeetingSpeakerRegistry()
    let alone = registry.assign([span("a", 0, 0.4, unit(1, 0))])
    #expect(alone.isEmpty)
    #expect(registry.speakers.isEmpty)

    _ = registry.assign([span("known", 0, 2, unit(1, 0))])
    let before = registry.speakers[0].speechSeconds
    let borrowed = registry.assign([span("brief", 0, 0.4, unit(0, 1))])
    #expect(borrowed.map(\.label) == ["Speaker 1"])
    #expect(registry.speakers.count == 1)
    #expect(registry.speakers[0].speechSeconds == before)
  }

  @Test("Exactly one second of speech creates a speaker")
  func oneSecondIsEnough() {
    var registry = MeetingSpeakerRegistry()
    let created = registry.assign([span("a", 0, 1, unit(1, 0))])
    #expect(created.map(\.label) == ["Speaker 1"])
    #expect(registry.speakers.count == 1)
  }

  @Test("A later match pulls the centroid toward the new voice")
  func centroidUpdates() {
    var registry = MeetingSpeakerRegistry()
    let first = unit(1, 0)
    let later = MeetingSpeakerRegistry.normalize([0.6, 0.8])
    _ = registry.assign([span("a", 0, 1, first)])
    let before = registry.speakers[0].centroid
    _ = registry.assign([span("b", 0, 1, later)])
    let after = registry.speakers[0].centroid
    #expect(registry.speakers.count == 1)
    #expect(registry.speakers[0].speechSeconds == 2)
    #expect(
      MeetingSpeakerRegistry.cosine(after, later) > MeetingSpeakerRegistry.cosine(before, later))
  }

  @Test("Two voices in one chunk are numbered by who spoke first")
  func firstAppearanceOrdersTheLabels() {
    var registry = MeetingSpeakerRegistry()
    let labeled = registry.assign([
      span("late", 5, 7, unit(1, 0)),
      span("early", 0, 2, unit(0, 1)),
    ])
    #expect(labeled.map(\.label) == ["Speaker 2", "Speaker 1"])
    #expect(registry.speakers.map(\.label) == ["Speaker 1", "Speaker 2"])
  }

  @Test("The registry changes only after the cloud transcript succeeds")
  func commitWaitsForCloudText() {
    var registry = MeetingSpeakerRegistry()
    _ = registry.commit([span("a", 0, 2, unit(1, 0))], cloudText: "hello there")
    let committed = registry

    let ignored = registry.commit([span("b", 0, 2, unit(0, 1))], cloudText: "   ")
    #expect(ignored.isEmpty)
    #expect(registry == committed)

    let added = registry.commit([span("b", 0, 2, unit(0, 1))], cloudText: "a second voice")
    #expect(added.map(\.label) == ["Speaker 2"])
    #expect(registry.speakers.map(\.label) == ["Speaker 1", "Speaker 2"])
  }
}

private func unit(_ x: Float, _ y: Float) -> [Float] {
  MeetingSpeakerRegistry.normalize([x, y])
}

private func span(
  _ id: String, _ start: Double, _ end: Double, _ embedding: [Float]
) -> LocalSpeakerSegment {
  LocalSpeakerSegment(start: start, end: end, localSpeakerId: id, embedding: embedding)
}

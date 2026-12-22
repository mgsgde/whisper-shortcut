import Foundation
import Testing
@testable import WhisperShortcut_AppStore

@Suite("Quick action classification (R217b)")
struct QuickActionClassifyTests {

  @Test("substrings inside other words do not classify")
  func noSubstringMatches() {
    #expect(QuickActionKind.classify("check the information") == .other)
    #expect(QuickActionKind.classify("keyboard shortcut") == .other)
    #expect(QuickActionKind.classify("make me comfortable") == .other)
    #expect(QuickActionKind.classify("open the tablet app") == .other)
  }

  @Test("real instructions still classify, including inflected stems")
  func realInstructions() {
    #expect(QuickActionKind.classify("mach es kürzer") == .shorten)
    #expect(QuickActionKind.classify("make it short") == .shorten)
    #expect(QuickActionKind.classify("format as bullets") == .format)
    #expect(QuickActionKind.classify("als tabelle") == .format)
    #expect(QuickActionKind.classify("put in a table") == .format)
    #expect(QuickActionKind.classify("korrigiere das") == .correct)
    #expect(QuickActionKind.classify("fix typos") == .correct)
    #expect(QuickActionKind.classify("übersetze ins englische") == .translate)
    #expect(QuickActionKind.classify("formuliere neu") == .rewrite)
    #expect(QuickActionKind.classify("to-do liste") == .format)
  }
}

@Suite("Citation stripping vs inline code (R217a)")
struct CitationInCodeTests {

  @Test("a [web:1] marker is stripped in prose")
  func strippedInProse() {
    let r = InlineCitationExtractor.extract(from: "A claim [web:1] here", knownSources: [])
    #expect(r.text == "A claim here")
  }

  @Test("a [web:1] marker inside an inline code span is kept")
  func keptInCode() {
    let r = InlineCitationExtractor.extract(from: "Grok emits `[web:1]` tokens", knownSources: [])
    #expect(r.text == "Grok emits `[web:1]` tokens")
  }

  @Test("prose marker removed while the code-span one stays")
  func mixed() {
    let r = InlineCitationExtractor.extract(from: "See `[web:2]` [web:3] now", knownSources: [])
    #expect(r.text == "See `[web:2]` now")
  }

  @Test("[cite: …] markers with numbers, dotted numbers and ids are stripped")
  func citeNumbersAndIds() {
    let r = InlineCitationExtractor.extract(
      from: "One [cite: 1, 3] two [cite: 1.1.3] three[cite:some-id] four", knownSources: [])
    #expect(r.text == "One two three four")
    #expect(r.sources.isEmpty)
  }

  @Test("no space is left before the punctuation after a [cite: …] marker")
  func citeBeforePunctuation() {
    let r = InlineCitationExtractor.extract(from: "A claim [cite: 2]. More [cite: 3], done", knownSources: [])
    #expect(r.text == "A claim. More, done")
  }

  @Test("a [cite: URL] marker becomes a source")
  func citeURL() {
    let r = InlineCitationExtractor.extract(
      from: "A claim [cite: https://example.com/x].", knownSources: [])
    #expect(r.text == "A claim.")
    #expect(r.sources.map(\.uri) == ["https://example.com/x"])
  }

  @Test("[cite: …] in inline code and as a link label stays")
  func citeLiteral() {
    for text in ["Gemini writes `[cite: 1]` markers", "See [cite: 1](https://example.com/x)."] {
      #expect(InlineCitationExtractor.extract(from: text, knownSources: []).text == text)
    }
  }

  @Test("a [cite: …] marker cut off by the stream is hidden")
  func citePartial() {
    #expect(InlineCitationExtractor.extract(from: "A claim [cite: 1, ", knownSources: []).text == "A claim")
  }

  @Test("copying a reply drops the markers and leaves code untouched")
  func copyStrip() {
    let reply = "A [cite: 1] claim [web:2].\n\n```\nx = [cite: 3] [web:4]\n```\nSee `[web:5]` [cite: https://example.com/x]."
    #expect(
      InlineCitationExtractor.strippingMarkers(fromReply: reply)
        == "A claim.\n\n```\nx = [cite: 3] [web:4]\n```\nSee `[web:5]`.")
  }

  @Test("code span detection")
  func spans() {
    #expect(InlineCitationExtractor.inlineCodeSpans(in: "a `b` c").count == 1)
    #expect(InlineCitationExtractor.inlineCodeSpans(in: "a `b c").isEmpty)
    #expect(InlineCitationExtractor.inlineCodeSpans(in: "``a ` b`` c").count == 1)
  }
}

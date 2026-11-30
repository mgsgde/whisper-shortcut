import Foundation
import Testing
@testable import WhisperShortcut_AppStore

/// The model turn Gemini must see again on the next request: merged text, signature-only parts
/// left where they arrived, and function calls deduped without borrowing a foreign signature.
@Suite("Gemini model turn accumulator")
struct GeminiModelTurnAccumulatorTests {

  @Test("Text chunks merge, a signature-only part stays put, and later calls keep their own signatures")
  func mergesTextAndKeepsCallSignatures() {
    var acc = GeminiModelTurnAccumulator()
    acc.feed(parts: [["text": "One"]])
    acc.feed(parts: [["text": " two"]])
    acc.feed(parts: [["text": " three"]])
    acc.feed(parts: [
      ["text": "", "thoughtSignature": "sig-only"],
      [
        "functionCall": ["name": "gmail_search", "args": ["q": "a"], "id": "1"],
        "thoughtSignature": "sig-1",
      ],
      [
        "functionCall": ["name": "google_calendar_list_events", "args": [:] as [String: Any], "id": "2"],
      ],
      [
        "functionCall": ["name": "mail_list_accounts", "args": [:] as [String: Any], "id": "3"],
      ],
    ])

    #expect(acc.echoParts.count == 5)
    #expect(acc.echoParts[0]["text"] as? String == "One two three")
    #expect(acc.echoParts[0]["thoughtSignature"] == nil)
    #expect(acc.echoParts[0]["thought_signature"] == nil)
    #expect(acc.echoParts[1]["text"] as? String == "")
    #expect(acc.echoParts[1]["thoughtSignature"] as? String == "sig-only")
    let calls = acc.functionCallParts
    #expect(calls.count == 3)
    #expect(calls[0]["thoughtSignature"] as? String == "sig-1")
    #expect((calls[0]["functionCall"] as? [String: Any])?["id"] as? String == "1")
    #expect(calls[1]["thoughtSignature"] == nil)
    #expect(calls[1]["thought_signature"] == nil)
    #expect(calls[2]["thoughtSignature"] == nil)
    #expect(calls[2]["thought_signature"] == nil)
    #expect((calls[2]["functionCall"] as? [String: Any])?["id"] as? String == "3")
    let summary = GeminiModelTurnAccumulator.logSummary(of: acc.echoParts)
    #expect(summary == "text, text(sig), functionCall:gmail_search(id,sig), functionCall:google_calendar_list_events(id), functionCall:mail_list_accounts(id)")
    #expect(!summary.contains("sig-only"))
    #expect(!summary.contains("sig-1"))
  }

  @Test("A signed text part ends the merge and the next text starts a new part")
  func signedTextEndsMerge() {
    var acc = GeminiModelTurnAccumulator()
    acc.feed(parts: [
      ["text": "Hello"],
      ["text": " there", "thoughtSignature": "S"],
      ["text": "Next"],
    ])
    #expect(acc.echoParts.count == 2)
    #expect(acc.echoParts[0]["text"] as? String == "Hello there")
    #expect(acc.echoParts[0]["thoughtSignature"] as? String == "S")
    #expect(acc.echoParts[1]["text"] as? String == "Next")
    #expect(acc.echoParts[1]["thoughtSignature"] == nil)
  }

  @Test("A resent function call with the same id replaces in place and keeps its signature")
  func dedupesResentCallByID() {
    var acc = GeminiModelTurnAccumulator()
    acc.feed(parts: [[
      "functionCall": ["name": "gmail_search", "args": ["q": "old"], "id": "a"],
      "thoughtSignature": "SIG",
    ]])
    acc.feed(parts: [[
      "functionCall": ["name": "gmail_search", "args": ["q": "new"], "id": "a"],
    ]])
    #expect(acc.echoParts.count == 1)
    #expect(acc.functionCallParts.count == 1)
    #expect(acc.echoParts[0]["thoughtSignature"] as? String == "SIG")
    let call = acc.echoParts[0]["functionCall"] as? [String: Any]
    #expect(call?["id"] as? String == "a")
    #expect((call?["args"] as? [String: Any])?["q"] as? String == "new")
  }

  @Test("A resent call without an id matches by position and keeps the earlier signature")
  func dedupesResentCallByPosition() {
    var acc = GeminiModelTurnAccumulator()
    acc.feed(parts: [[
      "functionCall": ["name": "gmail_search", "args": ["q": "old"]],
      "thoughtSignature": "SIG",
    ]])
    acc.feed(parts: [[
      "functionCall": ["name": "gmail_search", "args": ["q": "new"]],
    ]])
    #expect(acc.functionCallParts.count == 1)
    #expect(acc.echoParts[0]["thoughtSignature"] as? String == "SIG")
    let args = (acc.echoParts[0]["functionCall"] as? [String: Any])?["args"] as? [String: Any]
    #expect(args?["q"] as? String == "new")
  }

  @Test("Thought summaries are dropped")
  func dropsThoughtSummaries() {
    var acc = GeminiModelTurnAccumulator()
    acc.feed(parts: [
      ["text": "visible"],
      ["text": "hidden reasoning", "thought": true],
      ["thought": true, "thoughtSignature": "nope"],
    ])
    #expect(acc.echoParts.count == 1)
    #expect(acc.echoParts[0]["text"] as? String == "visible")
    #expect(acc.echoParts.contains { ($0["thought"] as? Bool) == true } == false)
  }

  @Test("A toolCall part is kept verbatim")
  func keepsToolCallVerbatim() {
    let tool: [String: Any] = ["toolCall": ["server": "google_search", "args": ["q": "mail"]]]
    var acc = GeminiModelTurnAccumulator()
    acc.feed(parts: [["text": "Hi"], tool])
    #expect(acc.echoParts.count == 2)
    #expect(acc.echoParts[0]["text"] as? String == "Hi")
    #expect(NSDictionary(dictionary: acc.echoParts[1]).isEqual(to: tool))
  }
}

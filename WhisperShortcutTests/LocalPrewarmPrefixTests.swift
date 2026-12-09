import Foundation
import Testing

@testable import WhisperShortcut_AppStore

/// The local warm-up only helps if the server renders the same prefix as the real request.
/// Dictate Prompt sends no tools, so that body has no tools key.
@Suite("Local prewarm prefix")
struct LocalPrewarmPrefixTests {

  @Test("Without tools the body has no tools key, as before")
  func noToolsNoKey() {
    let body = LocalLLMChatProvider.requestBody(
      model: "m", messages: [], stream: false, maxTokens: 1)
    #expect(body["tools"] == nil)
  }
}

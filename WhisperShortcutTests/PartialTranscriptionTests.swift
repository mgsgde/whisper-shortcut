import AVFoundation
import Foundation
import Testing
@testable import WhisperShortcut_AppStore

/// A long dictation whose chunk fails for good must say so instead of delivering a silent gap.
/// No network: a `URLProtocol` stub rejects the first chunk request and answers the others.
@Suite("Partial transcription", .serialized)
struct PartialTranscriptionTests {

  final class RejectFirstProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var remainingRejections = 0

    static func reset(rejections: Int) {
      lock.lock()
      defer { lock.unlock() }
      remainingRejections = rejections
    }

    private static func nextIsRejected() -> Bool {
      lock.lock()
      defer { lock.unlock() }
      guard remainingRejections > 0 else { return false }
      remainingRejections -= 1
      return true
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
      let rejected = Self.nextIsRejected()
      let body = rejected
        ? #"{"error":{"code":403,"message":"denied","status":"PERMISSION_DENIED"}}"#
        : #"{"candidates":[{"content":{"parts":[{"text":"The patient reports less pain since Monday."}]}}]}"#
      let response = HTTPURLResponse(
        url: request.url!, statusCode: rejected ? 403 : 200, httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "application/json"])!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: Data(body.utf8))
      client?.urlProtocolDidFinishLoading(self)
    }
  }

  /// 100 s of silence: three chunks.
  private func makeRecording() throws -> URL {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("partial-\(UUID().uuidString).wav")
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
    let file = try AVAudioFile(forWriting: url, settings: [
      AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
      AVLinearPCMBitDepthKey: 16,
    ])
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1_600_000))
    buffer.frameLength = 1_600_000
    try file.write(from: buffer)
    return url
  }

  private func transcribe(_ url: URL, rejections: Int) async throws -> String {
    RejectFirstProtocol.reset(rejections: rejections)
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [RejectFirstProtocol.self]
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    let service = ChunkTranscriptionService(
      maxRetries: 1, retryDelay: 0, geminiClient: GeminiAPIClient(session: session))
    return try await service.transcribe(
      fileURL: url, audioDuration: 100, credential: .apiKey("test"), model: .gemini31FlashLite,
      prompt: "Transcribe.")
  }

  @Test("A chunk that fails for good is reported, and the rest is still returned")
  func reportsFailedChunk() async throws {
    let url = try makeRecording()
    defer { try? FileManager.default.removeItem(at: url) }
    let report = PartialTranscriptionReport()
    let text = try await PartialTranscriptionReport.$current.withValue(report) {
      try await transcribe(url, rejections: 1)
    }
    #expect(!text.isEmpty)
    #expect(report.failedChunks.count == 1)
    #expect(FileManager.default.fileExists(atPath: url.path))
  }

  @Test("A complete transcription reports nothing")
  func completeIsNotPartial() async throws {
    let url = try makeRecording()
    defer { try? FileManager.default.removeItem(at: url) }
    let report = PartialTranscriptionReport()
    _ = try await PartialTranscriptionReport.$current.withValue(report) {
      try await transcribe(url, rejections: 0)
    }
    #expect(!report.isPartial)
  }

  @Test("requiringComplete turns a gap into an error, so streaming and Dictate Live fall back")
  func requiringCompleteThrows() async throws {
    let url = try makeRecording()
    defer { try? FileManager.default.removeItem(at: url) }
    await #expect(throws: ChunkedTranscriptionError.self) {
      _ = try await PartialTranscriptionReport.requiringComplete {
        try await transcribe(url, rejections: 1)
      }
    }
  }
}

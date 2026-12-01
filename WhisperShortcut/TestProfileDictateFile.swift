//
//  TestProfileDictateFile.swift
//  WhisperShortcut
//
//  Test profile only (`--dictate-audio-file`): a stand-in for the microphone recorder. Starting
//  Dictate from the status menu "records" this WAV and stops right away, so the unchanged Dictate
//  pipeline (`performTranscription`, cleanup, clipboard, history) runs on it end to end.
//

import Foundation

final class FileDictationRecorder: NSObject, DictationAudioRecording {
  weak var delegate: AudioRecorderDelegate?
  var onLevelSample: ((Float) -> Void)?
  /// Stop is immediate: no tail delay.
  var hasRecentlyBeenSilent: Bool { true }
  private(set) var lastRecordingWasSilent = false
  private(set) var lastPeakPowerDb: Float = -10

  private let source: URL

  init(path: String) {
    source = URL(fileURLWithPath: path)
  }

  func startRecording() {
    DebugLogger.log("TEST-DICTATE-FILE: using \(source.lastPathComponent)")
    // A real recording lands in the Documents directory and the pipeline may delete it, so it
    // gets a copy, never the original.
    let documents =
      FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
      ?? FileManager.default.temporaryDirectory
    let copy = documents.appendingPathComponent("recording_\(Date().timeIntervalSince1970).wav")
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      do {
        try FileManager.default.copyItem(at: self.source, to: copy)
      } catch {
        self.delegate?.audioRecorderDidFailWithError(error)
        return
      }
      self.delegate?.audioRecorderDidBeginRecording()
      // Behave as if a recording of the file just stopped.
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
        self?.delegate?.audioRecorderDidFinishRecording(audioURL: copy)
      }
    }
  }

  @discardableResult
  func stopRecording() -> Bool { false }

  func cleanup() {}
}

import AVFoundation
import Foundation

protocol AudioRecorderDelegate: AnyObject {
  func audioRecorderDidFinishRecording(audioURL: URL)
  func audioRecorderDidFailWithError(_ error: Error)
  /// Recording actually started (mic permission granted and record() succeeded).
  func audioRecorderDidBeginRecording()
}

/// Common surface of the Dictate recorders so MenuBarController can hold either the
/// classic single-file recorder (`AudioRecorder`) or the chunk-capable
/// `ChunkedDictateRecorder` behind `AppConstants.useChunkedDictateRecorder`.
protocol DictationAudioRecording: AnyObject {
  var delegate: AudioRecorderDelegate? { get set }
  var onLevelSample: ((Float) -> Void)? { get set }
  var hasRecentlyBeenSilent: Bool { get }
  var lastRecordingWasSilent: Bool { get }
  /// Peak average power in dB of the last completed recording (−160…0).
  var lastPeakPowerDb: Float { get }
  func startRecording()
  /// Returns false when nothing was recording (permission dialog still up, or already idle).
  @discardableResult
  func stopRecording() -> Bool
  func cleanup()
}

class AudioRecorder: NSObject, DictationAudioRecording {
  weak var delegate: AudioRecorderDelegate?

  private var audioRecorder: MicrophoneRecorder?
  private var recordingURL: URL?

  private var meteringTimer: Timer?
  private var peakPowerDuringRecording: Float = -160
  private static let silenceThresholdDB: Float = -45

  /// Metering runs at 20 Hz to drive the live level bars in the recording indicator.
  private static let meteringInterval: TimeInterval = 0.05
  /// The silence-tail logic below was tuned for a 0.2s sample cadence, so it only
  /// consumes every 4th metering sample (0.05s × 4 = 0.2s).
  private static let silenceSampleDecimation = 4
  private var meteringTickCount = 0

  /// Called on the main thread with every metering sample (~20 Hz), passing the current
  /// average power in dB (-160…0). Used to animate the recording indicator's level bars.
  var onLevelSample: ((Float) -> Void)?

  /// Rolling pair of the two most recent decimated meter samples (older, newer). At the
  /// effective 0.2s cadence this covers roughly the last 400 ms — enough to tell if the user
  /// paused before pressing Stop, so the caller can skip the tail-capture delay.
  private var lastTwoMeterSamples: (Float, Float) = (-160, -160)
  private var meterSampleCount: Int = 0

  /// Whether the last completed recording contained only silence (no speech detected).
  private(set) var lastRecordingWasSilent: Bool = false
  private(set) var lastPeakPowerDb: Float = -160

  /// Same generation as `ChunkedDictateRecorder`: a stop while the first microphone prompt is
  /// still up must drop the later permission callback, or `beginRecording` turns the mic on
  /// after the app has already gone back to idle.
  private var startGeneration = 0

  /// True when at least 2 meter samples have landed and both were below the silence
  /// threshold — i.e., the user wasn't speaking in the moment before pressing Stop.
  /// Callers use this to skip the audio-tail capture delay when there's no tail to catch.
  var hasRecentlyBeenSilent: Bool {
    meterSampleCount >= 2
      && lastTwoMeterSamples.0 < Self.silenceThresholdDB
      && lastTwoMeterSamples.1 < Self.silenceThresholdDB
  }

  // MARK: - Constants
  private enum Constants {
    static let sampleRate: Double = 24000.0  // 24kHz to match realtime API requirements
    static let numberOfChannels = 1  // Mono
    static let bitDepth = 16
    static let errorDomain = "WhisperShortcut"
    static let permissionDeniedCode = 1001
    static let recordingFailedCode = 1002
    static let recordingUnsuccessfulCode = 1003
    static let emptyFileCode = 1004
  }

  override init() {
    super.init()
    DebugLogger.logAudio("🎵 AUDIO: AudioRecorder init called")
    setupAudioSession()
  }

  private func setupAudioSession() {
    // Note: On macOS, AVAudioSession is not available (it's an iOS/tvOS API).
    // AVAudioRecorder handles audio setup automatically on macOS, so no manual
    // session configuration is needed. This method is kept for consistency with
    // the initialization pattern and potential future cross-platform support.
  }

  func startRecording() {
    startGeneration += 1
    let generation = startGeneration
    // Request microphone permission first
    requestMicrophonePermission { [weak self] granted in
      guard let self, self.startGeneration == generation else {
        DebugLogger.logAudio("AUDIO: Ignoring microphone permission — the recording start was cancelled")
        return
      }
      if granted {
        self.beginRecording()
      } else {
        let error = NSError(
          domain: Constants.errorDomain, code: Constants.permissionDeniedCode,
          userInfo: [
            NSLocalizedDescriptionKey: String(localized: "Microphone permission denied")
          ])
        self.delegate?.audioRecorderDidFailWithError(error)
      }
    }
  }

  private func requestMicrophonePermission(completion: @escaping (Bool) -> Void) {
    // Check current microphone authorization status
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .authorized:

      completion(true)

    case .notDetermined:

      AVCaptureDevice.requestAccess(for: .audio) { granted in
        DispatchQueue.main.async {
          if granted {

            completion(true)
          } else {

            completion(false)
          }
        }
      }

    case .denied, .restricted:
      DebugLogger.logWarning("Microphone permission denied or restricted")
      completion(false)

    @unknown default:

      completion(false)
    }
  }

  private func beginRecording() {
    // Create temporary file for recording in app's container
    let documentsPath =
      FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
      ?? FileManager.default.temporaryDirectory
    let audioFilename = documentsPath.appendingPathComponent(
      "recording_\(Date().timeIntervalSince1970).wav")
    recordingURL = audioFilename

    // Audio settings optimized for speech recognition
    let settings: [String: Any] = [
      AVFormatIDKey: Int(kAudioFormatLinearPCM),
      AVSampleRateKey: Constants.sampleRate,
      AVNumberOfChannelsKey: Constants.numberOfChannels,
      AVLinearPCMBitDepthKey: Constants.bitDepth,
      AVLinearPCMIsFloatKey: false,
      AVLinearPCMIsBigEndianKey: false,
      AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
    ]

    do {
      // On macOS, AVAudioRecorder handles audio session setup automatically

      audioRecorder = try MicrophoneRecorderFactory.make(url: audioFilename, settings: settings)
      audioRecorder?.delegate = self
      peakPowerDuringRecording = -160
      lastTwoMeterSamples = (-160, -160)
      meterSampleCount = 0
      meteringTickCount = 0
      lastRecordingWasSilent = false

      guard audioRecorder?.record() ?? false else {
        throw NSError(
          domain: Constants.errorDomain, code: Constants.recordingFailedCode,
          userInfo: [
            NSLocalizedDescriptionKey: String(localized: "Failed to start recording")
          ])
      }
      SleepAssertion.begin(.dictation)
      delegate?.audioRecorderDidBeginRecording()
      meteringTimer = Timer.scheduledTimer(
        withTimeInterval: Self.meteringInterval, repeats: true
      ) { [weak self] _ in
        self?.sampleMetering()
      }
    } catch {
      delegate?.audioRecorderDidFailWithError(error)
    }
  }

  private func sampleMetering() {
    guard let recorder = audioRecorder, recorder.isRecording else { return }
    recorder.updateMeters()
    let power = recorder.averagePower(forChannel: 0)
    if power > peakPowerDuringRecording { peakPowerDuringRecording = power }
    onLevelSample?(power)
    meteringTickCount += 1
    if meteringTickCount % Self.silenceSampleDecimation == 0 {
      lastTwoMeterSamples = (lastTwoMeterSamples.1, power)
      meterSampleCount += 1
    }
  }

  @discardableResult
  func stopRecording() -> Bool {
    SleepAssertion.end(.dictation)
    startGeneration += 1
    meteringTimer?.invalidate()
    meteringTimer = nil

    guard let recorder = audioRecorder, recorder.isRecording else { return false }

    lastRecordingWasSilent = peakPowerDuringRecording < Self.silenceThresholdDB
    lastPeakPowerDb = peakPowerDuringRecording
    DebugLogger.logAudio("AUDIO: Recording peak \(String(format: "%.1f", peakPowerDuringRecording)) dB, threshold \(Self.silenceThresholdDB) dB, silent=\(lastRecordingWasSilent)")

    recorder.stop()
    return true
  }

  func cleanup() {
    SleepAssertion.end(.dictation)
    startGeneration += 1
    meteringTimer?.invalidate()
    meteringTimer = nil
    audioRecorder?.stop()
    audioRecorder = nil

    // Clean up temporary recording files
    if let url = recordingURL {
      try? FileManager.default.removeItem(at: url)
    }
    recordingURL = nil
  }
}

// MARK: - MicrophoneRecorderDelegate
extension AudioRecorder: MicrophoneRecorderDelegate {
  func microphoneRecorderDidFinishRecording(_ recorder: MicrophoneRecorder, successfully flag: Bool) {
    // Store URL before cleanup
    let url = recordingURL

    // Delay cleanup to allow CoreAudio to finish I/O cycle and prevent "Abandoning I/O cycle" errors
    // This gives CoreAudio time to complete its reconfiguration before we release the recorder.
    // Identity-check before clearing: if a new recording was started during the 100ms window,
    // self.audioRecorder will already point to the new instance — niling it would strand the
    // new recording in a state where stopRecording() silently returns and the app gets stuck.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self, weak recorder] in
      guard let self else { return }
      if self.audioRecorder === recorder {
        self.audioRecorder = nil
        DebugLogger.logAudio("🎵 AUDIO: AudioRecorder cleaned up after delay")
      } else {
        DebugLogger.logAudio("🎵 AUDIO: Skipping deferred cleanup — recorder was replaced by a new recording")
      }
    }

    // stopRecording already released this when the user stopped. A finish that arrives without
    // that call (the recorder died on its own) still has to drop it. A newer recording that
    // already replaced this recorder keeps its own token.
    if audioRecorder === recorder || audioRecorder == nil {
      SleepAssertion.end(.dictation)
    }
    if flag, let url = url {

      // Verify the file has content
      do {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let fileSize = attributes[.size] as? Int64 ?? 0
        DebugLogger.logDebug("Audio file size check - fileSize: \(fileSize), isEmpty: \(fileSize == 0)")
        if fileSize > 0 {
          delegate?.audioRecorderDidFinishRecording(audioURL: url)
        } else {
          let error = NSError(
            domain: Constants.errorDomain, code: Constants.emptyFileCode,
            userInfo: [
              NSLocalizedDescriptionKey: String(localized: "Recording file is empty")
            ])
          delegate?.audioRecorderDidFailWithError(error)
        }
      } catch {

        delegate?.audioRecorderDidFailWithError(error)
      }
    } else {
      let error = NSError(
        domain: Constants.errorDomain, code: Constants.recordingUnsuccessfulCode,
        userInfo: [
          NSLocalizedDescriptionKey: String(localized: "Recording finished unsuccessfully")
        ])
      delegate?.audioRecorderDidFailWithError(error)
    }
  }

  func microphoneRecorderEncodeErrorDidOccur(_ recorder: MicrophoneRecorder, error: Error?) {
    if audioRecorder === recorder || audioRecorder == nil {
      SleepAssertion.end(.dictation)
    }
    if let error = error {

      delegate?.audioRecorderDidFailWithError(error)
    }
  }
}

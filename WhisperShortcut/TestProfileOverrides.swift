//
//  TestProfileOverrides.swift
//  WhisperShortcut
//
//  Launch arguments that put a test profile into states this Mac cannot produce on demand (the 🌐
//  key in conflict, the microphone denied, a download at 40 %, a full disk, an Intel Mac …), so
//  every screen of the onboarding and Settings can be looked at and screenshotted
//  (`scripts/ui-catalogue.sh`). Parsed once. Outside a test profile (`TestProfile.isActive` false)
//  every one of these arguments is ignored: `current` is `.none` and no reader changes behaviour.
//
//  Arguments (each optional):
//    --onboarding-step <id>      open the Welcome Tour on that step. Dictation-only path: mode,
//                                globe, language, permissions, download, test, done.
//                                Full path: full-setup, full-permissions, full-try, full-done.
//    --dictation-only on|off     the mode at launch, Welcome Tour closed (Settings, status menu).
//    --settings-tab <tab>        open Settings on that tab at launch (general, dictate, meetings, permissions, about).
//    --settings-section <id>     scroll that Settings tab so the `SettingSectionID` raw value is at the top
//                                (e.g. meetings.speakers). Agents screenshot the window and cannot scroll it.
//    --ask-settings <section>    press Ask in Chat for that `SettingSectionID` raw value at launch.
//    --globe free|emoji|input|dictation   what macOS does with the 🌐 key.
//    --mic not-determined|denied|granted
//    --accessibility missing|denied|granted
//    --download not-started|running:<percent>|finished|failed   a stub, never a real download.
//    --disk-full                 the download's free-space check fails.
//    --language-needs-pick       the Mac's language is one the offline model cannot transcribe.
//    --intel                     Live is unavailable (Intel Mac).
//    --recording-running         a recording is running: switching the mode is refused.
//    --audio-file <path>         the try-it panel transcribes this WAV instead of recording.
//    --live-audio-file <path>    Dictate Live runs from this WAV into a text view (no microphone,
//                                no Accessibility). Absolute path only, same rule as --audio-file.
//    --dictate-audio-file <path> plain Dictate (status menu "Dictate") runs the normal pipeline on this
//                                WAV instead of the microphone: transcription, cleanup, clipboard,
//                                history. Absolute path only.
//    --import-settings-file <path> Settings → General → Data & Reset opens the import preview for
//                                this settings file, as if picked in the Open panel. Absolute path only.
//    --glossary-terms "<a;b;c>"  the Glossary at launch: these terms, separated by `;`, one per line.
//    --sample-results            one invented dictation, Prompt answer and Read Aloud, so
//                                Report a Problem… has all three.
//

import Foundation

struct TestProfileOverrides: Equatable {

  enum OnboardingStep: Equatable {
    case modeChoice
    case dictationOnly(DictationOnlyStep)
    case full(WelcomeStep)
  }

  enum Download: Equatable {
    case notStarted
    case running(percent: Int)
    case finished
    case failed
  }

  var onboardingStep: OnboardingStep?
  var dictationOnlyMode: Bool?
  var settingsTab: SettingsTab?
  /// `SettingSectionID` raw value to scroll to when Settings opens, or nil. Ignored outside a test profile.
  var settingsSection: String?
  var askSettingsSection: String?
  var globeKey: GlobeKeyUsage?
  var microphone: PermissionStatus?
  var accessibility: PermissionStatus?
  var download: Download?
  var diskFull = false
  var languageNeedsPick = false
  var intelMac = false
  var recordingRunning = false
  var audioFile: String?
  /// Absolute path of a WAV Dictate Live should play, or nil. Ignored outside a test profile.
  var liveAudioFile: String?
  /// Absolute path of a WAV plain Dictate should use instead of the microphone, or nil. Ignored outside a test profile.
  var dictateAudioFile: String?
  /// Absolute path of a settings file whose import preview opens with Data & Reset, or nil. Ignored outside a test profile.
  var importSettingsFile: String?
  /// Terms the Glossary starts with (trimmed, empties dropped), or nil. Ignored outside a test profile.
  var glossaryTerms: [String]?
  /// Seed one result per feature for the report window. Ignored outside a test profile.
  var sampleResults = false

  static let none = TestProfileOverrides()

  var isEmpty: Bool { self == .none }

  /// The overrides of this process. Read once; `.none` unless this process is a test profile.
  static let current = parse(
    arguments: ProcessInfo.processInfo.arguments, profileActive: TestProfile.isActive)

  /// Pure, so a test can prove that a normal launch ignores every argument.
  static func parse(arguments: [String], profileActive: Bool) -> TestProfileOverrides {
    guard profileActive else { return .none }
    var result = TestProfileOverrides()
    func value(_ flag: String) -> String? {
      guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { return nil }
      return arguments[index + 1]
    }

    if let id = value("--onboarding-step") { result.onboardingStep = onboardingStep(id) }
    if let mode = value("--dictation-only") { result.dictationOnlyMode = mode == "on" ? true : (mode == "off" ? false : nil) }
    result.askSettingsSection = value("--ask-settings")
    switch value("--settings-tab") {
    case "general": result.settingsTab = .general
    case "dictate": result.settingsTab = .speechToText
    case "meetings": result.settingsTab = .meetings
    case "permissions": result.settingsTab = .permissions
    case "about": result.settingsTab = .about
    default: break
    }
    result.settingsSection = value("--settings-section")
    switch value("--globe") {
    case "free": result.globeKey = .doNothing
    case "emoji": result.globeKey = .emojiAndSymbols
    case "input": result.globeKey = .changeInputSource
    case "dictation": result.globeKey = .startDictation
    default: break
    }
    result.microphone = permission(value("--mic"))
    result.accessibility = permission(value("--accessibility"))
    if let download = value("--download") {
      switch download {
      case "not-started": result.download = .notStarted
      case "finished": result.download = .finished
      case "failed": result.download = .failed
      default:
        if download.hasPrefix("running:"), let percent = Int(download.dropFirst("running:".count)) {
          result.download = .running(percent: min(99, max(0, percent)))
        }
      }
    }
    result.diskFull = arguments.contains("--disk-full")
    result.languageNeedsPick = arguments.contains("--language-needs-pick")
    result.intelMac = arguments.contains("--intel")
    result.recordingRunning = arguments.contains("--recording-running")
    result.audioFile = value("--audio-file").flatMap { $0.hasPrefix("/") ? $0 : nil }
    result.liveAudioFile = value("--live-audio-file").flatMap { $0.hasPrefix("/") ? $0 : nil }
    result.dictateAudioFile = value("--dictate-audio-file").flatMap { $0.hasPrefix("/") ? $0 : nil }
    result.importSettingsFile = value("--import-settings-file").flatMap { $0.hasPrefix("/") ? $0 : nil }
    result.glossaryTerms = value("--glossary-terms").map(glossaryTerms)
    result.sampleResults = arguments.contains("--sample-results")
    return result
  }

  /// `"a; b;c"` → `["a","b","c"]`.
  static func glossaryTerms(_ raw: String) -> [String] {
    raw.split(separator: ";").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
  }

  private static func permission(_ raw: String?) -> PermissionStatus? {
    switch raw {
    case "granted": return .granted
    case "denied": return .denied
    case "not-determined", "missing": return .notDetermined
    default: return nil
    }
  }

  private static func onboardingStep(_ id: String) -> OnboardingStep? {
    switch id {
    case "mode": return .modeChoice
    case "globe": return .dictationOnly(.globeKey)
    case "language": return .dictationOnly(.language)
    case "permissions": return .dictationOnly(.permissions)
    case "download": return .dictationOnly(.download)
    case "test": return .dictationOnly(.test)
    case "done": return .dictationOnly(.done)
    case "full-setup": return .full(.dictationSetup)
    case "full-permissions": return .full(.permissions)
    case "full-try": return .full(.tryIt)
    case "full-done": return .full(.done)
    default: return nil
    }
  }

  // MARK: - Launch

  /// The Mac languages `DictationOnlyDefaults.apply` sees: with `--language-needs-pick` one the
  /// offline model does not transcribe, so the language step asks for an explicit pick.
  var preferredLanguages: [String] {
    languageNeedsPick ? ["ja-JP"] : Locale.preferredLanguages
  }

  /// Writes the start state the arguments ask for, before the launch decides between the Welcome
  /// Tour and Settings. Only ever called in a test profile (its own container).
  @MainActor
  static func applyAtLaunch() {
    let overrides = current
    guard TestProfile.isActive, !overrides.isEmpty else { return }
    let defaults = UserDefaults.standard
    if overrides.sampleResults {
      // The dictation is stamped now, so the window opens on it; the other two sit behind
      // "Report Something Else".
      let now = Date()
      TranscriptionHistoryStore.shared.record(
        "Ich sehe diese Session noch nicht auf dem Handy. Woran liegt das?", mode: "Dictation",
        transcriptionModel: "gemini-3.1-flash-lite", transcriptionModelName: "Gemini 3.1 Flash-Lite",
        glossaryEchoRemoved: [])
      LastResultStore.shared.recordPrompt(.init(
        ts: now.addingTimeInterval(-120), instruction: "Fasse das in zwei Sätzen zusammen",
        selectedText: "Der Termin am Donnerstag verschiebt sich auf nächste Woche.",
        response: "Der Termin am Donnerstag fällt aus. Er findet nächste Woche statt.",
        model: "gemini-3.5-flash", provider: "Gemini", hadScreenshot: false))
      LastResultStore.shared.recordReadAloud(.init(
        ts: now.addingTimeInterval(-30), text: "Die Besprechung beginnt um 14 Uhr im Raum 3.",
        model: "gemini-3.5-flash-tts", voice: "Kore"))
    }
    func enterDictationOnly() {
      defaults.set(true, forKey: UserDefaultsKeys.dictationOnlyMode)
      _ = DictationOnlyDefaults.apply(preferredLanguages: overrides.preferredLanguages)
    }
    switch overrides.onboardingStep {
    case .modeChoice:
      defaults.set(false, forKey: UserDefaultsKeys.hasCompletedOnboarding)
      defaults.set(WelcomeStep.intro.rawValue, forKey: UserDefaultsKeys.onboardingCurrentStep)
    case .dictationOnly(let step):
      enterDictationOnly()
      defaults.set(false, forKey: UserDefaultsKeys.hasCompletedOnboarding)
      defaults.set(step.rawValue, forKey: UserDefaultsKeys.onboardingCurrentStep)
    case .full(let step):
      defaults.set(false, forKey: UserDefaultsKeys.dictationOnlyMode)
      defaults.set(false, forKey: UserDefaultsKeys.hasCompletedOnboarding)
      defaults.set(step.rawValue, forKey: UserDefaultsKeys.onboardingCurrentStep)
    case nil:
      break
    }
    if let mode = overrides.dictationOnlyMode {
      if mode { enterDictationOnly() } else { defaults.set(false, forKey: UserDefaultsKeys.dictationOnlyMode) }
      if overrides.onboardingStep == nil {
        // A fresh install that has finished onboarding: it must not be pinned to the old ⌘-digit
        // shortcuts (ShortcutConfigManager pins installs that completed onboarding), or Settings
        // shows ⌘1 while the Welcome Tour's last screen says control + option + 1.
        if !defaults.bool(forKey: "shortcut_defaults_ctrl_option_v1") {
          defaults.set(true, forKey: "shortcut_defaults_ctrl_option_v1")
        }
        defaults.set(true, forKey: UserDefaultsKeys.hasCompletedOnboarding)
      }
    }
    if let terms = overrides.glossaryTerms {
      SystemPromptsStore.shared.updateSection(
        .whisperGlossary, content: terms.joined(separator: "\n"), source: .settings)
      DebugLogger.log("TEST-PROFILE: glossary set (\(terms.count) terms)")
    }
    DebugLogger.log("TEST-PROFILE: overrides applied \(overrides)")
  }

  /// After launch: Settings on the requested tab.
  @MainActor
  static func openRequestedWindow() {
    guard TestProfile.isActive else { return }
    // `running:<n>` means a download is under way, as after "Dictation only" was chosen: start the
    // stub, so Settings, the status menu and the dictation popup see it running.
    if case .running? = current.download, current.onboardingStep == nil {
      DictationOnlyFlow.startDownloadEarly()
    }
    if let raw = current.askSettingsSection, let section = SettingSectionID(rawValue: raw) {
      DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
        MainActor.assumeIsolated { SettingsChatHandoff.ask(section: section, localizedTitle: raw) }
      }
    }
    guard let tab = current.settingsTab else { return }
    SettingsManager.shared.showSettings(tab: tab)
  }

  // MARK: - Download stub

  /// The pretend download a profile runs instead of a real one when `--download` is given: it
  /// starts at the given percent and advances one percent every two seconds.
  final class DownloadStub: @unchecked Sendable {
    static let shared = DownloadStub()
    private let lock = NSLock()
    private var finished = false

    var isFinished: Bool {
      lock.lock(); defer { lock.unlock() }
      return finished
    }

    func markFinished() {
      lock.lock(); finished = true; lock.unlock()
    }
  }

  /// Availability of an offline model as the stub reports it, nil when no stub is active.
  static func stubbedModelAvailability() -> Bool? {
    guard let download = current.download else { return nil }
    return download == .finished || DownloadStub.shared.isFinished
  }

  /// Runs the pretend download. `report` receives 0…1. Throws like the real one would.
  static func runStubDownload(report: @escaping @MainActor (Double) -> Void) async throws {
    guard let download = current.download else { return }
    switch download {
    case .finished:
      return
    case .notStarted:
      // Nothing runs: the screen keeps its Download button.
      throw CancellationError()
    case .failed:
      await report(0.12)
      try await Task.sleep(nanoseconds: 1_500_000_000)
      throw URLError(.networkConnectionLost)
    case .running(let percent):
      var current = percent
      while current < 100 {
        await report(Double(current) / 100)
        try await Task.sleep(nanoseconds: 2_000_000_000)
        current += 1
      }
      DownloadStub.shared.markFinished()
    }
  }
}

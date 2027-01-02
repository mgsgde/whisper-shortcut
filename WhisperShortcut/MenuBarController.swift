import Cocoa
import Foundation
import HotKey
import SwiftUI
import AVFoundation
import Carbon.HIToolbox  // IsSecureEventInputEnabled: Dictate Live never pastes into a password field

class MenuBarController: NSObject {

  // MARK: - Constants
  private enum Constants {
    static let audioTailCaptureDelay: TimeInterval = 0.2  // Delay to capture audio tail and prevent cut-off sentences
  }

  /// Identifies status-menu rows. `NSMenuItem.tag` is the only handle AppKit gives us for
  /// finding an item again after creation, so the creation site in `createMenu()` and the
  /// refresh site in `refreshMenu(_:)` used to be linked by nothing but matching integer
  /// literals. Naming them makes that link something the compiler checks.
  ///
  /// Raw values are the historical tags, kept as-is: they are persisted nowhere, but leaving
  /// them unchanged keeps this a pure rename. Internal so the setup allow-list can be tested.
  enum MenuTag: Int, CaseIterable {
    case status = 100
    case dictate = 101
    case dictatePrompt = 102
    case settings = 103
    case chat = 110
    case stop = 111
    case stopSeparator = 112
    case screenshot = 113
    case readAloud = 114
    case readAloudPrompt = 134
    case rate = 115
    case copyLastTranscription = 117
    case recentTranscriptions = 118
    case sendFeedback = 119
    case transcribeCancelledRecording = 120
    case runAgainWithoutTemplate = 131
    case liveDictate = 132
    case liveMeeting = 133
    case addToGlossary = 121
    case finishSetup = 122
    case finishSetupSeparator = 126
    case retryMeetingTranscription = 127
    case showMeetingAudio = 128
    case welcomeTour = 129
    case aiAppProposals = 130
    case aiAppProposalsSeparator = 137
    case chatSeparator = 135
    case quit = 136
    /// "Check for Updates…". Absent from the App Store build; the row is still named so
    /// dictation-only can show it with Settings and Quit.
    case updates = 138
    /// "Microphone" submenu, same choice as Settings ▸ Dictate ▸ Microphone.
    case microphone = 139
    /// "Improve Setup…". No shortcut. Hidden with the Chat row.
    case improveSetup = 140
    /// "Paste Last Dictation". Direct download only. Hidden while history is empty.
    case pasteLastDictation = 141
  }

  /// Rows that stay in the status menu until onboarding is finished. Everything else would only
  /// lead to "API Key Required". Quit has a tag so this can name it; Check for Updates and the
  /// daily-build switcher stay untagged and are hidden with the other non-matches.
  static func visibleDuringSetup(_ tag: MenuTag) -> Bool {
    switch tag {
    case .status, .finishSetup, .finishSetupSeparator, .settings, .quit:
      return true
    default:
      return false
    }
  }

  /// Display time for the benign "No speech detected" info popup — long enough to read,
  /// far shorter than the persistent error-popup duration.
  private static let noSpeechInfoDuration: TimeInterval = 4
  /// At or below this peak a recording is digital zero, not a quiet room (quiet speech sits
  /// between −100 and the −45 dB silence gate).
  private static let digitalSilenceThresholdDb: Float = -100
  /// Shorter taps can end before the first meter sample, leaving the −160 dB initial peak.
  private static let digitalSilenceMinDurationMs = 2000

  // MARK: - Single Source of Truth
  private var appState: AppState = .idle {
    didSet {
      DebugLogger.logDebug("APPSTATE: \(oldValue) -> \(appState) (mainThread=\(Thread.isMainThread))")
      #if !APP_STORE && canImport(Sparkle)
      UpdaterService.setAppBusy(appState != .idle)
      #endif
      // Edges only: chunk-pipeline states move processing → processing and must not restart
      // the clock that `processingMs` on cancel/deadline signals reads (queue #8).
      let wasProcessing = oldValue.isNonTTSProcessing
      let isProcessing = appState.isNonTTSProcessing
      if isProcessing, !wasProcessing {
        ContextLogger.shared.noteProcessingStart()
      } else if wasProcessing, !isProcessing {
        ContextLogger.shared.noteProcessingStart(nil)
      }
      updateUI()
      updateRecordingIndicator()

      // Auto-reset feedback states after their duration
      feedbackResetTask?.cancel()
      if case .feedback(let feedbackMode) = appState {
        feedbackResetTask = Task { [weak self] in
          try? await Task.sleep(nanoseconds: UInt64(feedbackMode.duration * 1_000_000_000))
          await MainActor.run {
            guard let self, case .feedback = self.appState else { return }
            self.appState = self.appState.finish()
          }
        }
      }
    }
  }

  // MARK: - UI Components
  private var statusItem: NSStatusItem?
  /// `updateUI` defers the menu rebuild to the next turn and coalesces repeats on this flag,
  /// so the recording pill is ordered front before the status menu is rebuilt.
  private var menuRefreshScheduled = false
  /// Rows the unfinished-setup gate hid, so it puts back exactly those once (and no others).
  private var hiddenBySetupGate: [NSMenuItem] = []
  /// Cached eligibility for the Improve Setup dot. Menu refresh only reads this.
  private var improveNudgeVisible = false
  private var improveNudgeTask: Task<Void, Never>?
  private var blinkTimer: Timer?
  private var feedbackResetTask: Task<Void, Never>?

  // MARK: - Services (Injected Dependencies)
  private let audioRecorder: DictationAudioRecording
  private let speechService: SpeechService
  private let clipboardManager: ClipboardManager
  private let shortcuts: Shortcuts
  private let fnDictationToggle = FnDictationToggle()
  private let reviewPrompter: ReviewPrompter
  
  // MARK: - State Tracking (Prevent Race Conditions)

  /// One recording, from the shortcut press until its audio is handed to a `VoiceJob` (or
  /// discarded). Its fields used to be eight loose properties, and each start path reset a
  /// different subset of them — the quick-action fields only for a prompt outside a meeting — so a
  /// flag from one recording could carry into the next. A recording now starts from a fresh value
  /// (`beginAudioCapture`) and ends by dropping it (`audioRecorderDidFinishRecording`, the fail and
  /// cancel paths). Same shape as `VoiceJob` on the processing side (refactor ledger R52).
  struct RecordingIntent {
    /// Identifies this recording, so Fn can end only the one it started.
    let id = UUID()
    enum Target: Equatable {
      case mode(AppState.RecordingMode)
      case meetingSegment(MeetingSegment)
    }
    let target: Target
    let startedAt = Date()
    /// Whether anyone has spoken lately, for the pill's "Still recording".
    var speechWatch = RecordingSpeechWatch()
    /// False while mic permission is still pending. `.recording` / the meeting segment is entered
    /// only from `audioRecorderDidBeginRecording`, so a second shortcut press during the system
    /// prompt cannot strand the app (D6).
    var captureStarted = false
    /// Set when the user hits ✕ on the indicator (or discards an Fn dictation): the finished audio
    /// is thrown away instead of processed.
    var discardOnFinish = false
    /// Dictate Live: pieces go to the cursor while the user speaks (`liveDictationSession`).
    var isLiveDictation = false
    /// Ties this recording's model returns together. Nil for a live meeting, whose chunks must
    /// not land in a dictation's report. Streaming and live pieces read it while the user talks.
    var traceJobID: UUID?
    /// Set by the first stop press (before the tail delay). Until the recorder delivers the audio a
    /// further press must not stop again: the recorder answers "nothing running", which used to
    /// reset the app to idle while the finished audio was still on its way, and the audio was then
    /// dropped silently.
    var stopRequested = false
    /// Set once per prompt recording so Escape, or stopping, does not bring the list back.
    var quickActionsOffered = false
    /// A repeating Return must not launch the quick action twice before the recording stops.
    var quickActionRan = false
    /// Quick-action instruction, held until the recording's file URL exists, then keyed by that
    /// URL (`finishedPromptInputs`) so a retry sends the same text.
    var quickActionInstruction: String?
    /// The quick action is an edit (fix, rewrite, shorten, format, translate), so with nothing
    /// selected there is nothing for it to act on.
    var isEditQuickAction = false
    /// Dictate Prompt: the selection captured for THIS recording (nil in screenshot-selection mode,
    /// where the selection lives in the screenshot). Set when the intent is created, so it can
    /// never be lost to the copy finishing after a short recording — the job awaits it.
    var promptSelection: DictatePromptSelectionCapture?
    /// Template whose shortcut started this Dictate Prompt recording. Nil for Dictate, a meeting
    /// segment, the generic Dictate Prompt shortcut, or when no template was passed in.
    /// Resolved here so a later edit of the template cannot swap it. A screenshot-selection model
    /// still binds it: the template turn does not use the screenshot.
    var boundTemplate: DictationTemplate?
    /// Usable templates the generic template shortcut offers on the card, in list order.
    /// Empty for a template's own shortcut and for Dictate Prompt, so that card stays as it is.
    var templateChoices: [DictationTemplate] = []
    /// Tab switches the bound template off for this recording. The instructions are sent only
    /// while this stays true.
    var templateEnabled = true
    /// Read Aloud Prompt: the Dictate Prompt result is spoken, not copied or pasted.
    var speakResult = false

    /// Whether audio the recorder just delivered belongs to this intent. A started capture does;
    /// so does one the user discarded before the mic came up (Fn+key, indicator ✕), because
    /// `discardOnFinish` is only ever set by stopping this very recording. A new recording that is
    /// still waiting for mic permission has neither and must not take the audio.
    var ownsFinishedAudio: Bool { captureStarted || discardOnFinish }

    var pendingMode: AppState.RecordingMode? {
      if case .mode(let mode) = target, !captureStarted { return mode }
      return nil
    }
    var pendingSegment: MeetingSegment? {
      if case .meetingSegment(let segment) = target, !captureStarted { return segment }
      return nil
    }
  }
  private var recording: RecordingIntent?
  /// The mode a recording will enter once the recorder confirms capture; nil once it has.
  private var pendingRecordingMode: AppState.RecordingMode? { recording?.pendingMode }
  /// Same for a live-meeting segment: `beginMeetingSegment` waits until the recorder starts.
  private var pendingMeetingSegment: MeetingSegment? { recording?.pendingSegment }

  /// Per-recording streaming session (slice 2 of plans/active/streaming-dictate.md).
  /// Non-nil only while a Dictate recording on a cloud STT model (Gemini/OpenAI/xAI) is
  /// active/processing; prompt recordings, offline Whisper, and self-hosted endpoints
  /// leave it nil (single-shot path).
  private var dictateStreamingSession: DictateStreamingSession?
  /// Dictate Live (plans/active/live-dictate-insert.md): non-nil from the start of a live recording
  /// until its last piece is inserted or it is discarded. Its pieces are the recorder's rotated
  /// chunks, cut at every short pause.
  private var liveDictationSession: LiveDictationSession? {
    didSet {
      #if !APP_STORE && canImport(Sparkle)
      // Sparkle must not pop its window (and take focus) while pieces are being inserted.
      let active = liveDictationSession != nil
      guard active != (oldValue != nil) else { return }
      UpdaterService.setDictateLiveActive(active)
      if !active { Task { @MainActor in UpdaterService.shared.showDeferredUpdateIfAny() } }
      #endif
    }
  }
  /// Bundle id of the app the current live dictation inserts into.
  private var liveTargetBundleId: String?
  /// What the previous live dictation ended with, while nothing has moved the caret since.
  private var lastLiveInsertion: LiveDictation.LastInsertion?
  private var lastInsertionEventMonitor: Any?
  private var lastInsertionActivationObserver: NSObjectProtocol?
  private var lastInsertionArmedAt = Date.distantFuture
  /// The recording Fn started, so Fn only ever ends that one — never one another shortcut began, even
  /// of the same kind.
  private var fnStartedRecordingID: UUID?
  /// The clipboard from before the current Dictate Live recording, when "Restore clipboard" is on.
  /// Put back at the end and on every cancel, since every piece passed through the clipboard.
  private var liveClipboardSnapshot: ClipboardSnapshot?
  /// True once a piece of the running Dictate Live session went in through the pasteboard. Pieces
  /// typed into Chromium never touch it, so with no such piece there is nothing of ours to clear.
  private var livePiecesUsedPasteboard = false
  /// The punctuation mode of the current Dictate Live recording, fixed at its start like Dictate.
  private var livePunctuationMode: PunctuationMode = .automatic
  /// Token timings exist only for Parakeet. Fixed at session start with `livePunctuationMode`.
  /// False for a cloud model, which is also why the drift measurement is skipped.
  private var liveTimedMarks = true
  /// The Dictate or Dictate Prompt job currently being processed, outside a live
  /// meeting. Cancelling cancels its task and clears this, which is how a late-arriving result (or
  /// a late cancellation tail) is recognised as belonging to a superseded job and dropped instead of
  /// being pasted out of idle or finishing a recording the user has started since. See `VoiceJob`.
  private var currentJob: VoiceJob?

  /// Creates the job for a finished recording, makes it current, and runs `work` on the main actor.
  private func startVoiceJob(
    mode: AppState.RecordingMode, audioURL: URL, isAudioFileImport: Bool = false,
    _ work: @escaping @MainActor (VoiceJob) async -> Void
  ) {
    let job = VoiceJob(mode: mode, audioURL: audioURL, isAudioFileImport: isAudioFileImport)
    currentJob = job
    job.run { await work(job) }
  }

  /// True when `job` has been cancelled or replaced. Meeting segments pass nil: they are never
  /// superseded this way.
  private func isSuperseded(_ job: VoiceJob?) -> Bool {
    guard let job else { return false }
    return currentJob !== job
  }
  private var processedAudioURLs: Set<URL> = []
  /// What a finished Dictate Prompt recording ran with, keyed by its audio URL. Outlives the
  /// `RecordingIntent`: a retry sends the same quick-action text (and the silence precheck lets it
  /// through), edits the same selection instead of re-reading a pasteboard that has moved on,
  /// and applies the same template.
  private struct FinishedPromptInputs {
    var quickActionInstruction: String?
    var isEditQuickAction = false
    var selection: DictatePromptSelectionCapture?
    /// Template instructions captured with the recording, so a retry replaces the system prompt
    /// the same way the first attempt did.
    var templateInstruction: String?
    /// `displayName` of that template, for the replay menu item. Nil when no template was bound.
    var templateName: String?
    var templateID: UUID?
    /// Silence flag of this recording. The recorder's flag belongs to the latest recording, so a
    /// retry after a newer one must not read it.
    var recordingWasSilent = false
    /// Read Aloud Prompt: a retry speaks the result again instead of pasting it.
    var speakResult = false
  }
  private var finishedPromptInputs: [URL: FinishedPromptInputs] = [:]
  /// App Store build + local model only (no synthetic ⌘C there): the pasteboard `changeCount` the
  /// last Dictate Prompt took its clipboard decision on. Starts at launch, so whatever was on the
  /// pasteboard before the app started never counts as a selection.
  private var lastConsumedPromptClipboardChangeCount = NSPasteboard.general.changeCount

  /// Owns Read Aloud playback: the audio graph, the chunk queue, and when an utterance is done.
  /// `appState` and `ttsDidStop` stay here — the session reports its lifecycle through these
  /// callbacks rather than mutating the app's source of truth (same contract as `LiveMeetingSession`).
  private lazy var ttsPlayback = TTSPlaybackSession(
    onPlaybackStarted: { [weak self] in
      guard let self else { return }
      PopupNotificationWindow.dismissProcessing()
      self.appState = .speaking
    },
    onPlaybackCompleted: { [weak self] in
      guard let self else { return }
      self.readAloudRequestIsOpen = false
      NotificationCenter.default.post(name: .ttsDidStop, object: nil)
      // Only flip to completion feedback while still `.speaking` — the user may have started a
      // recording during playback, whose state must not be clobbered. The feedback state
      // auto-resets to idle via the `appState` didSet.
      if case .speaking = self.appState {
        self.appState = self.appState.showSuccess(String(localized: "Audio playback completed"))
      } else {
        // A dictation during playback already moved `appState` on, so no state change will
        // repaint the pill — without this the finished transport stays on screen at 100 %.
        self.updateRecordingIndicator()
      }
    },
    onFailure: { [weak self] error in
      guard let self else { return }
      self.finishReadAloudSession(cancelNetworkWork: false, transitionToIdle: false)
      self.presentError(
        shortTitle: SpeechErrorFormatter.shortStatusForUser(error),
        message: SpeechErrorFormatter.formatForUser(error), dismissProcessingFirst: false)
    },
    onBufferingChanged: { isBuffering in
      RecordingIndicatorManager.shared.updateBuffering(isBuffering)
    },
    onProgress: { position, duration, received in
      RecordingIndicatorManager.shared.updateProgress(position: position, duration: duration, received: received)
    })

  // MARK: - Configuration
  private var currentConfig: ShortcutConfig

  // MARK: - Chunk Progress Tracking
  private var chunkStatuses: [ChunkStatus] = []

  // MARK: - Live Meeting
  /// Owns the whole live-meeting session: transcript file, chunk pipeline, rolling-summary policy.
  /// Created once and reused across meetings. `appState` stays here — the session reports its
  /// lifecycle through the callbacks below rather than mutating the app's source of truth.
  private lazy var liveMeeting = LiveMeetingSession(
    transcribeChunk: { [unowned self] url in
      try await self.transcribeMeetingChunk(url, diarizationPrompt: true)
    },
    cleanUpAudioFile: { [weak self] url in self?.cleanupAudioFile(at: url) },
    appStateIsRecordingMeeting: { [weak self] in self?.appState.recordingMode == .liveMeeting },
    onStopping: { [weak self] in
      guard let self else { return }
      self.meetingIsFinishing = true
      self.updateUI()
    },
    onFinished: { [weak self] in
      guard let self else { return }
      self.meetingIsFinishing = false
      self.appState = self.appState.finish()
    },
    onBacklogChanged: { [weak self] in
      guard let self, let menu = self.statusItem?.menu else { return }
      self.updateMeetingBacklogItems(menu)
    },
    transcribeChunkPlain: { [unowned self] url in
      try await self.transcribeMeetingChunk(url, diarizationPrompt: false)
    },
    speakerLabeler: MeetingSpeakerLabeler())

  /// True when live meeting is active (recording or stopping with pending chunks).
  private var isLiveMeetingActive: Bool {
    appState.recordingMode == .liveMeeting || liveMeeting.isRecording
  }

  /// Offers Live Meeting when a call app holds the microphone. A sidecar detects too, so the
  /// hint can be tried without touching the user's instance. The controller is not itself on the
  /// main actor; the monitor is, and it is only created from the main thread.
  private lazy var meetingCallMonitor: MeetingCallMonitor = MainActor.assumeIsolated {
    MeetingCallMonitor(
      isSuppressed: { [weak self] in
        guard let self else { return true }
        // `isEnabled`, not `blocks`: that logs, and this runs every tick.
        return self.isLiveMeetingActive || self.appState != .idle || DictationOnlyMode.isEnabled
      },
      onDetect: { @MainActor [weak self] name in
        MeetingCallHint.show(appName: name) { [weak self] in
          self?.startNewLiveMeeting()
        }
      })
  }

  /// True between the stop request and the session actually finishing: the recorder has stopped but
  /// the last chunk is still being transcribed. `appState` is still `.recording(.liveMeeting)` in that
  /// window (the session owns when the meeting is over), so this is what keeps the menu bar honest.
  private var meetingIsFinishing = false

  // MARK: - Meeting Segment (parallel action during live meeting)
  /// When non-nil, an action is running in parallel with the live meeting.
  private var activeMeetingSegment: MeetingSegment?
  /// True once the active segment has stopped recording and its result is being produced. A segment
  /// deliberately leaves `appState` alone (the meeting owns it), so its phase is tracked here — it is
  /// what lets the menu bar show 🔴 while you speak and ⏳ while the text is on its way.
  private var meetingSegmentIsProcessing = false

  /// Starts a segment's lifecycle and repaints, so the icon and the pill show the dictation rather
  /// than the meeting underneath it. Repainting is explicit here because a segment never touches
  /// `appState`, and `appState`'s `didSet` is what normally drives the UI.
  private func beginMeetingSegment(_ segment: MeetingSegment) {
    activeMeetingSegment = segment
    meetingSegmentIsProcessing = false
    updateUI()
    updateRecordingIndicator()
  }

  /// Marks the segment as past its recording phase: the pill becomes a spinner, the icon becomes ⏳.
  private func markMeetingSegmentProcessing() {
    guard activeMeetingSegment != nil else { return }
    meetingSegmentIsProcessing = true
    updateUI()
    updateRecordingIndicator()
  }

  /// Ends the segment's lifecycle and repaints. Every exit path (delivered, cancelled, failed) has to
  /// clear both flags and refresh the UI; going through one method is what keeps them in step.
  private func clearMeetingSegment() {
    activeMeetingSegment = nil
    meetingSegmentIsProcessing = false
    updateUI()
    updateRecordingIndicator()
  }

  /// What the menu bar and the floating pill show. Normally `appState`, with two exceptions — both
  /// because a live meeting holds `appState` for its entire duration, which used to make everything
  /// happening *inside* the meeting invisible:
  ///
  /// - a Dictate / Dictate Prompt segment: you could be dictating with the icon still showing 📝 and
  ///   no pill at all, so nothing on screen said which of the two recordings the next Stop would end;
  /// - the stop drain: `appState` stays `.recording(.liveMeeting)` until the last chunk is
  ///   transcribed, so the menu bar claimed "recording" for seconds after the meeting was stopped.
  private var presentedState: AppState {
    if let segment = activeMeetingSegment {
      switch (segment, meetingSegmentIsProcessing) {
      case (.dictation, false): return .recording(.transcription)
      case (.dictation, true): return .processing(.transcribing)
      case (.prompt, false): return .recording(.prompt)
      case (.prompt, true): return .processing(.prompting)
      }
    }
    if meetingIsFinishing { return .processing(.transcribing) }
    return appState
  }

  /// Menu status row and tooltip. Spells out that the meeting keeps running underneath a segment —
  /// the icon alone would read as "the meeting stopped and I am dictating instead".
  private var presentedStatusText: String {
    if let segment = activeMeetingSegment {
      if meetingSegmentIsProcessing {
        return String(localized: "⏳ Processing — meeting still recording")
      }
      return segment == .dictation
        ? String(localized: "\(presentedState.icon) Dictating — meeting still recording")
        : String(localized: "\(presentedState.icon) Recording Dictate Prompt — meeting still recording")
    }
    if meetingIsFinishing { return String(localized: "⏳ Finishing meeting — saving the last seconds…") }
    return appState.statusText
  }

  /// True when TTS is running in any phase: .ttsProcessing or chunked phases with TTS context. Derived from AppState only.
  private var isTTSRunning: Bool { appState.isTTSPipelineProcessing }

  init(
    audioRecorder: DictationAudioRecording = TestProfileOverrides.current.dictateAudioFile.map {
      FileDictationRecorder(path: $0) as DictationAudioRecording
    } ?? (AppConstants.useChunkedDictateRecorder
      ? ChunkedDictateRecorder() as DictationAudioRecording : AudioRecorder() as DictationAudioRecording),
    speechService: SpeechService? = nil,
    clipboardManager: ClipboardManager = ClipboardManager(),
    shortcuts: Shortcuts = Shortcuts()
  ) {
    self.audioRecorder = audioRecorder
    self.clipboardManager = clipboardManager
    self.shortcuts = shortcuts
    self.reviewPrompter = ReviewPrompter.shared
    self.currentConfig = ShortcutConfigManager.shared.loadConfiguration()

    // Initialize speech service with clipboard manager
    self.speechService = speechService ?? SpeechService(clipboardManager: clipboardManager)

    super.init()

    ProblemReport.candidatesProvider = { [weak self] in
      self?.reportCandidates() ?? []
    }

    setupMenuBar()
    setupDelegates()
    setupNotifications()
    loadModelConfiguration()
    // After setup, so a crash or force-quit cannot leave patient audio past the next launch.
    // `applicationWillTerminate` only runs on a normal quit.
    removeLeftoverTemplateRecordings()
    LeftoverDictationRecordings.removeFromOwnContainer(startedBefore: Date())

    Task.detached(priority: .utility) {
      QuickActionStore.shared.refresh()
    }

    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
      // "Dictation only" never opens the chat, so the window is not built in the background.
      guard !DictationOnlyMode.isEnabled else { return }
      ChatWindowManager.shared.preWarm()
    }
    scheduleImproveNudgeRefresh(after: ImproveNudge.launchDelay)
  }

  // MARK: - Setup
  private func setupMenuBar() {
    statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    guard let statusItem = statusItem else { return }

    // Initial setup. `updateUI` just below replaces this; the guard keeps a missing-setup
    // warning's tooltip from being overwritten in the meantime.
    if let button = statusItem.button {
      applyCurrentAppearance(to: button)
      if !missingSetupWarningActive {
        button.toolTip = appState.tooltip
      }
      applyProfileTooltip(to: button)
    }

    // Create menu. The delegate fires pending review/support prompts on open (menuWillOpen).
    let menu = createMenu()
    menu.delegate = self
    statusItem.menu = menu
    updateUI()
  }

  private func createMenu() -> NSMenu {
    let menu = NSMenu()
    menu.showsStateColumn = false

    // Status item
    let statusMenuItem = NSMenuItem(title: appState.statusText, action: nil, keyEquivalent: "")
    statusMenuItem.tag = MenuTag.status.rawValue
    menu.addItem(statusMenuItem)

    menu.addItem(NSMenuItem.separator())

    let finishSetupItem = createMenuItem(
      "Finish setup…", action: #selector(showWelcomeTour), tag: .finishSetup)
    menu.addItem(finishSetupItem)
    let finishSetupSeparator = NSMenuItem.separator()
    finishSetupSeparator.tag = MenuTag.finishSetupSeparator.rawValue
    menu.addItem(finishSetupSeparator)

    // Changes an AI app proposed over MCP; hidden while nothing waits.
    let proposalsItem = createMenuItem(
      "Review Changes from AI Apps…", action: #selector(showAIAppProposals), tag: .aiAppProposals)
    proposalsItem.isHidden = true
    menu.addItem(proposalsItem)
    let proposalsSeparator = NSMenuItem.separator()
    proposalsSeparator.tag = MenuTag.aiAppProposalsSeparator.rawValue
    proposalsSeparator.isHidden = true
    menu.addItem(proposalsSeparator)

    // Central stop button — visible only when any operation is active
    let stopItem = createMenuItem("Stop", action: #selector(stopCurrentOperation), tag: .stop)
    menu.addItem(stopItem)
    let stopSeparator = NSMenuItem.separator()
    stopSeparator.tag = MenuTag.stopSeparator.rawValue
    menu.addItem(stopSeparator)

    // Recording actions with keyboard shortcuts. Read Aloud and Glossary are selection-based (⌘C needs
    // Accessibility) and absent from the App Store build.
    for row in Self.actionRows {
      menu.addItem(makeItem(row))
    }
    // Live meeting sits with the other recording actions: it starts a recording, and it is the
    // only way into a meeting without opening the chat window first. No key equivalent — the
    // meeting hotkey is configurable elsewhere and a second binding would fight it. The title
    // flips between start / resume / stop in `refreshMenu`.
    menu.addItem(
      createMenuItem(
        "Start Meeting Transcription", action: #selector(toggleLiveMeeting), tag: .liveMeeting))
    // A recording that already exists (phone memo, dictaphone) instead of one made now. Untagged
    // like the separators: hidden by the setup gate and back afterwards, no row of its own.
    menu.addItem(
      createMenuItem("Transcribe Audio File…", action: #selector(transcribeAudioFile)))
    // Which microphone the rows above record from. In the menu as well as in Settings, because
    // that is where people look when the wrong mic is live. Filled on every menu open.
    let microphoneItem = createMenuItem("Microphone", action: nil, tag: .microphone)
    microphoneItem.submenu = NSMenu()
    menu.addItem(microphoneItem)
    menu.addItem(NSMenuItem.separator())

    // Recovering a dictation result. Both rows hide themselves while the history is empty, so a
    // fresh install doesn't show two dead entries.
    menu.addItem(
      createMenuItem(
        "Copy Last Transcription", action: #selector(copyLastTranscription),
        tag: .copyLastTranscription))
    #if !APP_STORE
    menu.addItem(makePasteLastDictationItem())
    #endif
    let recentItem = createMenuItem(
      "Recent Transcriptions", action: nil, tag: .recentTranscriptions)
    recentItem.submenu = NSMenu()
    menu.addItem(recentItem)
    // Only present after a cancellation, so it reads as an undo for the action just taken
    // rather than a permanent row nobody has a use for.
    menu.addItem(
      createMenuItem(
        "Transcribe Cancelled Recording", action: #selector(transcribeCancelledRecording),
        tag: .transcribeCancelledRecording))
    // Only present for a few minutes after a template shaped a dictation, so the same audio can
    // be run through the ordinary system prompt. Hidden until that copy exists.
    let runAgainItem = createMenuItem(
      "Run Again Without Template", action: #selector(runAgainWithoutTemplate),
      tag: .runAgainWithoutTemplate)
    runAgainItem.isHidden = true
    menu.addItem(runAgainItem)
    // Only present while a meeting has audio that failed to transcribe (e.g. recorded offline).
    // Holding ⌥ swaps it for the folder the audio is kept in.
    menu.addItem(
      createMenuItem(
        "Retry Meeting Transcription", action: #selector(retryMeetingTranscription),
        tag: .retryMeetingTranscription))
    let showMeetingAudioItem = createMenuItem(
      "Show Untranscribed Meeting Audio", action: #selector(showMeetingAudioInFinder),
      tag: .showMeetingAudio)
    showMeetingAudioItem.isAlternate = true
    showMeetingAudioItem.keyEquivalentModifierMask = .option
    menu.addItem(showMeetingAudioItem)

    menu.addItem(NSMenuItem.separator())

    // Chat window, then Improve. Improve has no shortcut: it opens Chat and runs /improve.
    menu.addItem(makeItem(Self.chatRow))
    menu.addItem(
      createMenuItem(
        "Improve Setup…", action: #selector(openImproveSetup), tag: .improveSetup))

    let chatSeparator = NSMenuItem.separator()
    chatSeparator.tag = MenuTag.chatSeparator.rawValue
    menu.addItem(chatSeparator)

    // Settings and quit.
    // Use a neutral selector and clear image explicitly to avoid AppKit
    // auto-decoration that can reserve an icon column for this row.
    let configureItem = makeItem(Self.settingsRow)
    configureItem.image = nil
    menu.addItem(configureItem)

    // Permanent way back into the tour once setup is done. While it is incomplete the
    // "Finish setup…" row at the top opens the same window, so this one hides then.
    menu.addItem(
      createMenuItem("Welcome Tour…", action: #selector(showWelcomeTour), tag: .welcomeTour))

    #if !APP_STORE && canImport(Sparkle)
    // The macOS convention is an app-menu "Check for Updates…"; a menu bar app's status menu is
    // its app menu. The switch and channel picker stay in Settings → General → Updates.
    menu.addItem(
      createMenuItem("Check for Updates…", action: #selector(checkForUpdates), tag: .updates))
    #endif

    // One report window for every kind of feedback. Always visible: with no recent result it
    // opens on general feedback.
    menu.addItem(
      createMenuItem("Report a Problem…", action: #selector(reportLastResult), tag: .sendFeedback))

    #if APP_STORE
    // App Store build only: the direct build never sends people to the App Store
    // (Magnus, 2026-11-03).
    menu.addItem(
      createMenuItem("Rate WhisperShortcut", action: #selector(rateApp), tag: .rate))
    #endif
    // Only on Magnus's Mac: the daily Dev build and the /Applications release swap with one click.
    // Users never see it, because the other bundle does not exist for them (`target` is nil).
    if let target = DailyInstanceSwitcher.target {
      let switchItem = NSMenuItem(
        title: target.title, action: #selector(switchDailyInstance), keyEquivalent: "")
      switchItem.target = self
      switchItem.toolTip = AppConstants.isDailyDevInstance
        ? "Quit this Dev build and open the installed release"
        : "Quit the release and open the Dev build that follows main"
      menu.addItem(switchItem)
    }
    menu.addItem(
      createMenuItem("Quit WhisperShortcut", action: #selector(quitApp), keyEquivalent: "q", tag: .quit))

    return menu
  }

  /// `action` is optional so submenu parents (which do nothing when clicked) share this path.
  private func createMenuItem(
    _ title: LocalizedStringResource, action: Selector?, keyEquivalent: String = "", tag: MenuTag? = nil
  ) -> NSMenuItem {
    let item = NSMenuItem(title: String(localized: title), action: action, keyEquivalent: keyEquivalent)
    item.target = self
    item.tag = tag?.rawValue ?? 0
    return item
  }

  /// A row of the status menu that shows a configurable shortcut. `mode` is set for the rows whose
  /// title flips to `stopTitle` while `availability(mode) == .stop`.
  private struct ModeRow {
    let tag: MenuTag
    let title: LocalizedStringResource
    let stopTitle: LocalizedStringResource?
    let action: Selector
    let shortcut: KeyPath<ShortcutConfig, ShortcutDefinition>
    let mode: ModeAction?
  }

  /// Dictate … Glossary in menu order (same order as before the table existed).
  /// Chat and Settings are separate rows further down: Settings is titled "Settings…", and
  /// putting them here would move them above Copy Last Transcription.
  private static let actionRows: [ModeRow] = {
    var rows = [
      ModeRow(
        tag: .dictate, title: ShortcutAction.dictate.localizedTitle, stopTitle: "Stop Dictate",
        action: #selector(toggleTranscription), shortcut: ShortcutAction.dictate.keyPath,
        mode: .dictate),
      ModeRow(
        tag: .dictatePrompt, title: ShortcutAction.dictatePrompt.localizedTitle, stopTitle: "Stop Dictate Prompt",
        action: #selector(togglePrompting as (MenuBarController) -> () -> Void),
        shortcut: ShortcutAction.dictatePrompt.keyPath,
        mode: .dictatePrompt),
      ModeRow(
        tag: .screenshot, title: ShortcutAction.screenshot.localizedTitle, stopTitle: nil,
        action: #selector(takeScreenshot), shortcut: ShortcutAction.screenshot.keyPath, mode: nil),
    ]
    // `readAloudFromMenu` is compiled out of the App Store target, so a runtime
    // `isInThisBuild` check would not compile there. The condition is the same one.
    #if !APP_STORE
    rows.append(
      ModeRow(
        tag: .readAloud, title: ShortcutAction.readAloud.localizedTitle, stopTitle: "Stop Read Aloud",
        action: #selector(readAloudFromMenu), shortcut: ShortcutAction.readAloud.keyPath,
        mode: .readAloudSelection))
    rows.append(
      ModeRow(
        tag: .readAloudPrompt, title: ShortcutAction.readAloudPrompt.localizedTitle, stopTitle: nil,
        action: #selector(readAloudPromptFromMenu), shortcut: ShortcutAction.readAloudPrompt.keyPath,
        mode: nil))
    #endif
    // Not a `ShortcutAction`: the assistant list never named Glossary. The menu title is
    // "Add Selection to Glossary", not "Add to Glossary".
    #if !APP_STORE
    rows.append(
      ModeRow(
        tag: .addToGlossary, title: "Add Selection to Glossary", stopTitle: nil,
        action: #selector(addSelectionToGlossary), shortcut: \.addToGlossary, mode: nil))
    // Pastes at the cursor while recording, so not in the App Store build either. Sits right
    // under Dictate: both start dictation, the order `StatusMenuRow` and its tests expect.
    rows.insert(
      ModeRow(
        tag: .liveDictate, title: "Dictate Live", stopTitle: nil,
        action: #selector(toggleLiveDictation), shortcut: \.liveDictate, mode: nil),
      at: 1)
    #endif
    return rows
  }()

  private static let chatRow = ModeRow(
    tag: .chat, title: "Chat", stopTitle: nil,
    action: #selector(openChatWindow), shortcut: \.openChat, mode: nil)
  private static let settingsRow = ModeRow(
    tag: .settings, title: "Settings…", stopTitle: nil,
    action: #selector(openConfigurationPanel), shortcut: \.openSettings, mode: nil)

  private func makeItem(_ row: ModeRow) -> NSMenuItem {
    let item = NSMenuItem(title: String(localized: row.title), action: row.action, keyEquivalent: "")
    item.target = self
    item.tag = row.tag.rawValue
    let shortcut = currentConfig[keyPath: row.shortcut]
    if shortcut.isEnabled {
      let keyChar = StatusMenuTitle.keyEquivalentCharacter(for: shortcut.key)
      if !keyChar.isEmpty {
        item.keyEquivalent = keyChar
        item.keyEquivalentModifierMask = shortcut.modifiers
      }
    }
    item.title = StatusMenuTitle.render(
      base: String(localized: row.title), isEnabled: shortcut.isEnabled, keyEquivalent: item.keyEquivalent,
      display: shortcut.displayString)
    return item
  }

  @objc private func showWelcomeTour() {
    WelcomeWindowController.shared.show()
  }

  #if !APP_STORE && canImport(Sparkle)
  @MainActor @objc private func checkForUpdates() {
    UpdaterService.shared.checkForUpdates()
  }
  #endif

  private func setupDelegates() {
    audioRecorder.delegate = self
    shortcuts.delegate = self
    fnDictationToggle.delegate = self
    speechService.chunkProgressDelegate = self

    // Floating recording indicator (bottom-center pill with live level bars)
    audioRecorder.onLevelSample = { dB in
      RecordingIndicatorManager.shared.updateLevel(dB: dB)
    }

    // Streaming Dictate: route rotated-out chunks into the per-recording session (nil for
    // prompt recordings and non-cloud STT models — the callbacks are then no-ops).
    if let chunkedRecorder = audioRecorder as? ChunkedDictateRecorder {
      chunkedRecorder.onChunkFinalized = { [weak self] url, index, isSilent in
        self?.deliverDictationChunk(url: url, index: index, isSilent: isSilent, isFinal: false)
      }
      chunkedRecorder.onFinalChunk = { [weak self] url, index, isSilent in
        self?.deliverDictationChunk(url: url, index: index, isSilent: isSilent, isFinal: true)
      }
    }
    // Dictate Live holds pieces while another app is in front; try again when one comes forward.
    // A no-op without a live session.
    // The short wait lets the app put focus back into its text field before ⌘V; the paste itself
    // checks the target again.
    _ = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
    ) { [weak self] _ in
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
        self?.liveDictationSession?.retryHeld()
      }
    }
    RecordingIndicatorManager.shared.onCancel = { [weak self] in
      self?.handleIndicatorCancel()
    }
    RecordingIndicatorManager.shared.onConfirm = { [weak self] in
      self?.handleIndicatorConfirm()
    }
    RecordingIndicatorManager.shared.onTogglePause = { [weak self] in
      self?.toggleReadAloudPause()
    }
    RecordingIndicatorManager.shared.onCycleSpeed = { [weak self] in
      self?.cycleReadAloudSpeed()
    }
    RecordingIndicatorManager.shared.onSkip = { [weak self] seconds in
      self?.ttsPlayback.skip(by: seconds)
    }
    RecordingIndicatorManager.shared.onSeek = { [weak self] seconds in
      self?.ttsPlayback.seek(to: seconds)
    }
    RecordingIndicatorManager.shared.onQuickAction = { [weak self] index in
      self?.runQuickAction(at: index)
    }
    RecordingIndicatorManager.shared.onTemplateToggled = { [weak self] enabled in
      self?.recording?.templateEnabled = enabled
      DebugLogger.log("DICTATION-TEMPLATE: \(enabled ? "on" : "off") for this recording")
    }
    RecordingIndicatorManager.shared.onTemplateChoice = { [weak self] index in
      guard let choices = self?.recording?.templateChoices, choices.indices.contains(index) else { return }
      self?.recording?.boundTemplate = choices[index]
      self?.recording?.templateEnabled = true
      DebugLogger.log("DICTATION-TEMPLATE: \(choices[index].displayName)")
    }
    RecordingIndicatorManager.shared.onTypedPrompt = { [weak self] text in
      self?.runPromptInstruction(text, source: "typed")
    }
  }

  // MARK: - Recording Indicator

  /// Label for the recording pill. Prompt keeps its own word; Dictate Live says "Live" once that
  /// flag is set, and every other recording mode uses its own `pillLabel`.
  private func recordingPillLabel(for mode: AppState.RecordingMode) -> String {
    if mode == .prompt { return AppState.RecordingMode.prompt.pillLabel }
    if recording?.isLiveDictation == true { return String(localized: "Live") }
    return mode.pillLabel
  }

  /// Keeps the floating bottom-center pill in sync with `presentedState`. It shows the
  /// recording pill for Dictate / Dictate Prompt, and the compact processing spinner
  /// for both those flows (handed off from recording) and Read Aloud / TTS synthesis
  /// (summoned directly, since TTS has no recording phase). Once TTS hands off to
  /// playback the state is `.speaking` and the pill turns into the Read Aloud transport
  /// (stop / pause / speed) — a one-minute utterance is nothing the user should have to
  /// hunt through the menu bar to silence. On success (and every other state) it hides
  /// immediately — lingering UI would cover the user's work.
  ///
  /// The meeting itself stays pill-less: it runs for an hour, and a permanent pill over the user's
  /// work is not feedback but furniture. A Dictate / Dictate Prompt segment *inside* a meeting does
  /// show it, via `presentedState` — it is as short-lived as any other dictation, and it was the one
  /// recording in the app with no on-screen trace at all.
  private func updateRecordingIndicator() {
    let indicator = RecordingIndicatorManager.shared
    // A segment's transcription is deliberately non-cancellable (cancelling would reach into the
    // meeting's own chunk pipeline), and the processing pill's single control is "Cancel processing".
    // So the pill leaves with the recording phase rather than staying on screen as a dead button;
    // the menu bar reports the remaining wait.
    if activeMeetingSegment != nil, meetingSegmentIsProcessing {
      dismissQuickActions()
      indicator.hide()
      return
    }
    switch presentedState {
    case .recording(.prompt):
      offerQuickActionsIfNeeded()
      indicator.showRecording(label: recordingPillLabel(for: .prompt), pending: false)
    case .recording(let mode) where mode != .liveMeeting:
      dismissQuickActions()
      indicator.showRecording(label: recordingPillLabel(for: mode), pending: false)
    case .processing(let mode):
      dismissQuickActions()
      // TTS has no recording phase, so summon the processing pill directly;
      // Dictate / Dictate Prompt already have it on screen from recording.
      // The meeting's stop drain is not summoned either — the menu bar and the meeting bar
      // report it, and a pill for it would appear over whatever the user turned to next.
      let summon = mode.isTTSContext
      indicator.showProcessing(summonIfNeeded: summon, label: mode.pillLabel)
    default:
      dismissQuickActions()
      // `.speaking` is the normal case here, but audio can also still be playing under a
      // later state: `.speaking` is not busy, so a dictation may start and finish while the
      // utterance runs on — the transport comes back once the pill is free again.
      if ttsPlayback.isPlaying {
        indicator.showSpeaking(isPaused: ttsPlayback.isPaused, speed: ReadAloudPreferences.speed)
        indicator.updateProgress(
          position: ttsPlayback.position, duration: ttsPlayback.duration, received: ttsPlayback.received)
      } else if recording != nil && recording?.captureStarted == false {
        // A start is still waiting on the microphone. A feedback → idle transition in that gap
        // used to hide the pill the press had just shown.
      } else {
        indicator.hide()
      }
    }
  }

  /// ⏸ / ▶ on the Read Aloud pill.
  private func toggleReadAloudPause() {
    guard ttsPlayback.isPlaying else { return }
    if ttsPlayback.isPaused { ttsPlayback.resume() } else { ttsPlayback.pause() }
    updateRecordingIndicator()
  }

  /// Speed button on the Read Aloud pill: steps to the next rate and keeps it as the new
  /// Settings → Read Aloud default, so the choice sticks for the next utterance too.
  private func cycleReadAloudSpeed() {
    let next = ReadAloudPreferences.speed.next
    UserDefaults.standard.set(next.rawValue, forKey: UserDefaultsKeys.readAloudSpeed)
    ttsPlayback.setSpeed(next)
    updateRecordingIndicator()
  }

  /// ✕ on the indicator: discard an active recording, or cancel in-flight processing.
  private func handleIndicatorCancel() {
    if appState.isRecording || pendingRecordingMode != nil || pendingMeetingSegment != nil {
      dismissQuickActions()
      DebugLogger.log("AUDIO: Recording discarded via indicator ✕")
      RecordingIndicatorManager.shared.hide()
      if audioRecorder.stopRecording() {
        recording?.discardOnFinish = true
      } else {
        cancelPendingRecordingStart()
        if case .recording = appState { appState = appState.finish() }
        if activeMeetingSegment != nil { clearMeetingSegment() }
      }
      return
    }
    if isTranscriptionProcessing {
      cancelInFlightTranscription()
      return
    }
    if isTTSRunning {
      DebugLogger.log("TTS: Read Aloud synthesis cancelled via indicator ✕")
      finishReadAloudSession(userStopped: true)
      return
    }
    if ttsPlayback.isPlaying {
      DebugLogger.log("TTS: Read Aloud playback stopped via indicator ✕")
      finishReadAloudSession(cancelNetworkWork: !ttsPlayback.isStreamClosed, userStopped: true)
      return
    }
    if case .processing(.prompting) = appState {
      cancelInFlightPrompt()
      return
    }
  }

  /// ✓ on the indicator: same as the stop shortcut — finish recording and process.
  private func handleIndicatorConfirm() {
    guard appState.isRecording else { return }
    DebugLogger.log("AUDIO: Stop via indicator ✓ / ↩")
    stopPromptOrRunTyped()
  }

  // MARK: - Dictate Prompt quick actions

  /// Shows the cached list once per prompt recording. A prompt segment during a meeting gets
  /// the card too (a template is never bound there).
  private func offerQuickActionsIfNeeded() {
    guard recording?.quickActionsOffered == false else { return }
    recording?.quickActionsOffered = true
    let (actions, preselectIndex) = QuickActionStore.shared.forCard()
    let templateName = recording?.boundTemplate?.displayName
    guard !actions.isEmpty || templateName != nil else {
      DebugLogger.log("QUICK-ACTIONS: No entries — list stays hidden")
      return
    }
    if let bound = recording?.boundTemplate {
      // A quick action or typed instruction would replace the template, so the card offers
      // the template only — and the picker when the generic shortcut has more than one choice.
      // This is also the screenshot-selection card: a template turn does not show quick actions.
      // With no capture (screenshot-selection model) there is nothing to read: the template
      // formats what is said, so the card starts there instead of on "Reading selection…".
      let choices = recording?.templateChoices ?? []
      let offersChoice = choices.count > 1
      let index = choices.firstIndex { $0.id == bound.id } ?? 0
      let context: QuickActionContext = recording?.promptSelection == nil ? .nothingSelected : .reading
      RecordingIndicatorManager.shared.showQuickActions(
        [], context: context, templateName: bound.displayName,
        templateChoices: offersChoice ? choices.map(\.displayName) : [],
        templateChoiceIndex: offersChoice ? index : 0)
      DebugLogger.log("QUICK-ACTIONS: Template \(bound.displayName)")
      if let capture = recording?.promptSelection {
        observePromptSelection(capture)
      }
      return
    }
    // No capture means screenshot-selection mode: the model reads the selection off the screen.
    guard let capture = recording?.promptSelection else {
      RecordingIndicatorManager.shared.showQuickActions(
        actions, context: .screenshot, preselectIndex: preselectIndex)
      DebugLogger.log("QUICK-ACTIONS: Showing \(actions.count) entries (screenshot selection)")
      return
    }
    RecordingIndicatorManager.shared.showQuickActions(
      actions, context: .reading, templateName: templateName, preselectIndex: preselectIndex)
    DebugLogger.log("QUICK-ACTIONS: Showing \(actions.count) entries")
    observePromptSelection(capture)
  }

  /// Fills the card's selection line once the copy for this recording has settled.
  private func observePromptSelection(_ capture: DictatePromptSelectionCapture) {
    let fromClipboard = AppConstants.dictatePromptUsesScreenshotSelection
    Task { @MainActor [weak self] in
      let text = await capture.value()
      // The card takes key status when this returns, so the focused-field AX read must be over.
      await capture.waitForFieldRead()
      // A later recording has its own capture; this answer belongs to the one that asked.
      guard let self, self.recording?.promptSelection === capture else { return }
      RecordingIndicatorManager.shared.updateQuickActionContext(
        text.map { .selection(text: $0, fromClipboard: fromClipboard) }
          ?? (capture.ownAppWasFrontmost ? .nothingSelectedOwnWindow : .nothingSelected))
    }
  }

  private func dismissQuickActions() {
    RecordingIndicatorManager.shared.hideQuickActions()
  }

  /// ⌘2 again or ✓: text in the field runs as the instruction; an empty field stops the
  /// recording and the spoken instruction is used.
  private func stopPromptOrRunTyped() {
    let typed = RecordingIndicatorManager.shared.typedPrompt
    if !typed.isEmpty, recording?.quickActionRan == false {
      runPromptInstruction(typed, source: "typed")
      return
    }
    // The spoken instruction wins: the next card opens on the text field again.
    if recording?.quickActionsOffered == true, recording?.quickActionRan == false,
      recording?.boundTemplate == nil
    {
      QuickActionStore.recordUse(text: nil, fromEntry: false)
    }
    stopRecordingAfterTailDelay()
  }

  /// Stops the recording through the normal path and remembers the entry's text so
  /// `performPrompting` sends it instead of the audio.
  private func runQuickAction(at index: Int) {
    if !Thread.isMainThread {
      DispatchQueue.main.async { [weak self] in self?.runQuickAction(at: index) }
      return
    }
    let actions = RecordingIndicatorManager.shared.quickActions
    guard actions.indices.contains(index) else { return }
    runPromptInstruction(
      actions[index].text, source: "entry \(index + 1)",
      isEdit: actions[index].isEdit, fromQuickAction: true)
  }

  /// Shared by list entries and the "Type a prompt…" field: the text replaces the audio
  /// as the Dictate Prompt instruction.
  /// `isEdit`: a quick action that edits a selection. Free typed text never is — it may compose.
  private func runPromptInstruction(
    _ text: String, source: String, isEdit: Bool = false, fromQuickAction: Bool = false
  ) {
    guard recording?.quickActionRan == false else { return }
    let recordingPrompt = appState.recordingMode == .prompt || pendingRecordingMode == .prompt
      || (activeMeetingSegment == .prompt && !meetingSegmentIsProcessing)
    guard recordingPrompt else { return }
    recording?.quickActionRan = true
    recording?.quickActionInstruction = text
    recording?.isEditQuickAction = isEdit
    QuickActionStore.recordUse(text: text, fromEntry: fromQuickAction)
    if fromQuickAction {
      TelemetryService.shared.count(.quickPrompt, .used)
    }
    DebugLogger.log("QUICK-ACTIONS: Running \(source) (\(text.count) chars)")
    stopRecordingAfterTailDelay()
  }

  private func setupNotifications() {
    // The "Dictation only" switch is refused while something runs (`DictationOnlyMode.setEnabled`);
    // Settings and onboarding ask here. Read on the main thread, where `appState` lives.
    DictationOnlyMode.activityProvider = { [weak self] in
      guard let self else { return .idle }
      return DictationOnlyMode.Activity(
        meetingActive: self.isLiveMeetingActive, recording: self.appState.isRecording)
    }

    NotificationCenter.default.addObserver(
      forName: .improveDidRun, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.improveNudgeVisible = false
        if let menu = self.statusItem?.menu { self.refreshMenu(menu) }
      }
    }

    // "Dictation only" switched: show and hide the status-menu rows without rebuilding the menu.
    NotificationCenter.default.addObserver(
      forName: .dictationOnlyModeChanged, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, let menu = self.statusItem?.menu else { return }
        self.refreshMenu(menu)
        self.updateMeetingBacklogItems(menu)
      }
    }

    // A suggestion waiting for a decision shows as a dot on the idle icon and as a menu row.
    NotificationCenter.default.addObserver(
      forName: .mcpProposalsDidChange, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.updateMenuBarIcon()
        if let menu = self.statusItem?.menu { self.refreshMenu(menu) }
      }
    }

    // On-device Read Aloud holds audio back until it can play without running dry; the pill's
    // spinner becomes a progress ring for that wait. Posted on the main actor.
    NotificationCenter.default.addObserver(
      forName: .readAloudSynthesisProgress, object: nil, queue: .main
    ) { [weak self] note in
      guard let fraction = note.userInfo?["fraction"] as? Double else { return }
      MainActor.assumeIsolated {
        guard let self, self.isTTSRunning else { return }
        RecordingIndicatorManager.shared.updateProcessingProgress(fraction)
      }
    }

    // A finished meeting summary titles the meeting's chat session whether or not a chat
    // window is open. MeetingTitleService persists the title and posts .chatSessionTitleChanged
    // so an open chat copies it into memory before the next session save.
    NotificationCenter.default.addObserver(
      forName: .chatMeetingSummaryReady, object: nil, queue: .main
    ) { note in
      guard let stem = note.userInfo?["stem"] as? String,
        let summary = note.userInfo?["summary"] as? String,
        let sessionId = ChatSessionStore.shared.allSessions()
          .first(where: { $0.isMeeting && $0.meetingStem == stem })?.id
      else { return }
      MainActor.assumeIsolated {
        Task { await MeetingTitleService.generateAndPersistTitle(sessionId: sessionId, summary: summary) }
      }
    }

    // Listen for API key updates and shortcut changes
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(apiKeyUpdated),
      name: UserDefaults.didChangeNotification,
      object: nil
    )

    NotificationCenter.default.addObserver(
      self,
      selector: #selector(shortcutsChanged),
      name: .shortcutsChanged,
      object: nil
    )

    NotificationCenter.default.addObserver(
      self,
      selector: #selector(modelChanged),
      name: .modelChanged,
      object: nil
    )

    NotificationCenter.default.addObserver(
      self,
      selector: #selector(promptModelChanged),
      name: .promptModelChanged,
      object: nil
    )

    NotificationCenter.default.addObserver(
      self,
      selector: #selector(rateLimitWaiting(_:)),
      name: .rateLimitWaiting,
      object: nil
    )

    NotificationCenter.default.addObserver(
      self,
      selector: #selector(rateLimitResolved),
      name: .rateLimitResolved,
      object: nil
    )

    NotificationCenter.default.addObserver(
      self,
      selector: #selector(startNewLiveMeeting),
      name: .chatStartNewMeeting,
      object: nil
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(resumeLiveMeetingFromNotification),
      name: .chatResumeMeeting,
      object: nil
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(stopLiveMeetingFromNotification),
      name: .chatStopLiveMeeting,
      object: nil
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(endMeetingWithName(_:)),
      name: .chatEndMeetingWithName,
      object: nil
    )

    NotificationCenter.default.addObserver(
      self,
      selector: #selector(chatReadAloudWithNotification(_:)),
      name: .chatReadAloud,
      object: nil
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(chatReadAloudStopFromNotification),
      name: .chatReadAloudStop,
      object: nil
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(refreshLiveMeetingNotesOnDemand),
      name: .liveMeetingNotesRefreshRequested,
      object: nil
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(chatWindowVisibilityChanged(_:)),
      name: .chatWindowVisibilityChanged,
      object: nil
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(onboardingStatusDidChange),
      name: .onboardingStatusDidChange,
      object: nil
    )

    // Installed rather than posted as a notification because the caller has to *await* it: the meeting
    // chat cuts the pending audio chunk and waits for its transcript before sending a question about
    // the last few seconds. No-ops when no meeting is recording.
    LiveMeetingTranscriptStore.shared.pendingAudioFlush = { [weak self] in
      await self?.liveMeeting.flushPendingAudio()
    }

    MainActor.assumeIsolated { meetingCallMonitor.start() }
  }

  @objc private func onboardingStatusDidChange() {
    if let menu = statusItem?.menu { refreshMenu(menu) }
    updateMenuBarIcon()
  }

  @objc private func chatReadAloudStopFromNotification() {
    DispatchQueue.main.async { [weak self] in
      // Stop-only callback: if nothing is playing we're already idle, so the false return
      // from the helper is a harmless no-op.
      _ = self?.attemptReadAloudToggleOff()
    }
  }

  @objc private func chatReadAloudWithNotification(_ notification: Notification) {
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      let text = (notification.userInfo?[Notification.Name.chatReadAloudTextKey] as? String)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      guard !text.isEmpty else { return }
      // `readAloud(_:)` runs the same toggle-off check internally, so we don't repeat it here.
      self.readAloud(text)
    }
  }

  @objc private func endMeetingWithName(_ notification: Notification) {
    let name = (notification.userInfo?["meetingName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    let discard = notification.userInfo?["discard"] as? Bool ?? false
    DispatchQueue.main.async { [weak self] in
      self?.liveMeeting.end(preferredName: name, discard: discard)
    }
  }

  private func loadModelConfiguration() {
    // Load saved model preference and set it on the transcription service
    let selectedModel = TranscriptionModel.loadSelected()
    speechService.setModel(selectedModel)

    // Warm the selected offline model in the background so the first dictation does not wait for
    // the load. Deliberately does NOT download: deleting a model in Settings while it stays
    // selected is a legitimate way to reclaim gigabytes, and re-fetching it on the next launch
    // would make that impossible — the delete would silently undo itself.
    if selectedModel.isOffline, let offlineModelType = selectedModel.offlineModelType {
      prepareModelInBackground(ModelManager.shared, offlineModelType, label: "offline", reason: "launch", downloadIfMissing: false)
    }
    // Qwen3-ASR is on-device but not an `OfflineModelType`, so the branch above skips it.
    // Same call as selecting it, except launch must not download a model the user deleted.
    if selectedModel == .qwen3ASR, Qwen3ModelType.asr.isOfferable {
      prepareModelInBackground(
        Qwen3ModelManager.shared, Qwen3ModelType.asr, label: "Qwen3-ASR", reason: "launch",
        downloadIfMissing: false)
    }
    if let cohereType = selectedModel.cohereModelType, cohereType.isOfferable {
      prepareModelInBackground(
        CohereModelManager.shared, cohereType, label: "Cohere", reason: "launch",
        downloadIfMissing: false)
    }

    MLXModelPaths.removeRetiredWeights()
    let selectedPrompt = PromptModel.loadPromptModel(
      forKey: UserDefaultsKeys.selectedPromptModel,
      default: SettingsDefaults.selectedPromptModel)
    if let mlxType = selectedPrompt.localMLXModelType {
      // Not when the key-less fallback picked it: a fresh install has no key yet, and pulling
      // 2.3 GB before the user has even said whether they will add one is not our call. The
      // onboarding's offline path downloads it on purpose; otherwise the first use offers it.
      let keylessFallback = ModelSelectionReconciler.keylessOfflineFallback(
        key: UserDefaultsKeys.selectedPromptModel, current: selectedPrompt) != nil
      prepareModelInBackground(
        LocalLLMModelManager.shared, mlxType, label: "MLX", reason: "launch",
        downloadIfMissing: !keylessFallback)
    }

    // Setup shortcuts
    shortcuts.setup()
    fnDictationToggle.setup()
  }

  // MARK: - UI Updates (Single Method!)
  private func updateUI() {
    updateMenuBarIcon()
    if !menuRefreshScheduled {
      menuRefreshScheduled = true
      DispatchQueue.main.async { [weak self] in
        self?.menuRefreshScheduled = false
        if let menu = self?.statusItem?.menu { self?.refreshMenu(menu) }
      }
    }
    updateBlinking()
  }

  private func updateMenuBarIcon() {
    guard let button = statusItem?.button else { return }
    defer { applyProfileTooltip(to: button) }
    applyCurrentAppearance(to: button)
    // The warning branch already set its own tooltip; the lines below would put the mic tooltip back.
    if missingSetupWarningActive { return }

    // Show detailed chunk progress in tooltip during processing
    if case .processing(.processingChunks(let statuses, _)) = presentedState {
      let active = statuses.filter { $0 == .active }.count
      let done = statuses.filter { $0 == .completed }.count
      button.toolTip = String(localized: "Transcribing \(done) of \(statuses.count) — \(active) still in progress")
    } else if activeMeetingSegment != nil || meetingIsFinishing {
      button.toolTip = presentedStatusText
    } else {
      button.toolTip = appState.tooltip
    }
    if hasPendingSuggestion, presentedState.symbolName != nil {
      let hint = String(localized: "A suggestion is waiting for your review")
      button.toolTip = [button.toolTip, hint].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
  }

  /// Idle, with nothing that can transcribe or call a model: no chat credential and the selected
  /// transcription model has no usable credential. Checked against `hasRequiredCredential`, not
  /// "is an offline model": a user whose only setup is OpenRouter or a self-hosted endpoint can
  /// dictate, and used to be told to add an API key anyway.
  private var missingSetupWarningActive: Bool {
    guard case .idle = presentedState else { return false }
    let model = TranscriptionModel.loadSelected()
    return !ProviderCredentials.anyChatCredentialConfigured && !model.hasRequiredCredential
  }

  /// Renders `presentedState` on the status item button: an SF Symbol template image
  /// when its `symbolName` is set (idle), otherwise the colored emoji from `icon`.
  /// The missing-setup warning lives here so a later re-apply (blinking stops, onboarding
  /// refresh) cannot put the mic symbol back over the ⚠️.
  private func applyCurrentAppearance(to button: NSStatusBarButton) {
    if missingSetupWarningActive {
      button.image = nil
      button.title = "⚠️"
      applyDevBadge(to: button)
      let model = TranscriptionModel.loadSelected()
      // "Needs a key" and "needs a download" are different states: a user who already picked an
      // offline model must not be sent looking for an API key they do not need.
      button.toolTip =
        model.needsOfflineModelDownload
        ? String(localized: "Download the selected offline model - click to configure")
        : String(localized: "Add an API key or use an offline model - click to configure")
      return
    }
    let state = presentedState
    if let symbolName = state.symbolName {
      // mic.fill's stand made it clip against the menu bar bezel intermittently at 15pt.
      // 14pt + scaleProportionallyDown lets AppKit fit any intrinsic image size into the bar.
      let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
      let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: state.tooltip)?
        .withSymbolConfiguration(config)
      let image = hasPendingSuggestion ? symbol.map(Self.withSuggestionDot) : symbol
      image?.isTemplate = true
      button.image = image
      button.imageScaling = .scaleProportionallyDown
      button.title = ""
    } else {
      button.image = nil
      button.title = state.icon
    }
    applyDevBadge(to: button)
  }

  /// A Writing Style suggestion or an AI app's change is waiting for the user's decision.
  private var hasPendingSuggestion: Bool { !MCPProposalStore.shared.pending.isEmpty }

  /// The idle symbol with a small dot at its top right, the usual "something is waiting" mark.
  /// Drawn as a template so it takes the menu bar's tint in light and dark mode; a ring of clear
  /// space around the dot keeps it readable where it overlaps the symbol.
  private static func withSuggestionDot(_ symbol: NSImage) -> NSImage {
    let dot: CGFloat = 5
    let gap: CGFloat = 1.5
    let size = NSSize(width: symbol.size.width + dot / 2, height: symbol.size.height)
    let image = NSImage(size: size, flipped: false) { _ in
      symbol.draw(in: NSRect(origin: .zero, size: symbol.size))
      let dotRect = NSRect(x: size.width - dot, y: size.height - dot, width: dot, height: dot)
      NSGraphicsContext.current?.compositingOperation = .clear
      NSBezierPath(ovalIn: dotRect.insetBy(dx: -gap, dy: -gap)).fill()
      NSGraphicsContext.current?.compositingOperation = .sourceOver
      NSColor.black.setFill()
      NSBezierPath(ovalIn: dotRect).fill()
      return true
    }
    image.accessibilityDescription = symbol.accessibilityDescription
    return image
  }

  /// The proposals row's title with the icon's dot in front, in the accent color so it reads as
  /// the thing to act on. An attributed title keeps the other rows' text column where it is (a
  /// menu item image would indent every row).
  private static func suggestionRowTitle(_ title: String) -> NSAttributedString {
    let font = NSFont.menuFont(ofSize: 0)
    let result = NSMutableAttributedString(
      string: "\u{25CF} ", attributes: [.font: font, .foregroundColor: NSColor.controlAccentColor])
    result.append(NSAttributedString(string: title, attributes: [.font: font]))
    return result
  }

  /// Local Debug builds carry an orange "DEV" tag next to the icon, so it is obvious at a glance
  /// which binary owns the hotkeys when the installed release could be running too. A sidecar
  /// (worktree build next to the user's instance, no hotkeys) shows a purple "TEST" instead.
  /// "DEV", "TEST", or "TEST <name>" for a test profile (dev-only, not localized, like the badge).
  private static var devBadgeText: String {
    if let profile = TestProfile.name { return "TEST \(profile)" }
    return AppConstants.isSidecarInstance ? "TEST" : "DEV"
  }

  /// A test profile's tooltip names the profile, so instances can be told apart on hover.
  private func applyProfileTooltip(to button: NSStatusBarButton) {
    guard let profile = TestProfile.name else { return }
    let prefix = "Test profile \"\(profile)\""
    let current = button.toolTip ?? ""
    guard !current.hasPrefix(prefix) else { return }
    button.toolTip = current.isEmpty ? prefix : "\(prefix) · \(current)"
  }

  private func applyDevBadge(to button: NSStatusBarButton) {
    guard AppConstants.isDevBuild else { return }
    let title = NSMutableAttributedString(
      string: button.title,
      attributes: [.font: NSFont.menuBarFont(ofSize: 0)])
    let badgeFont = NSFont.systemFont(ofSize: 9, weight: .heavy)
    title.append(NSAttributedString(
      string: (button.title.isEmpty ? "" : " ") + Self.devBadgeText,
      attributes: [
        .font: badgeFont,
        .foregroundColor: AppConstants.isSidecarInstance ? NSColor.systemPurple : NSColor.systemOrange,
        .kern: 0.6,
        .baselineOffset: 1,
      ]))
    button.attributedTitle = title
    button.imagePosition = button.image == nil ? .noImage : .imageLeading
  }

  /// Brings every state-dependent row of the status menu up to date. Runs on every `updateUI` and
  /// when the menu opens, so it is the one place that decides what the rows say.
  private func refreshMenu(_ menu: NSMenu) {
    let refreshStart = ProcessInfo.processInfo.systemUptime
    defer {
      let refreshMs = (ProcessInfo.processInfo.systemUptime - refreshStart) * 1000
      if refreshMs >= 5 {
        DebugLogger.log("SPEED: MENU refresh=\(Int(refreshMs))ms")
      }
    }
    // Update status
    menu.item(withTag: MenuTag.status.rawValue)?.title = presentedStatusText

    let needsOnboarding = WelcomeWindowController.needsCompletion
    menu.item(withTag: MenuTag.finishSetup.rawValue)?.isHidden = !needsOnboarding
    menu.item(withTag: MenuTag.finishSetupSeparator.rawValue)?.isHidden = !needsOnboarding
    let pending = MCPProposalStore.shared.pending
    let fromWritingStyle = pending.filter(\.isFromWritingStyle).count
    if let proposalsItem = menu.item(withTag: MenuTag.aiAppProposals.rawValue) {
      proposalsItem.isHidden = pending.isEmpty
      let title: String
      if fromWritingStyle == pending.count {
        title = String(localized: "Review Writing Style Suggestion…")
      } else if fromWritingStyle > 0 {
        title = String(localized: "Review \(pending.count) Suggestions…")
      } else {
        title = pending.count > 1
          ? String(localized: "Review \(pending.count) Changes from AI Apps…")
          : String(localized: "Review Change from AI App…")
      }
      proposalsItem.title = title
      // The row carries the same dot as the menu bar icon and says so underneath, so the user
      // sees which row the dot points to without having to guess.
      proposalsItem.attributedTitle = Self.suggestionRowTitle(title)
      proposalsItem.subtitle = String(localized: "This is what the dot on the menu bar icon means")
      menu.item(withTag: MenuTag.aiAppProposalsSeparator.rawValue)?.isHidden = pending.isEmpty
    }
    menu.item(withTag: MenuTag.welcomeTour.rawValue)?.isHidden = needsOnboarding

    // One decision for titles and the central Stop row (`ModeAvailabilityRules`). When a row
    // already reads "Stop Dictate" / "Stop Read Aloud", a second generic Stop row is the same
    // action twice; the generic one stays for processing (the row has flipped back to start) and
    // for a live meeting with no nested recording. `.readAloudSelection` counts in every build so
    // that, in the App Store build (no Read Aloud row), a playing Chat Read Aloud keeps its
    // current behaviour (central Stop hidden) — DRIFT F5, preserved.
    let input = availabilityInput()
    let modedRows = Self.actionRows.filter { $0.mode != nil }
    var stopRows = modedRows.compactMap(\.mode)
    if !stopRows.contains(.readAloudSelection) { stopRows.append(.readAloudSelection) }  // F5
    let showCentralStop = ModeAvailabilityRules.showsCentralStop(input, presentRows: stopRows)
    menu.item(withTag: MenuTag.stop.rawValue)?.isHidden = !showCentralStop
    menu.item(withTag: MenuTag.stopSeparator.rawValue)?.isHidden = !showCentralStop

    // Action rows are always clickable: with `autoenablesItems` on, AppKit re-enables every row
    // whose target answers its action, so a computed `isEnabled` never reached the user. A press
    // that cannot start answers with a popup (`presentBlocked`) or is ignored.
    for row in modedRows {
      guard let mode = row.mode, let item = menu.item(withTag: row.tag.rawValue) else { continue }
      let shortcut = currentConfig[keyPath: row.shortcut]
      let isStop = ModeAvailabilityRules.availability(mode, input) == .stop
      item.title = StatusMenuTitle.render(
        base: String(localized: isStop ? (row.stopTitle ?? row.title) : row.title),
        isEnabled: shortcut.isEnabled, keyEquivalent: item.keyEquivalent,
        display: shortcut.displayString)
    }

    updateTranscriptionHistoryItems(menu)
    updateMicrophoneSubmenu(menu)

    // The meeting row carries no shortcut, so it takes the plain title rather than the padded
    // shortcut column `StatusMenuTitle.render` produces.
    menu.item(withTag: MenuTag.liveMeeting.rawValue)?.title = String(
      localized: Self.meetingRowTitle(
        isActive: isLiveMeetingActive,
        canResume: !LiveMeetingTranscriptStore.shared.chunks.isEmpty))

    updateImproveSetupItem(menu)

    applyDictationOnlyVisibility(menu)
    // Last, so an unfinished tour wins over Stop, Dictation only, history and the proposals row.
    applyUnfinishedSetupVisibility(menu)
    // After every other visibility rule: it only looks at what is left on screen.
    StatusMenuSeparators.hideRedundant(in: menu.items)
  }

  /// The Improve row. The dot and subtitle come from the cached eligibility; this does not recompute it.
  private func updateImproveSetupItem(_ menu: NSMenu) {
    guard let item = menu.item(withTag: MenuTag.improveSetup.rawValue) else { return }
    let title = String(localized: "Improve Setup…")
    item.title = title
    if improveNudgeVisible {
      item.attributedTitle = Self.suggestionRowTitle(title)
      item.subtitle = String(localized: "Suggestions for your setup are ready")
    } else {
      item.attributedTitle = nil
      item.subtitle = nil
    }
  }

  /// Counts the nudge once per 30-day window, only while the row is actually on screen.
  private func recordImproveNudgeImpression(_ menu: NSMenu) {
    guard improveNudgeVisible else { return }
    guard let item = menu.item(withTag: MenuTag.improveSetup.rawValue), !item.isHidden else { return }
    guard ImproveNudge.recordImpression() else { return }
    let count = UserDefaults.standard.integer(forKey: UserDefaultsKeys.improveNudgeCount)
    DebugLogger.log("CHAT: improve nudge shown count=\(count)")
  }

  /// Off the main thread, at launch and then every six hours. Skipped while recording or in a meeting.
  private func scheduleImproveNudgeRefresh(after delay: TimeInterval) {
    improveNudgeTask?.cancel()
    improveNudgeTask = Task { [weak self] in
      try? await Task.sleep(for: .seconds(delay))
      guard !Task.isCancelled, let self else { return }
      let busy = await MainActor.run { self.appState.isRecording || self.isLiveMeetingActive }
      if busy {
        await MainActor.run { self.scheduleImproveNudgeRefresh(after: ImproveNudge.busyRetryDelay) }
        return
      }
      let show = await Task.detached(priority: .utility) {
        ImproveNudge.shouldShow(ImproveNudge.loadSnapshot())
      }.value
      await MainActor.run {
        guard !self.appState.isRecording, !self.isLiveMeetingActive else {
          self.scheduleImproveNudgeRefresh(after: ImproveNudge.busyRetryDelay)
          return
        }
        self.improveNudgeVisible = show
        if let menu = self.statusItem?.menu { self.refreshMenu(menu) }
        self.scheduleImproveNudgeRefresh(after: ImproveNudge.refreshInterval)
      }
    }
  }

  /// Hides the rows "Dictation only" removes, by `isHidden` on the existing items: the menu is
  /// never rebuilt, so tags stay stable. Rows that decide their own visibility (proposals, the
  /// meeting backlog) are only ever forced hidden here, never shown. With the mode off the
  /// always-present rows are set visible, which is what they already were.
  private func applyDictationOnlyVisibility(_ menu: NSMenu) {
    let visible = Set(DictationOnlyMode.menuRows(enabled: DictationOnlyMode.isEnabled))
    func apply(_ row: StatusMenuRow, ownsVisibility: Bool = false, tags: [MenuTag]) {
      let hidden = !visible.contains(row)
      for tag in tags {
        guard let item = menu.item(withTag: tag.rawValue) else { continue }
        if hidden {
          item.isHidden = true
        } else if !ownsVisibility {
          item.isHidden = false
        }
      }
    }
    for row in StatusMenuRow.allCases {
      apply(row, ownsVisibility: row.ownsVisibility, tags: row.tags)
    }
  }

  /// While onboarding is unfinished, hides every row `visibleDuringSetup` does not name, then
  /// drops a separator that would sit against another separator or at an edge. When setup is
  /// done, puts back once the rows nothing else writes `isHidden` for (the gate is the only
  /// thing that hid them), and only those the gate itself hid.
  private func applyUnfinishedSetupVisibility(_ menu: NSMenu) {
    let setupIncomplete = WelcomeWindowController.needsCompletion
    if setupIncomplete {
      for item in menu.items {
        let allowed = MenuTag(rawValue: item.tag).map(Self.visibleDuringSetup) ?? false
        if !allowed, !item.isHidden {
          item.isHidden = true
          if !hiddenBySetupGate.contains(where: { $0 === item }) { hiddenBySetupGate.append(item) }
        }
      }
      Self.hideDanglingSeparators(in: menu)
      return
    }
    guard !hiddenBySetupGate.isEmpty else { return }
    for item in hiddenBySetupGate
    where Self.restoredWhenSetupFinishes(MenuTag(rawValue: item.tag)) {
      item.isHidden = false
    }
    hiddenBySetupGate.removeAll()
    DebugLogger.log("MENU: setup finished, rows hidden during setup are back")
  }

  /// Visible by default, and no other pass writes `isHidden`. Untagged items are the separators
  /// between groups, Check for Updates, and the daily-build switcher.
  private static func restoredWhenSetupFinishes(_ tag: MenuTag?) -> Bool {
    switch tag {
    case .status, .dictate, .addToGlossary, .liveDictate, .settings, .updates, .sendFeedback, .rate, .quit, nil:
      return true
    default:
      return false
    }
  }

  /// A separator with no visible row on both sides. The setup gate hides whole groups, which
  /// would otherwise leave a blank row at the top, the bottom, or against another separator.
  private static func hideDanglingSeparators(in menu: NSMenu) {
    let items = menu.items
    var previousVisibleIsSeparator = true
    var lastVisibleSeparatorIndex: Int?
    for (index, item) in items.enumerated() where !item.isHidden {
      if item.isSeparatorItem {
        if previousVisibleIsSeparator {
          item.isHidden = true
        } else {
          previousVisibleIsSeparator = true
          lastVisibleSeparatorIndex = index
        }
      } else {
        previousVisibleIsSeparator = false
        lastVisibleSeparatorIndex = nil
      }
    }
    if let index = lastVisibleSeparatorIndex {
      items[index].isHidden = true
    }
  }

  /// Rebuilds the "Microphone" submenu: system default first, then every connected microphone,
  /// a check mark on the active choice. A stored choice that is unplugged stays listed as
  /// "(not connected)" with its check mark, like the Settings picker, so it can be seen and reset.
  private func updateMicrophoneSubmenu(_ menu: NSMenu) {
    guard let microphoneItem = menu.item(withTag: MenuTag.microphone.rawValue) else { return }
    let submenu = microphoneItem.submenu ?? NSMenu()
    submenu.removeAllItems()
    let devices = AudioInputDeviceCatalog.availableDevices()
      .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    let selectedUID = MicrophoneSelection.selectedUID

    let defaultTitle = AudioInputDeviceCatalog.defaultInputDeviceName()
      .map { String(localized: "System default (\($0))") } ?? String(localized: "System default")
    let defaultItem = NSMenuItem(
      title: defaultTitle, action: #selector(selectMicrophone(_:)), keyEquivalent: "")
    defaultItem.target = self
    defaultItem.representedObject = ""
    defaultItem.state = selectedUID == nil ? .on : .off
    submenu.addItem(defaultItem)
    submenu.addItem(NSMenuItem.separator())

    for device in devices {
      let item = NSMenuItem(
        title: device.name, action: #selector(selectMicrophone(_:)), keyEquivalent: "")
      item.target = self
      item.representedObject = device.uid
      item.state = device.uid == selectedUID ? .on : .off
      submenu.addItem(item)
    }
    if let selectedUID, !devices.contains(where: { $0.uid == selectedUID }) {
      let storedName = UserDefaults.standard.string(forKey: UserDefaultsKeys.selectedMicrophoneName)
      let name = (storedName?.isEmpty == false ? storedName : nil)
        ?? String(localized: "Selected microphone")
      let item = NSMenuItem(title: String(localized: "\(name) (not connected)"), action: nil, keyEquivalent: "")
      item.state = .on
      item.isEnabled = false
      submenu.addItem(item)
    }
    microphoneItem.submenu = submenu
  }

  @objc private func selectMicrophone(_ sender: NSMenuItem) {
    let uid = sender.representedObject as? String ?? ""
    MicrophoneSelection.choose(uid.isEmpty ? nil : AudioInputDeviceCatalog.availableDevice(uid: uid))
  }

  /// Rebuilds the "Recent Transcriptions" submenu and hides both history rows while there is
  /// nothing to show. Rebuilt on every menu update rather than on record: the store is written
  /// from a background queue, and the menu is cheap to regenerate (at most five rows).
  private func updateTranscriptionHistoryItems(_ menu: NSMenu) {
    let entries = Array(
      TranscriptionHistoryStore.shared.dictationEntries.prefix(TranscriptionHistoryStore.menuEntries))
    menu.item(withTag: MenuTag.copyLastTranscription.rawValue)?.isHidden = entries.isEmpty
    menu.item(withTag: MenuTag.pasteLastDictation.rawValue)?.isHidden = entries.isEmpty

    // Drops away once the retained file is gone (recovered, or replaced by a newer cancellation).
    let hasCancelled = cancelledRecordingURL.map {
      FileManager.default.fileExists(atPath: $0.path)
    } ?? false
    menu.item(withTag: MenuTag.transcribeCancelledRecording.rawValue)?.isHidden = !hasCancelled
    updateRunAgainWithoutTemplateItem(in: menu)

    guard let recentItem = menu.item(withTag: MenuTag.recentTranscriptions.rawValue) else { return }
    // A single entry is already covered by "Copy Last Transcription" — a submenu with one row
    // duplicating the row above it is noise.
    recentItem.isHidden = entries.count < 2
    guard !recentItem.isHidden else { return }

    let submenu = recentItem.submenu ?? NSMenu()
    submenu.removeAllItems()
    for (index, entry) in entries.enumerated() {
      let item = NSMenuItem(
        title: TranscriptionHistoryStore.menuTitle(for: entry),
        action: #selector(copyTranscriptionFromHistory(_:)), keyEquivalent: "")
      item.target = self
      // The index into the newest-first list, resolved on click against the store's current
      // contents — see `copyTranscriptionFromHistory`.
      item.tag = index
      item.toolTip = Self.historyTooltipFormatter.string(from: entry.ts)
      submenu.addItem(item)
    }
    recentItem.submenu = submenu
  }

  /// Shows the retry row while meeting audio waits to be transcribed. Scans the backlog folder, so it
  /// runs on menu open and on backlog changes rather than on every `updateUI`.
  private func updateMeetingBacklogItems(_ menu: NSMenu) {
    let count = MeetingAudioBacklog.totalCount()
    let retrying = liveMeeting.isRetryingBacklog
    let retryItem = menu.item(withTag: MenuTag.retryMeetingTranscription.rawValue)
    let showItem = menu.item(withTag: MenuTag.showMeetingAudio.rawValue)
    retryItem?.isHidden = count == 0 && !retrying
    showItem?.isHidden = count == 0
    retryItem?.isEnabled = !retrying
    // Menu open runs this after `refreshMenu`, which would show the backlog rows again.
    // The setup gate has to run last here too, or it only wins until the menu opens.
    defer {
      applyDictationOnlyVisibility(menu)
      applyUnfinishedSetupVisibility(menu)
    }
    retryItem?.title =
      retrying
      ? String(localized: "Retrying Meeting Transcription…")
      : String(localized: "Retry Meeting Transcription (\(count) parts)", comment: "Menu item; plural variation on the number of parts")
    retryItem?.toolTip =
      String(localized: "Audio from a meeting that couldn't be transcribed (for example while offline) is kept on this Mac until it is.")
  }

  @objc private func retryMeetingTranscription() {
    DebugLogger.log("MEETING-BACKLOG: Retry requested from the status menu")
    Task { @MainActor in await liveMeeting.retryBacklog(announce: true) }
  }

  @objc private func showMeetingAudioInFinder() {
    let stems = MeetingAudioBacklog.stemsWithBacklog()
    let folders = stems.map { MeetingAudioBacklog.directory(stem: $0) }
    guard !folders.isEmpty else { return }
    NSWorkspace.shared.activateFileViewerSelecting(folders)
  }

  private static let historyTooltipFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateStyle = .short
    formatter.timeStyle = .medium
    return formatter
  }()

  #if !APP_STORE
  /// Same shortcut column as the other configurable rows. Recreated when the binding changes.
  private func makePasteLastDictationItem() -> NSMenuItem {
    let item = createMenuItem(
      "Paste Last Dictation", action: #selector(pasteLastDictation), tag: .pasteLastDictation)
    let shortcut = currentConfig.pasteLastDictation
    if shortcut.isEnabled {
      let keyChar = StatusMenuTitle.keyEquivalentCharacter(for: shortcut.key)
      if !keyChar.isEmpty {
        item.keyEquivalent = keyChar
        item.keyEquivalentModifierMask = shortcut.modifiers
      }
    }
    item.title = StatusMenuTitle.render(
      base: String(localized: "Paste Last Dictation"), isEnabled: shortcut.isEnabled,
      keyEquivalent: item.keyEquivalent, display: shortcut.displayString)
    return item
  }

  /// Pastes the newest dictation at the cursor, through the same permission check and clipboard
  /// fallback as a normal dictation. Nothing is pasted when history is empty.
  @objc func pasteLastDictation() {
    Task { @MainActor in
      await self.pasteNewestDictationAtCursor()
    }
  }

  /// One Paste Last Dictation at a time: a second write during the first one's short pre-⌘V delay
  /// would make the first take it for a foreign write and drop the restore point.
  private var isPastingLastDictation = false

  @MainActor
  private func pasteNewestDictationAtCursor() async {
    // Before anything touches the clipboard: a running job holds the restore point, and writing
    // here would lose what the user had copied before that dictation.
    guard !isPastingLastDictation,
      PasteLastDictationPolicy.isAllowed(
        state: appState, recordingIntentActive: recording != nil,
        meetingSegmentActive: activeMeetingSegment != nil)
    else {
      DebugLogger.log(
        "TRANSCRIPTION-HISTORY: Paste last dictation ignored, app is busy (state: \(appState))")
      return
    }
    isPastingLastDictation = true
    defer { isPastingLastDictation = false }
    guard let entry = TranscriptionHistoryStore.shared.dictationEntries.first else {
      DebugLogger.log("TRANSCRIPTION-HISTORY: Paste requested but history is empty")
      return
    }
    // A restore still pending from the previous paste is reused, unless the user copied since.
    clipboardManager.discardRestorePointIfPasteboardChanged()
    captureClipboardRestorePointIfEnabled()
    clipboardManager.copyToClipboard(text: entry.text)
    let front = NSWorkspace.shared.frontmostApplication
    let outcome = await autoPasteIfEnabled(
      into: Self.pasteTarget(of: front),
      ownTextWindowAtStart: Self.ownFocusedTextWindowNumber(),
      honorClipboardOnly: false,
      useOverrides: true)
    DebugLogger.log(
      "TRANSCRIPTION-HISTORY: Paste last dictation \(entry.text.count) chars "
        + (outcome == nil ? "left on the clipboard" : "sent ⌘V"))
    // Also over the previous result's toast; a recording, meeting or playback keeps the menu bar.
    guard !appState.isBusy, appState != .speaking else { return }
    if outcome == nil {
      appState = appState.showSuccess(PasteTargetPolicy.copiedHint)
    } else {
      appState = appState.showSuccess(String(localized: "Pasted last dictation"))
    }
  }
  #endif

  @objc private func copyLastTranscription() {
    guard let entry = TranscriptionHistoryStore.shared.dictationEntries.first else {
      DebugLogger.logWarning("TRANSCRIPTION-HISTORY: Copy requested but history is empty")
      return
    }
    copyHistoryEntry(entry)
  }

  @objc private func copyTranscriptionFromHistory(_ sender: NSMenuItem) {
    // Resolve against the live list instead of capturing the text in the menu item: a dictation
    // that finished while the menu was open would otherwise copy a shifted entry.
    let entries = Array(
      TranscriptionHistoryStore.shared.dictationEntries.prefix(TranscriptionHistoryStore.menuEntries))
    guard sender.tag >= 0, sender.tag < entries.count else {
      DebugLogger.logWarning("TRANSCRIPTION-HISTORY: Entry \(sender.tag) no longer exists")
      return
    }
    copyHistoryEntry(entries[sender.tag])
  }

  private func copyHistoryEntry(_ entry: TranscriptionHistoryStore.Entry) {
    clipboardManager.copyToClipboard(text: entry.text)
    TelemetryService.shared.count(.copyLastTranscription, .used)
    DebugLogger.log("TRANSCRIPTION-HISTORY: Re-copied \(entry.text.count) chars from \(entry.ts)")
    // No auto-paste here on purpose. This action exists precisely because a paste went somewhere
    // unintended; putting it on the clipboard and letting the user place it is the whole point.
    // Only surface the pill from idle — a recording or playback in progress owns the menu bar and
    // must not be overwritten by a confirmation.
    if case .idle = appState {
      appState = appState.showSuccess(String(localized: "Transcription copied — press ⌘V to paste"))
    }
  }

  private func updateBlinking() {
    if presentedState.shouldBlink {
      startBlinking()
    } else {
      stopBlinking()
    }
  }

  // MARK: - Blinking Animation (Simplified)
  private func startBlinking() {
    stopBlinking()
    blinkTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
      guard let self = self, let button = self.statusItem?.button else { return }
      button.alphaValue = button.alphaValue < 1.0 ? 1.0 : 0.35
    }
  }

  private func stopBlinking() {
    blinkTimer?.invalidate()
    blinkTimer = nil
    // Restore correct icon at full opacity
    if let button = statusItem?.button {
      button.alphaValue = 1.0
      applyCurrentAppearance(to: button)
    }
  }


  // MARK: - Actions (Simplified Logic)
  /// Stops the recorder after a short delay so the spoken tail (the last word or two before
  /// the shortcut fires) is captured instead of clipped. Used by every recording-stop path.
  /// Skips the delay entirely when the last ~400 ms of audio was below the silence threshold
  /// — there's no tail to catch, and the user gets the result that much sooner.
  private func stopRecordingAfterTailDelay() {
    // The list and its text field leave with the decision to stop, handing keyboard focus
    // back during the tail. A quick action sets its instruction before calling this.
    dismissQuickActions()
    // A pending meeting segment is cancelled even though the meeting itself is recording.
    if pendingMeetingSegment != nil || (pendingRecordingMode != nil && !appState.isRecording) {
      cancelPendingRecordingStart()
      return
    }
    if recording?.stopRequested == true {
      DebugLogger.log("AUDIO: Stop ignored — the recording is already being finalized")
      return
    }
    recording?.stopRequested = true
    if audioRecorder.hasRecentlyBeenSilent {
      DebugLogger.logAudio("AUDIO: Skipping tail-capture delay — recent audio was silent")
      handleStopRecordingResult(audioRecorder.stopRecording())
      return
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + Constants.audioTailCaptureDelay) { [weak self] in
      guard let self else { return }
      // ✕ / Fn-discard during the tail already stopped the recorder and marked it for discarding;
      // a second stop would find nothing running and let the audio escape the discard.
      if self.recording?.discardOnFinish == true { return }
      self.handleStopRecordingResult(self.audioRecorder.stopRecording())
    }
  }

  /// Arms a recording start. `.recording` / the meeting segment is applied only once the
  /// recorder reports that capture actually began (permission granted + `record()` succeeded).
  private func beginAudioCapture(
    mode: AppState.RecordingMode,
    meetingSegment: MeetingSegment? = nil,
    promptSelection: DictatePromptSelectionCapture? = nil,
    template: DictationTemplate? = nil,
    templateChoices: [DictationTemplate] = [],
    rotation: ChunkedDictateRecorder.RotationPolicy = .standard,
    speakResult: Bool = false
  ) {
    // Carbon shortcuts have no Fn event. An Fn press already stamped this second stands.
    StartLatencyTrace.markPressIfMissing()
    // Set on every start, so a live recording whose start failed (mic permission denied) cannot
    // leave its short-pause cutting behind for the next normal Dictate.
    (audioRecorder as? ChunkedDictateRecorder)?.rotationPolicy = rotation
    if mode == .transcription || mode == .prompt {
      let frontmost = NSWorkspace.shared.frontmostApplication
      pasteTargetAtRecordStart = Self.pasteTarget(of: frontmost)
      ownTextWindowAtRecordStart = Self.ownFocusedTextWindowNumber()
      // For the usage log's appBundleId/appName. Our own windows (the Chat input) are not a
      // target app worth naming.
      let isOwn = frontmost?.isCurrentProcess == true
      ContextLogger.shared.noteRecordingTarget(
        frontmost.flatMap { isOwn ? nil : InteractionTargetApp(bundleId: $0.bundleIdentifier, name: $0.localizedName) })
    }
    clipboardOnlyForNextResult = false
    recording = RecordingIntent(target: meetingSegment.map { .meetingSegment($0) } ?? .mode(mode))
    if mode == .transcription || mode == .prompt {
      recording?.traceJobID = UUID()
    }
    recording?.promptSelection = promptSelection
    recording?.speakResult = speakResult
    if mode == .prompt, meetingSegment == nil, let template {
      recording?.boundTemplate = template
      recording?.templateChoices = templateChoices
      DebugLogger.log("DICTATION-TEMPLATE: \(template.displayName) started from its shortcut")
    }
    // Dictate and Dictate Prompt, including a segment inside a meeting. A live meeting itself
    // stays pill-less: it runs for an hour.
    if mode == .transcription || mode == .prompt {
      // The Dictate Prompt card appears at the press too, instead of the plain pill jumping to the card when the mic comes up.
      if mode == .prompt {
        offerQuickActionsIfNeeded()
        // Silero loads while the user speaks, so the first prompt that can reach the cloud is gated too.
        if SpeechService.promptPressNeedsSpeechGate(
          providerIsLocal: Self.selectedPromptModel().provider.isLocal,
          transcriptionIsOffline: TranscriptionModel.loadSelected().isOffline,
          offlineMode: OfflineMode.isEnabled)
        {
          Task { await SpeechActivityGate.shared.prepare() }
        }
      }
      RecordingIndicatorManager.shared.showRecording(
        label: recordingPillLabel(for: mode), pending: true)
      let pendingTraceJobID = recording?.traceJobID
      let pendingRecordingID = recording?.id
      DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
        guard let self else { return }
        // traceJobID exists for Dictate and Dictate Prompt. A mode without one is matched by
        // the recording's own id, so a later recording is not this start.
        let stillThisStart: Bool
        if let pendingTraceJobID {
          stillThisStart = self.recording?.traceJobID == pendingTraceJobID || self.recording == nil
        } else {
          stillThisStart = self.recording?.id == pendingRecordingID || self.recording == nil
        }
        guard stillThisStart, self.recording?.captureStarted != true,
          RecordingIndicatorManager.shared.isPending
        else { return }
        // hide() releases key focus. The Dictate Prompt card stays up on this panel, so
        // hiding it would send the user's typing to the app underneath.
        if RecordingIndicatorManager.shared.quickActionsVisible {
          DebugLogger.log(
            "SPEED: PILL pending watchdog — mic not hot after 2s, card visible, hide skipped")
          return
        }
        RecordingIndicatorManager.shared.hide()
        DebugLogger.log("SPEED: PILL pending watchdog — mic not hot after 2s, pill hidden")
      }
    }
    audioRecorder.startRecording()
  }

  private func cancelPendingRecordingStart() {
    recording = nil
    discardStreamingSession()  // a Dictate Live session must not outlive a start that never began
    clipboardManager.discardRestorePoint()
    _ = audioRecorder.stopRecording()
    RecordingIndicatorManager.shared.hide()
  }

  private func handleStopRecordingResult(_ didStop: Bool) {
    guard !didStop else { return }
    DebugLogger.log("AUDIO: stopRecording found nothing running")
    recording = nil
    discardStreamingSession()
    clipboardManager.discardRestorePoint()
    appState = appState.afterStopFoundNothingRunning()
    if activeMeetingSegment != nil, !meetingSegmentIsProcessing {
      clearMeetingSegment()
    }
  }

  private static func audioDurationMs(of url: URL) -> Int {
    // sampleRate <= 0 used to return 0; Int(inf) would trap.
    guard let seconds = try? AudioDuration.avAudioFileSeconds(url),
          seconds.isFinite, seconds >= 0 else {
      return 0
    }
    return Int((seconds * 1000).rounded())
  }

  /// Everything the availability rules read, gathered once per decision.
  private func availabilityInput() -> ModeAvailabilityInput {
    ModeAvailabilityInput(
      appState: appState,
      isLiveMeetingActive: isLiveMeetingActive,
      activeMeetingSegment: activeMeetingSegment,
      meetingSegmentIsProcessing: meetingSegmentIsProcessing,
      pendingMeetingSegment: pendingMeetingSegment,
      pendingRecordingMode: pendingRecordingMode,
      currentJobMode: currentJob?.mode,
      isTTSPlaying: ttsPlayback.isPlaying,
      isLiveDictationFinishing: liveDictationSession != nil,
      isOfflineMode: OfflineMode.isEnabled,
      // Name predates the own server: it means "allowed in Offline Mode" (a local own server counts).
      readAloudRunsOnDevice: ReadAloudPreferences.model.provider.allowedInOfflineMode,
      hasTranscriptionCredential: TranscriptionModel.loadSelected().hasRequiredCredential,
      hasPromptCredential: Self.selectedPromptModel().hasRequiredCredentialForDictatePrompt,
      hasImprovementCredential: Self.selectedImprovementModel()
        .hasRequiredCredentialForDictatePrompt,
      hasReadAloudCredential: hasReadAloudCredential,
      hasMeetingCredential: TranscriptionModel.loadSelectedForMeeting().hasRequiredCredential)
  }

  /// Whether Read Aloud can start right now. A cloud provider needs its key. A missing Qwen3
  /// download no longer triggers a fetch on first use: `beginReadAloudProcessing` refuses and
  /// points to Settings. A shortcut press must not start a multi-gigabyte download (see
  /// `ReadAloudSettingsTab`). So only the key case gates the press.
  var hasReadAloudCredential: Bool {
    let model = ReadAloudPreferences.model
    if model.qwen3ModelType != nil { return true }
    return model.hasRequiredCredential
  }

  private func availability(_ action: ModeAction) -> ModeAvailability {
    ModeAvailabilityRules.availability(action, availabilityInput())
  }

  private static func selectedPromptModel() -> PromptModel {
    PromptModel.loadPromptModel(
      forKey: UserDefaultsKeys.selectedPromptModel, default: SettingsDefaults.selectedPromptModel)
  }

  /// Whether processing this recording calls a paid or cloud API. Shared by the long-recording
  /// cost warning and the silence gate, so they cannot disagree. A Dictate Prompt is fully local
  /// only when the prompt model is on-device and transcription is offline; anything else still
  /// spends an API call. A live meeting stays on the cloud side of both checks.
  private static func recordingUsesCloudAPI(_ mode: AppState.RecordingMode) -> Bool {
    switch mode {
    case .transcription:
      return !TranscriptionModel.loadSelected().isOffline
    case .prompt:
      let promptIsLocal = selectedPromptModel().provider.isLocal
      return !(promptIsLocal && TranscriptionModel.loadSelected().isOffline)
    case .liveMeeting:
      return true
    }
  }

  private static func selectedImprovementModel() -> PromptModel {
    PromptModel.loadPromptModel(
      forKey: UserDefaultsKeys.selectedImprovementModel,
      default: SettingsDefaults.selectedImprovementModel)
  }

  /// Shows the popup for a blocked press: the exact texts the handlers used before the decision
  /// moved into `ModeAvailabilityRules`.
  private func presentBlocked(_ reason: BlockReason) {
    switch reason {
    case .busy:
      PopupNotificationWindow.showInfo("Busy – wait for the current run to finish.", title: "Busy")
    case .missingCredential(.transcription):
      let model = TranscriptionModel.loadSelected()
      if DictationOnlyMode.isEnabled, model.needsOfflineModelDownload {
        let downloadRunning = MainActor.assumeIsolated {
          model.offlineModelType.map { ModelManager.shared.downloadingModels.contains($0) } ?? false
        }
        PopupNotificationWindow.showInfo(
          verbatim: DictationOnlyMode.downloadPendingMessage(downloadRunning: downloadRunning),
          title: LiveDictation.Unavailable.popupTitle(dictationOnly: true), customDisplayDuration: 6)
        return
      }
      PopupNotificationWindow.showError(verbatim: model.apiKeyRequiredMessage, title: .verbatim(model.credentialRequiredTitle))
    case .missingCredential(.meeting):
      let model = TranscriptionModel.loadSelectedForMeeting()
      PopupNotificationWindow.showError(verbatim: model.apiKeyRequiredMessage, title: .verbatim(model.credentialRequiredTitle))
    case .missingCredential(.prompt):
      PopupNotificationWindow.showError(
        verbatim: Self.selectedPromptModel().apiKeyRequiredMessageForDictatePrompt, title: "API Key Required")
    case .missingCredential(.improvement):
      PopupNotificationWindow.showError(
        verbatim: Self.selectedImprovementModel().apiKeyRequiredMessageForDictatePrompt,
        title: "API Key Required")
    case .missingCredential(.readAloud):
      PopupNotificationWindow.showError(
        verbatim: ReadAloudPreferences.model.apiKeyRequiredMessage, title: "API Key Required")
    case .offlineModeReadAloud:
      PopupNotificationWindow.showError(verbatim: OfflineMode.blockedMessageForReadAloud, title: "Read Aloud")
    case .meetingWhileBusy:
      PopupNotificationWindow.showInfo(
        "Finish the current recording or Read Aloud first, then start the meeting again.",
        title: "Meeting Not Started", customDisplayDuration: 5)
    }
  }

  @objc private func toggleTranscription() {
    let isMeeting = isLiveMeetingActive
    switch availability(.dictate) {
    case .stop:
      if isMeeting { DebugLogger.log("MEETING-SEGMENT: Stopping dictation segment") }
      stopRecordingAfterTailDelay()
    case .ignored(.otherMeetingSegmentActive):
      DebugLogger.logWarning("MEETING-SEGMENT: Another segment already active, ignoring dictation")
    case .ignored(.liveDictationFinishing):
      DebugLogger.log("LIVE-DICTATE: Shortcut ignored — the last pieces are still being inserted")
    case .cancelProcessing:
      cancelInFlightTranscription()
    case .cancelPendingStart:
      stopRecordingAfterTailDelay()
    case .blocked(.busy):
      // A run in progress is not a credential problem: answering a press during it with "API key
      // required" sent users to Settings for nothing. Ignore the press and say why.
      DebugLogger.log("DICTATE: Shortcut ignored — a run is still in progress (\(appState))")
      presentBlocked(.busy)
    case .blocked(let reason):
      presentBlocked(reason)
    case .start:
      let selectedModel = TranscriptionModel.loadSelected()
      if isMeeting {
        DebugLogger.log("MEETING-SEGMENT: Starting dictation segment during meeting")
      } else {
        // A dictation started seconds after an unpasted one is the user telling us the last
        // transcript was wrong. Recorded here, at the press, because the restart *is* the verdict.
        // Live-meeting dictation segments deliberately skip this: speaking repeatedly into a
        // meeting is normal use, not a retry, and would drown the signal.
        ContextLogger.shared.noteDictationStart(autoPasteAvailable: Self.autoPasteAvailable)
      }
      ConnectionPrewarmer.prewarm(for: selectedModel)
      discardStreamingSession()  // nothing from an earlier recording, Dictate Live included, carries over
      dictateStreamingSession = DictateStreamingSession.makeIfEligible(speechService: speechService)
      dictateStreamingSession?.onChunkText = { [weak self] url, text in
        self?.notePieceHeard(url, text: text)
      }
      if isMeeting {
        beginAudioCapture(mode: .transcription, meetingSegment: .dictation)
      } else {
        beginAudioCapture(mode: .transcription)
      }
    case .ignored:
      break
    }
  }

  @objc internal func togglePrompting() {
    togglePrompting(template: nil)
  }

  /// `template` nil is the generic Dictate Prompt shortcut, which never applies a template.
  /// A template shortcut passes the template it starts. `choices` is the generic shortcut's
  /// list (empty for one template, or for a template's own shortcut). Stopping ignores both
  /// and just ends the recording. A meeting ignores both, as it always has.
  private func togglePrompting(template: DictationTemplate?, choices: [DictationTemplate] = []) {
    if DictationOnlyMode.blocks("Dictate Prompt") { return }
    let isMeeting = isLiveMeetingActive
    switch availability(.dictatePrompt) {
    case .stop:
      if isMeeting { DebugLogger.log("MEETING-SEGMENT: Stopping prompt segment") }
      stopPromptOrRunTyped()
    case .ignored(.otherMeetingSegmentActive):
      DebugLogger.logWarning("MEETING-SEGMENT: Another segment already active, ignoring prompt")
    case .cancelProcessing:
      cancelInFlightPrompt()
    case .cancelPendingStart:
      stopRecordingAfterTailDelay()
    case .blocked(let reason):
      presentDictatePromptBlocked(reason)
    case .start:
      let promptModel = Self.selectedPromptModel()
      let preparation = prepareDictatePromptSelection(
        logPrefix: isMeeting ? "MEETING-SEGMENT" : "PROMPT-MODE", model: promptModel)
      guard preparation.ready else { return }
      startDictatePrompt(
        feature: "Dictate Prompt", selection: preparation.selection,
        template: template, choices: choices)
    case .ignored:
      break
    }
  }

  /// The refusal both Dictate Prompt entry points (`togglePrompting`, `toggleReadAloudPrompting`)
  /// give when `.start` is blocked: a busy run is logged first, every reason gets its popup.
  private func presentDictatePromptBlocked(_ reason: BlockReason) {
    if case .busy = reason {
      DebugLogger.log("PROMPT-MODE: Shortcut ignored — a run is still in progress (\(appState))")
    }
    presentBlocked(reason)
  }

  /// The one Dictate Prompt start: the dictation-only block, the meeting branch, prewarm, and
  /// dropping any streaming session. Callers differ in the selection they already captured,
  /// whether the result is spoken, and the template. Returns false when dictation-only blocks it.
  @discardableResult
  private func startDictatePrompt(
    feature: String,
    selection: DictatePromptSelectionCapture?,
    speak: Bool = false,
    template: DictationTemplate? = nil,
    choices: [DictationTemplate] = []
  ) -> Bool {
    if DictationOnlyMode.blocks(feature) { return false }
    let isMeeting = isLiveMeetingActive
    let promptModel = Self.selectedPromptModel()
    if isMeeting { DebugLogger.log("MEETING-SEGMENT: Starting prompt segment during meeting") }
    ConnectionPrewarmer.prewarm(for: promptModel)
    discardStreamingSession()  // prompt recordings never stream
    if isMeeting {
      if template != nil {
        DebugLogger.log("DICTATION-TEMPLATE: ignored during a meeting")
      }
      beginAudioCapture(
        mode: .prompt, meetingSegment: .prompt, promptSelection: selection)
    } else {
      beginAudioCapture(
        mode: .prompt, promptSelection: selection,
        template: template, templateChoices: choices, speakResult: speak)
    }
    return true
  }

  /// Starts Dictate Prompt with text a macOS Service already supplied. Skips the synthetic Cmd+C
  /// and the Screen Recording check: a service selection is never read from a screenshot.
  /// Invoking it again while recording stops the recording, the same way the shortcut does.
  func dictatePromptFromService(text: String) {
    if DictationOnlyMode.blocks("Dictate Prompt (service)") { return }
    switch availability(.dictatePrompt) {
    case .start:
      DebugLogger.log("PROMPT-MODE: Selection from Services (\(text.count) chars)")
      startDictatePrompt(
        feature: "Dictate Prompt (service)",
        selection: DictatePromptSelectionCapture.fromService(text))
    default:
      togglePrompting()
    }
  }

  @objc private func stopCurrentOperation() {
    // Active meeting segment: stop the segment first, keep meeting running.
    // `activeMeetingSegment` stays set so the async `audioRecorderDidFinishRecording`
    // delegate routes the captured audio through the segment-processing path
    // (`performTranscription`/`performPrompting`) instead of falling through to the
    // .liveMeeting arm that drops the audio. `stopRecordingAfterTailDelay` preserves
    // the spoken tail, matching `toggleTranscription`/`togglePrompting`.
    if activeMeetingSegment != nil {
      DebugLogger.log("MEETING-SEGMENT: Stopping active segment via Stop button")
      stopRecordingAfterTailDelay()
      return
    }

    // Live meeting (no active segment)
    if isLiveMeetingActive { stopLiveMeeting(); return }

    // Read Aloud: TTS network work and/or local playback
    if isTTSRunning || ttsPlayback.isPlaying {
      finishReadAloudSession(cancelNetworkWork: isTTSRunning, userStopped: true)
      return
    }

    // Transcription processing
    if isTranscriptionProcessing {
      cancelInFlightTranscription()
      return
    }

    // Prompt processing
    if case .processing(.prompting) = appState {
      cancelInFlightPrompt()
      return
    }

    // Recording states — stop the recorder (audio tail delay like the individual toggles)
    if appState.isRecording {
      stopRecordingAfterTailDelay()
    }
  }

  /// Cancels a running transcription (including chunk pipelines) and performs
  /// the shared cleanup transition.
  /// Cancels and drops the streaming session so no further chunk API calls run and a
  /// later recording can't accidentally consume stale transcripts.
  private func discardStreamingSession() {
    dictateStreamingSession?.cancel()
    dictateStreamingSession = nil
    // Every discard, cancel and failure path comes through here, so Dictate Live ends on all of
    // them too. Text it already inserted stays: it is in another app.
    if let live = liveDictationSession {
      live.cancel()
      liveDictationSession = nil
      restoreLiveClipboard()
      if livePiecesUsedPasteboard { clearLiveClipboardAfterLastPiece() }
    }
  }

  /// `detail` for a cancel signal: the phase, how long processing had run, and — on the
  /// streaming path — how many chunk transcriptions were still in flight (queue #8).
  private func cancelSignalDetail() -> [String: String] {
    var detail = ["phase": appState.signalPhase]
    if let processingMs = ContextLogger.shared.processingElapsedMs() {
      detail["processingMs"] = "\(processingMs)"
    }
    if let session = dictateStreamingSession {
      detail["pendingChunks"] = "\(session.pendingChunkCount)"
    }
    return detail
  }

  private func cancelInFlightTranscription() {
    ContextLogger.shared.logSignal(
      .cancelledWhileProcessing, mode: InteractionMode.transcription.rawValue, detail: cancelSignalDetail())
    let job = currentJob
    discardStreamingSession()
    speechService.cancelTranscription()
    job?.cancel()
    // Keep the audio instead of deleting it: a cancel is one keystroke and can be an accident,
    // and the recording is the only copy of what the user said. "Transcribe Cancelled Recording"
    // in the status menu turns an unrecoverable loss into one extra click.
    // Only for dictation: a long Dictate Prompt instruction also runs through the chunked
    // transcription states, and re-transcribing it would paste the instruction as dictation.
    if job?.mode == .transcription, job?.isAudioFileImport != true {
      retainCancelledRecording(job?.audioURL)
    } else {
      cleanupAudioFile(at: job?.audioURL)
    }
    transitionToIdleAndCleanup(cleanupAudioURL: nil, clearChunkStatuses: true)
    if let job {
      currentJob = nil
      processedAudioURLs.remove(job.audioURL)
    }
  }

  /// The last cancelled, failed or only partly transcribed dictation, kept on disk so it can still
  /// be transcribed. Only ever one, and deleted on quit: this is an undo affordance, not a history,
  /// and dictations can be tens of megabytes. An older one stays only while its popup shows Retry.
  private var cancelledRecordingURL: URL? { retainedRecordings.latest }
  private var retainedRecordings = RetainedRecordings()
  /// Last Dictate Prompt recording that applied a template, so the status menu can send the same
  /// audio through the ordinary system prompt. Offline Mode is used for patient notes, so the
  /// copy lives only in `lastTemplateRecordingDirectory` for at most ten minutes and is deleted
  /// on quit. A crash skips that, so launch clears the folder too.
  private var lastTemplateRecording: (url: URL, templateName: String)?
  private var lastTemplateRecordingExpiry: DispatchWorkItem?
  private static let lastTemplateRecordingLifetime: TimeInterval = 10 * 60
  /// Patient audio from a template dictation. This folder is inside the app's container / Library,
  /// never iCloud- or Desktop-synced, so the recording does not leave the Mac through a synced
  /// temp or Desktop folder.
  private static var lastTemplateRecordingDirectory: URL {
    AppSupportPaths.whisperShortcutApplicationSupportURL()
      .appendingPathComponent("LastTemplateRecording", isDirectory: true)
  }

  private func retainCancelledRecording(_ url: URL?) {
    guard let url, FileManager.default.fileExists(atPath: url.path) else { return }
    // Replace any older retained recording. `cleanupAudioFile` refuses to delete a retained one.
    if let replaced = retainedRecordings.retain(url) {
      cleanupAudioFile(at: replaced)
    }
    let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? nil
    DebugLogger.log(
      "CANCELLATION: Retained cancelled recording \(url.lastPathComponent) (\(size ?? 0) bytes) — recoverable from the status menu")
  }

  /// An error popup with Retry went away, or its retry started. The audio goes with it unless the
  /// status menu still offers it or a job is reading it (that job deletes it itself).
  private func retryPopupClosed(for url: URL) {
    if retainedRecordings.retryPopupClosed(for: url), !processedAudioURLs.contains(url) {
      cleanupAudioFile(at: url)
    }
  }

  /// Keeps a failed dictation through the same single slot as a cancelled one. Returns the sentence
  /// that tells the user where to find it, nil when nothing was kept. Dictation only: an instruction
  /// recording would be pasted as dictation from there.
  private func retainFailedDictation(_ url: URL, error: Error, mode: AppState.RecordingMode) -> String? {
    guard mode == .transcription, error.keepsFailedDictation else { return nil }
    retainCancelledRecording(url)
    guard cancelledRecordingURL == url else { return nil }
    // The menu item needs an idle app, which a running meeting never is.
    if isLiveMeetingActive {
      return String(
        localized: "The recording is kept until a newer one fails or is cancelled, or you quit the app: after the meeting, use Transcribe Cancelled Recording in the menu bar.")
    }
    return String(
      localized: "The recording is kept until a newer one fails or is cancelled, or you quit the app: use Transcribe Cancelled Recording in the menu bar.")
  }

  // MARK: - Transcribe Audio File

  /// "Transcribe Audio File…": pick a recording and a model, transcribe it through the same
  /// `SpeechService` entry as dictation, copy the text and file it under Meetings. The picked file
  /// is copied first because the pipeline deletes the audio it is given.
  @MainActor @objc private func transcribeAudioFile() {
    guard case .idle = appState else {
      PopupNotificationWindow.showInfo(
        "Finish the current recording first, then try again.", title: "Busy")
      return
    }
    let models = AudioFileTranscription.availableModels()
    guard
      let selected = AudioFileTranscription.initialSelection(
        stored: AudioFileTranscription.storedModel(), dictate: TranscriptionModel.loadSelected(),
        available: models)
    else {
      PopupNotificationWindow.showError(
        verbatim: String(localized: "No transcription model is ready. Add an API key or download an offline model in Settings."),
        title: "Transcription Error")
      return
    }
    guard let pick = AudioFileTranscription.pickFile(models: models, selected: selected) else { return }
    let staged: URL
    do {
      staged = try AudioFileTranscription.stagedCopy(of: pick.url)
    } catch {
      PopupNotificationWindow.showError(
        verbatim: String(localized: "The audio file could not be read.") + " " + error.localizedDescription,
        title: "Transcription Error")
      return
    }
    DebugLogger.log("AUDIO-FILE: Transcribing \(pick.url.lastPathComponent) with \(pick.model.rawValue)")
    appState = .processing(.transcribing)
    startVoiceJob(mode: .transcription, audioURL: staged, isAudioFileImport: true) { job in
      await self.runAudioFileTranscription(source: pick.url, staged: staged, model: pick.model, job: job)
    }
  }

  @MainActor
  private func runAudioFileTranscription(
    source: URL, staged: URL, model: TranscriptionModel, job: VoiceJob
  ) async {
    func finishJob() {
      if currentJob === job { currentJob = nil }
      cleanupAudioFile(at: staged)
    }
    do {
      let text = try await AudioFileTranscription.transcribeAndFinish(
        speechService: speechService, audioURL: staged, model: model)
      if isSuperseded(job) {
        cleanupAudioFile(at: staged)
        return
      }
      guard !text.isEmpty else {
        transitionToIdleAndCleanup(cleanupAudioURL: staged, clearChunkStatuses: true)
        PopupNotificationWindow.showInfo(
          "No speech was found in this recording.", customDisplayDuration: Self.noSpeechInfoDuration)
        return
      }
      clipboardManager.copyTranscriptionToClipboard(text: text, addTrailingPeriod: false)
      var savedToMeetings = false
      do {
        try AudioFileTranscription.saveMeeting(
          text: text, title: AudioFileTranscription.meetingTitle(forFileName: source.lastPathComponent),
          date: AudioFileTranscription.recordingDate(of: source))
        MeetingListService.shared.refresh()
        savedToMeetings = true
      } catch {
        DebugLogger.logError("AUDIO-FILE: Could not save meeting: \(error.logDescription)")
      }
      TranscriptionHistoryStore.shared.record(
        text, mode: "Audio File", transcriptionModel: model.rawValue,
        transcriptionModelName: model.displayName,
        audioDurationSeconds: speechService.getAudioDuration(url: staged),
        configHash: ReportConfigFingerprint.current(), appVersion: AppConstants.appVersion)
      let message = savedToMeetings
        ? String(localized: "Transcript copied · saved to Meetings") : String(localized: "Transcript copied")
      PopupNotificationWindow.dismissProcessing()
      chunkStatuses = []
      appState = appState.showSuccess(message)
      finishJob()
    } catch {
      if isSuperseded(job) || Self.isCancellation(error) {
        DebugLogger.log("CANCELLATION: Audio file transcription ended (\(type(of: error)))")
        if !isSuperseded(job) {
          transitionToIdleAndCleanup(cleanupAudioURL: staged, clearChunkStatuses: true)
        } else {
          cleanupAudioFile(at: staged)
        }
        return
      }
      DebugLogger.logError("AUDIO-FILE: Transcription failed: \(error.logDescription)")
      transitionToIdleAndCleanup(cleanupAudioURL: staged, clearChunkStatuses: true)
      PopupNotificationWindow.showError(
        verbatim: SpeechErrorFormatter.formatForUser(error), title: "Transcription Error")
    }
  }

  @objc private func transcribeCancelledRecording() {
    guard let url = cancelledRecordingURL else { return }
    guard FileManager.default.fileExists(atPath: url.path) else {
      DebugLogger.logWarning("CANCELLATION: Retained recording \(url.lastPathComponent) is gone")
      retainedRecordings.release(url)
      return
    }
    // The failure message that points here is still in the menu bar (`.feedback`) for a moment.
    guard !appState.isBusy, appState != .speaking else {
      PopupNotificationWindow.showInfo(
        "Finish the current recording first, then try again.", title: "Busy")
      return
    }
    DebugLogger.log("CANCELLATION: Re-transcribing cancelled recording \(url.lastPathComponent)")
    // Hand ownership back to the normal pipeline, which deletes the file when it is done with it.
    retainedRecordings.release(url)
    processedAudioURLs.insert(url)
    // No recording start, so no recorded paste target: copy only (see `clipboardOnlyForNextResult`).
    clipboardOnlyForNextResult = true
    appState = .processing(.transcribing)
    startVoiceJob(mode: .transcription, audioURL: url) { job in
      await self.performTranscription(audioURL: url, job: job)
    }
  }

  /// Copies the recording a template just shaped into the app data directory, replacing any previous
  /// copy, and shows "Run Again Without Template" until the ten-minute lifetime (or quit) deletes it.
  private func retainLastTemplateRecording(from audioURL: URL, templateName: String?) {
    let directory = Self.lastTemplateRecordingDirectory
    AppSupportPaths.ensureDirectoryExists(directory)
    let ext = audioURL.pathExtension
    var destination = directory.appendingPathComponent("recording")
    if !ext.isEmpty { destination.appendPathExtension(ext) }
    // Staging stays in the same unsynced folder: a crash between copy and replace must not leave
    // patient audio in the temp directory, and the launch sweep removes the staging file.
    let staging = directory
      .appendingPathComponent("staging-\(UUID().uuidString)")
      .appendingPathExtension(ext.isEmpty ? "tmp" : ext)
    do {
      try FileManager.default.copyItem(at: audioURL, to: staging)
      if FileManager.default.fileExists(atPath: destination.path) {
        _ = try FileManager.default.replaceItemAt(destination, withItemAt: staging)
      } else {
        try FileManager.default.moveItem(at: staging, to: destination)
      }
    } catch {
      try? FileManager.default.removeItem(at: staging)
      DebugLogger.logError(error, context: "DICTATION-TEMPLATE: Could not keep the recording to run again")
      return
    }
    if let previous = lastTemplateRecording?.url, previous != destination {
      try? FileManager.default.removeItem(at: previous)
    }
    let trimmed = templateName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let name = trimmed.isEmpty ? String(localized: "Template") : trimmed
    lastTemplateRecording = (destination, name)
    scheduleLastTemplateRecordingExpiry()
    updateRunAgainWithoutTemplateVisibility()
  }

  private func scheduleLastTemplateRecordingExpiry() {
    lastTemplateRecordingExpiry?.cancel()
    let work = DispatchWorkItem { [weak self] in
      self?.expireLastTemplateRecording()
    }
    lastTemplateRecordingExpiry = work
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.lastTemplateRecordingLifetime, execute: work)
  }

  private func expireLastTemplateRecording() {
    discardLastTemplateRecording()
    updateRunAgainWithoutTemplateVisibility()
  }

  /// Deletes the replay copy and forgets it. Does not touch the menu; callers that should hide
  /// the item update visibility themselves. Also the quit path, where the menu is going away.
  /// A crash never reaches this, so launch removes whatever is still in the folder.
  private func discardLastTemplateRecording() {
    lastTemplateRecordingExpiry?.cancel()
    lastTemplateRecordingExpiry = nil
    if let url = lastTemplateRecording?.url {
      try? FileManager.default.removeItem(at: url)
    }
    lastTemplateRecording = nil
  }

  /// Clears every file in `lastTemplateRecordingDirectory`. Called once setup has finished, because
  /// `cleanup()` does not run after a crash or force-quit and patient audio must not sit there
  /// until some later quit. Logged only when a file was actually removed, and never with its path
  /// or name — those logs are not a place for a recording of a patient note.
  private func removeLeftoverTemplateRecordings() {
    let directory = Self.lastTemplateRecordingDirectory
    let fm = FileManager.default
    guard let contents = try? fm.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
    ) else { return }
    var removed = false
    for url in contents {
      if (try? fm.removeItem(at: url)) != nil {
        removed = true
      }
    }
    if removed {
      DebugLogger.log("DICTATION-TEMPLATE: removed a leftover template recording")
    }
  }

  private func updateRunAgainWithoutTemplateVisibility() {
    guard let menu = statusItem?.menu else { return }
    updateRunAgainWithoutTemplateItem(in: menu)
  }

  private func updateRunAgainWithoutTemplateItem(in menu: NSMenu) {
    guard let item = menu.item(withTag: MenuTag.runAgainWithoutTemplate.rawValue) else { return }
    let saved = lastTemplateRecording
    let exists = saved.map { FileManager.default.fileExists(atPath: $0.url.path) } ?? false
    item.isHidden = !exists
    if exists, let name = saved?.templateName {
      item.toolTip = String(
        localized: "Runs your last dictation again with your Dictate Prompt system prompt instead of “\(name)”. The result is copied to the clipboard.")
    }
  }

  /// Sends the saved template recording through Dictate Prompt with no template and no selection,
  /// and copies the result to the clipboard (it is never auto-pasted).
  @objc private func runAgainWithoutTemplate() {
    guard !appState.isBusy else {
      PopupNotificationWindow.showInfo(
        "Finish the current recording first, then try again.", title: "Busy")
      return
    }
    guard let saved = lastTemplateRecording,
          FileManager.default.fileExists(atPath: saved.url.path) else {
      discardLastTemplateRecording()
      updateRunAgainWithoutTemplateVisibility()
      return
    }
    // A second file, not the retained one: the audio job deletes its input when it finishes, and
    // that must not be the copy the menu still offers. Same unsynced folder — a practice note
    // must not pass through the temp directory. The name is a UUID so a log of the job's file
    // cannot carry the template name.
    let directory = Self.lastTemplateRecordingDirectory
    AppSupportPaths.ensureDirectoryExists(directory)
    let ext = saved.url.pathExtension
    var copy = directory.appendingPathComponent(UUID().uuidString)
    if !ext.isEmpty { copy.appendPathExtension(ext) }
    do {
      try FileManager.default.copyItem(at: saved.url, to: copy)
    } catch {
      DebugLogger.logError(error, context: "DICTATION-TEMPLATE: Could not copy the recording to run again")
      return
    }
    DebugLogger.log("DICTATION-TEMPLATE: Running the last template dictation again without its template")
    processedAudioURLs.insert(copy)
    clipboardOnlyForNextResult = true
    appState = .processing(.prompting)
    startVoiceJob(mode: .prompt, audioURL: copy) { job in
      await self.performPrompting(audioURL: copy, job: job)
    }
  }

  /// Cancels a running Dictate Prompt. Reached from both the toggle shortcut and the Stop menu
  /// item, which is why it is a method rather than two copies.
  ///
  /// Passing the URL is what makes the cancellation stick: `transitionToIdleAndCleanup` drops
  /// `currentJob`, so a reply that is already in flight is recognised as stale by `runAudioJob` and
  /// dropped instead of being pasted into whatever the user has since focused. It also removes the
  /// recording.
  private func cancelInFlightPrompt() {
    ContextLogger.shared.logSignal(
      .cancelledWhileProcessing, mode: InteractionMode.prompt.rawValue, detail: cancelSignalDetail())
    let job = currentJob
    speechService.cancelPrompt()
    job?.cancel()
    transitionToIdleAndCleanup(cleanupAudioURL: job?.audioURL)
  }

  /// True when any transcription pipeline phase is active (single request or chunked).
  private var isTranscriptionProcessing: Bool { appState.isTranscriptionPipelineProcessing }

  @objc func openSettings() {
    SettingsManager.shared.toggleSettings()
  }

  @objc func openConfigurationPanel() {
    openSettings()
  }

  @objc func openChatWindow() {
    if DictationOnlyMode.blocks("Chat") { return }
    ChatWindowManager.shared.toggle()
  }

  /// Opens Chat on a new session and runs `/improve`, the same path as the empty-chat Improve chip.
  @objc private func openImproveSetup() {
    if DictationOnlyMode.blocks("Improve") { return }
    let nudge = improveNudgeVisible
    DebugLogger.log("CHAT: improve setup clicked nudge=\(nudge)")
    if nudge { improveNudgeVisible = false }
    ChatWindowManager.shared.showAndRunImprove()
  }

  /// Opens the chat window from the global shortcut. If the window is already open, closes it (same toggle behavior as the menu).
  private func openChatWindowFromShortcut() {
    if DictationOnlyMode.blocks("Chat (shortcut)") { return }
    if ChatWindowManager.shared.isWindowOpen() {
      ChatWindowManager.shared.close()
      return
    }
    ChatWindowManager.shared.show(suppressFocusLossClose: true)
  }

  // MARK: - Live Meeting Transcription
  /// Title of the meeting row in the status menu. Pure, so the three states can be tested without
  /// an `NSMenu`: a running meeting stops, a stopped one with transcript chunks resumes, and
  /// anything else starts a fresh meeting.
  static func meetingRowTitle(isActive: Bool, canResume: Bool) -> LocalizedStringResource {
    if isActive { return "Stop Meeting Transcription" }
    return canResume ? "Resume Meeting Transcription" : "Start Meeting Transcription"
  }

  /// One meeting chunk. `diarizationPrompt` selects the cloud "Speaker A:" instruction.
  /// The local path still sends a meeting prompt (`liveMeetingTranscriptionPrompt`), never the
  /// user's dictation prompt.
  private func transcribeMeetingChunk(_ url: URL, diarizationPrompt: Bool) async throws -> String {
    try await NoSpeechContext.run(.liveMeetingChunk, audioURL: url) {
      try await self.speechService.transcribe(
        audioURL: url,
        preferredModel: TranscriptionModel.loadSelectedForMeeting(),
        promptOverride: diarizationPrompt
          ? AppConstants.liveMeetingDiarizationPrompt
          : AppConstants.liveMeetingTranscriptionPrompt,
        cancellable: false,
        // A meeting chunk is background bookkeeping, so it must not drive the foreground chunk
        // pipeline — the same rule streaming dictate chunks already follow. It was doing both
        // visible halves of that: raising a "Processing Audio" → "Merging transcription
        // results…" popup pair on every chunk rotation (every 12–60 s, ~40 times in a
        // 25-minute meeting), and clobbering `appState` with `.processing(.splitting)` on top
        // of the recording state each time.
        reportsProgress: false
      )
    }
  }

  /// Hotkey handler: picks the right action based on current state.
  /// In-window buttons should post the explicit notification (start/resume/stop) instead.
  @objc func toggleLiveMeeting() {
    if DictationOnlyMode.blocks("Live Meeting") { return }
    if isLiveMeetingActive {
      stopLiveMeeting()
    } else if !LiveMeetingTranscriptStore.shared.chunks.isEmpty {
      startLiveMeeting(resuming: true)
    } else {
      startLiveMeeting(resuming: false)
    }
  }

  @objc private func startNewLiveMeeting() {
    guard !isLiveMeetingActive else {
      DebugLogger.logWarning("LIVE-MEETING: Ignoring start-new — meeting already active")
      return
    }
    startLiveMeeting(resuming: false)
  }

  @objc private func resumeLiveMeetingFromNotification() {
    guard !isLiveMeetingActive else {
      DebugLogger.logWarning("LIVE-MEETING: Ignoring resume — meeting already active")
      return
    }
    startLiveMeeting(resuming: true)
  }

  @objc private func stopLiveMeetingFromNotification() {
    guard isLiveMeetingActive else { return }
    stopLiveMeeting()
  }

  private func startLiveMeeting(resuming: Bool) {
    switch availability(.liveMeeting) {
    case .blocked(.meetingWhileBusy):
      DebugLogger.logWarning("LIVE-MEETING: Cannot start - app is busy")
      presentBlocked(.meetingWhileBusy)
      return
    case .blocked(let reason):
      presentBlocked(reason)
      return
    case .stop:
      return  // callers already guard against a running meeting
    default:
      break
    }

    guard liveMeeting.start(resuming: resuming) else { return }
    appState = .recording(.liveMeeting)
    MainActor.assumeIsolated { MeetingCallHint.dismiss() }

    ChatWindowManager.shared.show(suppressFocusLossClose: true)
    // `show()` posts the visibility change, but the session had no recorder yet when it fired.
    liveMeeting.setFastChunking(ChatWindowManager.shared.isWindowOpen())
  }

  /// At launch: if the previous run died (or was quit by a script) while a meeting was recording,
  /// either pick the meeting up again or tell the user it stopped. See `LiveMeetingRecordingMarker`.
  func resumeInterruptedMeetingIfNeeded() {
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
      guard let self else { return }
      // A dev sidecar shares the container with the main build and must never take over its marker.
      if AppConstants.isSidecarInstance { return }
      let marker = LiveMeetingRecordingMarker.read()
      let transcriptExists = marker.map {
        FileManager.default.fileExists(
          atPath: MeetingListService.transcriptURL(forStem: $0.payload.stem).path)
      } ?? false
      let action = LiveMeetingRecordingMarker.launchAction(
        payload: marker?.payload, lastAlive: marker?.lastAlive, now: Date(),
        transcriptExists: transcriptExists)
      // A fresh heartbeat from a pid that is still running is another instance recording right
      // now, not a crash to recover. Only checked when fresh: after a restart the old pid may have
      // been reused by an unrelated process, and a stale marker must still be handled.
      if case .resume = action, let payload = marker?.payload,
         LiveMeetingRecordingMarker.ownerIsAlive(pid: payload.pid) {
        DebugLogger.log(
          "LIVE-MEETING-MARKER: Marker belongs to running process \(payload.pid), leaving it alone")
        return
      }
      // A fresh session writes its own marker, so the old one always goes.
      LiveMeetingRecordingMarker.clear()

      switch action {
      case .none:
        DebugLogger.log("LIVE-MEETING-MARKER: Nothing to recover at launch")
      case .resume(let stem):
        DebugLogger.log("LIVE-MEETING-MARKER: Resuming interrupted meeting \(stem)")
        if self.resumeMeeting(stem: stem) {
          // Audio that was being recorded or transcribed at quit time is in the backlog. Transcribe
          // it now (it goes into the live transcript at its original time) and say so.
          let hasKeptAudio = !MeetingAudioBacklog.items(stem: stem).isEmpty
          let text: LocalizedStringResource = hasKeptAudio
            ? "WhisperShortcut restarted while your meeting was being recorded, so it picked up where it left off. The last seconds before the restart were kept and are being transcribed now; they will be added to the transcript."
            : "WhisperShortcut restarted while your meeting was being recorded, so it picked up where it left off. Only the few seconds of the restart itself are missing."
          PopupNotificationWindow.showInfo(
            text, title: "Meeting Recording Resumed", customDisplayDuration: 8)
          if hasKeptAudio {
            Task { @MainActor in await self.liveMeeting.retryBacklog(stems: [stem], announce: false) }
          }
        } else {
          DebugLogger.logWarning("LIVE-MEETING-MARKER: Could not resume \(stem), notifying instead")
          self.showMeetingInterruptedNotice(stem: stem)
        }
      case .notifyInterrupted(let stem):
        DebugLogger.log("LIVE-MEETING-MARKER: Meeting \(stem) was interrupted, notifying")
        self.showMeetingInterruptedNotice(stem: stem)
      }
    }
  }

  private func showMeetingInterruptedNotice(stem: String) {
    let text: LocalizedStringResource = MeetingAudioBacklog.items(stem: stem).isEmpty
      ? "WhisperShortcut was quit while your meeting was being recorded, so the recording stopped. The transcript up to that point is saved. To continue the meeting, open it and click Resume."
      : "WhisperShortcut was quit while your meeting was being recorded, so the recording stopped. The transcript up to that point is saved, and the last seconds of audio were kept on this Mac. Choose Retry Meeting Transcription in the menu bar menu to add them. To continue the meeting, open it and click Resume."
    PopupNotificationWindow.showInfo(
      text, title: "Meeting Recording Interrupted", customDisplayDuration: 10)
  }

  /// Rehydrates the live store from disk (as the Resume button does) and restarts recording.
  /// Returns true when the meeting is recording afterwards.
  private func resumeMeeting(stem: String) -> Bool {
    guard !isLiveMeetingActive, !appState.isBusy else { return false }
    let transcriptURL = MeetingListService.transcriptURL(forStem: stem)
    let transcript = (try? String(contentsOf: transcriptURL, encoding: .utf8)) ?? ""
    let summary = (try? String(
      contentsOf: MeetingListService.summaryURL(transcriptFileURL: transcriptURL),
      encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    LiveMeetingTranscriptStore.shared.rehydrateForResume(
      stem: stem,
      chunks: LiveMeetingTranscriptStore.parseTranscript(transcript),
      summary: summary,
      notes: MeetingListService.shared.loadNotes(forStem: stem))
    startLiveMeeting(resuming: true)
    return isLiveMeetingActive
  }

  private func stopLiveMeeting() {
    liveMeeting.stop()
  }

  @objc func openTranscriptsFolder() {
    let transcriptsDir = AppSupportPaths.whisperShortcutApplicationSupportURL()
      .appendingPathComponent(AppConstants.liveMeetingTranscriptDirectory)
    
    if !FileManager.default.fileExists(atPath: transcriptsDir.path) {
      do {
        try FileManager.default.createDirectory(at: transcriptsDir, withIntermediateDirectories: true)
      } catch {
        DebugLogger.logError("LIVE-MEETING: Failed to create transcripts folder: \(error)")
        return
      }
    }
    
    NSWorkspace.shared.open(transcriptsDir)
    DebugLogger.log("LIVE-MEETING: Opened transcripts folder")
  }

  /// Brings the live notes up to date immediately, forwarded to the session. Notes normally follow
  /// the transcript on their own; this fires when the user sends a chat message, so their turn sees
  /// the freshest note stream rather than one segment behind.
  @objc private func refreshLiveMeetingNotesOnDemand() {
    DispatchQueue.main.async { [weak self] in self?.liveMeeting.refreshLiveNotes(force: true) }
  }

  /// Chat window shown/hidden: switch the meeting's chunk cadence so the live view keeps up while
  /// someone is watching, and falls back to the configured (cheaper) interval when nobody is.
  @objc private func chatWindowVisibilityChanged(_ notification: Notification) {
    let visible = notification.userInfo?["visible"] as? Bool ?? false
    DispatchQueue.main.async { [weak self] in self?.liveMeeting.setFastChunking(visible) }
  }

  private func reportCandidates() -> [ResultReport.Candidate] {
    ResultReport.candidates(
      dictations: TranscriptionHistoryStore.shared.entries,
      glossaryTerms: speechService.glossaryTermsForReport(),
      offlineMode: OfflineMode.isEnabled,
      prompt: LastResultStore.shared.lastPrompt,
      readAloud: LastResultStore.shared.lastReadAloud,
      currentConfigHash: ReportConfigFingerprint.current())
  }

  @objc private func reportLastResult() {
    // Open after the status menu has finished closing, or the window lands behind the app the
    // user came from.
    DispatchQueue.main.async {
      MainActor.assumeIsolated {
        ProblemReport.open()
      }
    }
  }

  @objc private func rateApp() {
    NSWorkspace.shared.open(ReviewPrompter.writeReviewURL)
    DebugLogger.log("REVIEW: User opened App Store write-review page from menu")
  }

  /// Swaps the daily Dev build and the /Applications release. Never mid-recording: quitting would
  /// cut a dictation or a meeting, so the user is told to finish first.
  @objc private func switchDailyInstance() {
    guard let target = DailyInstanceSwitcher.target else { return }
    if appState.isRecording || appState.isProcessing || isLiveMeetingActive {
      let alert = NSAlert()
      alert.messageText = String(localized: "Finish the current recording first")
      alert.informativeText = String(
        localized: "Switching quits this instance, which would cut the recording or meeting that is running.")
      alert.addButton(withTitle: String(localized: "OK"))
      NSApp.activate(ignoringOtherApps: true)
      alert.runModal()
      return
    }
    DebugLogger.log("SWITCHER: user chose \(target.title) → \(target.url.path)")
    UserDefaults.standard.set(true, forKey: UserDefaultsKeys.shouldTerminate)
    DailyInstanceSwitcher.switchNow()
  }

  @objc private func quitApp() {
    // A deliberate Quit must not auto-resume the meeting on the next launch.
    LiveMeetingRecordingMarker.markUserQuit()
    // Set flag to indicate user wants to quit completely
    UserDefaults.standard.set(true, forKey: UserDefaultsKeys.shouldTerminate)
    // Terminate the app completely
    NSApplication.shared.terminate(nil)
  }

  // MARK: - Async Operations (Clean & Simple)

  /// Presents an error in app state and popup (and optionally dismisses processing popup first).
  private func presentError(
    shortTitle: String,
    message: String? = nil,
    dismissProcessingFirst: Bool = true,
    retryAction: (() -> Void)? = nil,
    retryActionTitle: LocalizedStringResource = "Retry",
    dismissAction: (() -> Void)? = nil,
    topUpURL: URL? = nil,
    changesAppState: Bool = true,
    showsSupport: Bool = true
  ) {
    if dismissProcessingFirst {
      PopupNotificationWindow.dismissProcessing()
    }
    if changesAppState {
      appState = appState.showError(shortTitle)
    }
    PopupNotificationWindow.showError(verbatim: message ?? shortTitle, title: .verbatim(shortTitle), retryAction: retryAction, retryActionTitle: retryActionTitle, dismissAction: dismissAction, topUpURL: topUpURL, showsSupport: showsSupport)
  }

  private static func telemetryArea(for mode: AppState.RecordingMode) -> TelemetryArea {
    switch mode {
    case .transcription: return .dictation
    case .prompt: return .prompt
    case .liveMeeting: return .meeting
    }
  }

  /// Accidental hotkey taps and near-silent recordings are misses, not failures.
  private static func isBenignNoResult(_ error: TranscriptionError) -> Bool {
    switch error {
    case .noSpeechDetected, .textTooShort: return true
    default: return false
    }
  }

  /// Unified error handler for processing errors (transcription/prompting)
  /// - Parameters:
  ///   - error: The error that occurred
  ///   - audioURL: The URL of the audio file being processed
  ///   - mode: The recording mode (.transcription or .prompt)
  @MainActor
  private func handleProcessingError(error: Error, audioURL: URL, mode: AppState.RecordingMode) async {
    await MainActor.run {
      // Dismiss any processing popup before showing error
      PopupNotificationWindow.dismissProcessing()

      // Silence / too-short speech is a benign miss, not a failure. Logging it as ERROR
      // filled errors-*.log with `TranscriptionError error 21` (noSpeechDetected) on
      // accidental hotkey taps, and the persistent error popup plus clipboard overwrite
      // covered the user's work. Same presentation as the local silence precheck.
      if let transcriptionError = error as? TranscriptionError,
        Self.isBenignNoResult(transcriptionError)
      {
        DebugLogger.log("AUDIO: Benign no-result — \(transcriptionError)")
        self.cleanupAudioFile(at: audioURL)
        self.appState = self.appState.finish()
        PopupNotificationWindow.showInfo(
          "Nothing to transcribe. Check the microphone and try again.",
          title: "Didn't catch that",
          customDisplayDuration: Self.noSpeechInfoDuration
        )
        return
      }

      // Log error to file (replaces CrashLogger)
      DebugLogger.logError(error, context: "Processing error for \(mode)", state: self.appState)
      TelemetryService.shared.failed(Self.telemetryArea(for: mode), error: error)

      let (shortTitle, errorMessage): (String, String)
      let transcriptionError: TranscriptionError?

      if let error = error as? TranscriptionError {
        transcriptionError = error
        let pair = SpeechErrorFormatter.titleAndBodyForPopup(error)
        shortTitle = pair.shortTitle
        errorMessage = pair.body
      } else {
        transcriptionError = nil
        let operationName: String
        switch mode {
        case .transcription: operationName = String(localized: "Transcription")
        case .prompt: operationName = String(localized: "Prompt")
        case .liveMeeting: operationName = String(localized: "Live meeting")
        }
        shortTitle = String(localized: "\(operationName) Error", comment: "Popup title; the argument is the kind of operation that failed")
        errorMessage = SpeechErrorFormatter.formatForUser(error)
      }

      // Determine if error is retryable
      // Includes model-preparation failures: the audio is kept and Retry offered, but nothing
      // retries them automatically (that stays `TranscriptionError.isRetryable`).
      let isRetryable = error.offersManualRetry

      // Define retry action
      let isServerError = transcriptionError?.isServerOrUnavailable ?? false
      let keptHint = self.retainFailedDictation(audioURL, error: error, mode: mode)
      // First, because the popup cuts long texts off at the end.
      let message = [keptHint, errorMessage].compactMap { $0 }.joined(separator: "\n\n")
      
      // Present error (state + popup with optional retry/dismiss/Top up); processing already dismissed above
      let url = transcriptionError?.topUpURL
      if isRetryable {
        self.retainedRecordings.retryPopupOpened(for: audioURL)
        self.appState = self.appState.showError(shortTitle)
        self.showRetryPopup(
          message: message, title: shortTitle, audioURL: audioURL, mode: mode,
          isServerError: isServerError, topUpURL: url)
      } else {
        self.presentError(shortTitle: shortTitle, message: message, dismissProcessingFirst: false, topUpURL: url)
      }
      
      // Clean up non-retryable errors immediately
      if !isRetryable && keptHint == nil {
        cleanupAudioFile(at: audioURL)
      }
    }
  }

  /// The error popup of a failed run whose audio is kept for Retry. The caller has registered the
  /// popup in `retainedRecordings`. A Retry the app is too busy for shows the popup again, so the
  /// recording never loses its button to a mistimed click.
  @MainActor
  private func showRetryPopup(
    message: String, title: String, audioURL: URL, mode: AppState.RecordingMode,
    isServerError: Bool, topUpURL: URL? = nil
  ) {
    PopupNotificationWindow.showError(
      verbatim: message, title: .verbatim(title),
      retryAction: { [weak self] in
        Task { @MainActor in
          await self?.rerunFailedRecording(audioURL: audioURL, mode: mode, isServerError: isServerError) {
            self?.showRetryPopup(
              message: message, title: title, audioURL: audioURL, mode: mode,
              isServerError: isServerError, topUpURL: topUpURL)
          }
        }
      },
      dismissAction: { [weak self] in self?.retryPopupClosed(for: audioURL) },
      topUpURL: topUpURL)
  }

  /// Re-runs a recording whose audio was kept after a failure. A live meeting owns `appState`, so
  /// a dictation or Dictate Prompt retry re-enters as a segment (`job == nil`) and never touches
  /// it. Once the meeting has ended, the original non-meeting path runs unchanged.
  @MainActor
  private func rerunFailedRecording(audioURL: URL, mode: AppState.RecordingMode, isServerError: Bool, whenBusy: () -> Void) async {
    guard FileManager.default.fileExists(atPath: audioURL.path) else {
      DebugLogger.logWarning("RETRY: Recording \(audioURL.lastPathComponent) is gone")
      retainedRecordings.release(audioURL)
      retryPopupClosed(for: audioURL)
      PopupNotificationWindow.showInfo("This recording is no longer available.")
      return
    }

    // Brief delay before retrying server errors to give the API time to recover
    if isServerError {
      DebugLogger.log("RETRY: Waiting 3s before retrying after server error...")
      try? await Task.sleep(nanoseconds: 3_000_000_000)
    }

    if isLiveMeetingActive, mode == .transcription || mode == .prompt {
      // The user is already dictating (or prompting) inside the meeting. The audio stays on disk.
      if activeMeetingSegment != nil {
        DebugLogger.logWarning("RETRY: Ignored — another run is in progress (\(self.appState))")
        whenBusy()
        PopupNotificationWindow.showInfo(
          "Finish the current recording first, then try again.", title: "Busy")
        return
      }
      processedAudioURLs.insert(audioURL)
      retainedRecordings.release(audioURL)
      retryPopupClosed(for: audioURL)
      // Same as a non-meeting retry: the popup can outlive the paste target, so copy only.
      clipboardOnlyForNextResult = true
      DebugLogger.log("RETRY: Re-running \(mode) for \(audioURL.lastPathComponent)")
      switch mode {
      case .transcription:
        beginMeetingSegment(.dictation)
        markMeetingSegmentProcessing()
        await performTranscription(audioURL: audioURL, job: nil)
      case .prompt:
        let inputs = finishedPromptInputs[audioURL] ?? FinishedPromptInputs()
        beginMeetingSegment(.prompt)
        markMeetingSegmentProcessing()
        await performPrompting(audioURL: audioURL, job: nil, inputs: inputs)
      case .liveMeeting:
        break
      }
      return
    }

    // The error popup can stay open for a long time. If the user has started a recording
    // (or another run) since, a retry must not stomp on it: the state machine would be
    // overwritten mid-recording. The audio stays on disk for a later attempt. The error
    // state itself (`.feedback`) is not busy, so a plain Retry click still works.
    guard !self.appState.isBusy else {
      DebugLogger.logWarning("RETRY: Ignored — another run is in progress (\(self.appState))")
      whenBusy()
      PopupNotificationWindow.showInfo(
        "Finish the current recording first, then try again.", title: "Busy")
      return
    }
    // `runAudioJob`'s catch tail drops the job after the popup is shown. A retry is a new
    // job, the same way `transcribeCancelledRecording` starts one.
    self.processedAudioURLs.insert(audioURL)
    retainedRecordings.release(audioURL)
    retryPopupClosed(for: audioURL)
    // The popup can outlive the recording it belongs to, and the recorded paste target may be
    // another client's note by now. Like every re-run that skips `beginAudioCapture`, the
    // result is copied only, never pasted.
    self.clipboardOnlyForNextResult = true
    DebugLogger.log("RETRY: Re-running \(mode) for \(audioURL.lastPathComponent)")
    switch mode {
    case .transcription:
      self.appState = .processing(.transcribing)
      self.startVoiceJob(mode: .transcription, audioURL: audioURL) { job in
        await self.performTranscription(audioURL: audioURL, job: job)
      }
    case .prompt:
      self.appState = .processing(.prompting)
      // Same selection as the first attempt; none on record means compose, never a fresh
      // pasteboard read.
      let inputs = self.finishedPromptInputs[audioURL] ?? FinishedPromptInputs()
      self.startVoiceJob(mode: .prompt, audioURL: audioURL) { job in
        await self.performPrompting(audioURL: audioURL, job: job, inputs: inputs)
      }
    case .liveMeeting:
      // Live meeting chunks are handled separately, no retry needed here
      break
    }
  }

  // MARK: - Shared audio-job envelope

  /// What an auto-paste did, handed back so `runAudioJob` logs `pasted` after the interaction.
  private struct AutoPasteOutcome {
    let chars: Int
    let targetBundleId: String
  }

  /// Everything that differs between the two finished-recording pipelines. What surrounds them —
  /// cancellation detection, staleness, `processedAudioURLs` bookkeeping, the `duringMeeting` fork
  /// and the cleanup ordering — is identical and lives in `runAudioJob`.
  ///
  /// The `Bool` knobs record the remaining places where the two hand-written copies had drifted
  /// apart. Staleness is deliberately no longer one of them: both pipelines now drop a result that
  /// belongs to a superseded recording.
  private struct AudioJobSpec {
    let mode: AppState.RecordingMode
    /// Used in the cancellation and meeting-segment failure log lines ("Transcription" / "Prompt").
    let logLabel: String
    /// Title of the error popup shown when the job fails during a live meeting.
    let errorTitle: String
    /// Model label rendered under the result popup.
    let modelInfo: () async -> String
    /// Writes the result to the clipboard. Transcription applies its own formatting first.
    let copyResult: (String) -> Void
    /// Shows the result popup. `title` is nil when auto-paste already delivered the text.
    let presentResult: (_ text: String, _ modelInfo: String, _ title: String?) -> Void
    /// When set, the result is handed here instead of being copied, pasted or shown. Read Aloud
    /// Prompt speaks it. Nil for Dictate and Dictate Prompt.
    var deliverInsteadOfPaste: ((String) async -> Void)? = nil
    /// Success-pill wording, selected by whether auto-paste ran.
    let successMessage: (_ didAutoPaste: Bool) -> String
    /// True when the result carries a warning the popup has to show even though the pill already
    /// confirmed the paste (Dictate Prompt's word check). Read after `produce` returns.
    var resultNeedsPopup: () -> Bool = { false }
    /// Transcription dismisses the processing popup before presenting its result; prompting never did.
    var dismissesProcessingBeforeResult = false
    /// On cancellation transcription routes through `transitionToIdleAndCleanup` (which also
    /// dismisses the popup, clears chunk state, drops the URL and removes the file); prompting
    /// finishes the state machine and cleans the file itself.
    var cancelsViaTransitionToIdle = false
    /// The text the writing-style learner sees. Dictate with cleanup passes the raw transcript, so
    /// the learner never trains on the cleanup model's wording.
    var learningText: (String) -> String = { $0 }

    /// The `InteractionLogEntry.mode` this job writes, so an outcome signal can point at the right
    /// row. Nil for modes that log no interaction (live meeting).
    var interactionLogMode: String? {
      switch mode {
      case .transcription: return InteractionMode.transcription.rawValue
      case .prompt: return InteractionMode.prompt.rawValue
      case .liveMeeting: return nil
      }
    }
  }

  /// The plain cancellation tail: finish the state machine, drop the URL, remove the file. Shared
  /// by the prompt pipeline, which handles a cancelled recording.
  /// Transcription does not use it — it routes through `transitionToIdleAndCleanup` instead, which
  /// additionally clears chunk state.
  @MainActor
  private func cancelAudioJob(logLabel: String, error: Error, audioURL: URL) async {
    DebugLogger.log("CANCELLATION: \(logLabel) task was cancelled (\(type(of: error)))")
    await MainActor.run {
      self.chunkStatuses = []
      self.appState = self.appState.finish()
      self.processedAudioURLs.remove(audioURL)
    }
    cleanupAudioFile(at: audioURL)
  }

  /// The bookkeeping that ends a job on success. Clearing chunk progress is part of "this job is
  /// over", not a per-mode option: whichever pipeline populated `chunkStatuses` (only long, chunked
  /// recordings do), leaving it set would carry stale progress into whatever the user does next.
  /// A no-op when already empty.
  @MainActor
  private func endAudioJobBookkeeping(job: VoiceJob?, audioURL: URL) {
    chunkStatuses = []
    if let job, currentJob === job {
      currentJob = nil
    }
    processedAudioURLs.remove(audioURL)
  }

  /// Runs one finished recording: produce the text, deliver it, and clean up — or handle
  /// cancellation, staleness and failure. `afterCopy` runs after the clipboard write and
  /// auto-paste (logging and history), so it cannot delay the paste. The `pasted` signal is logged
  /// after `afterCopy` so it references the interaction `afterCopy` just logged, not the previous one.
  @MainActor
  private func runAudioJob(
    _ spec: AudioJobSpec,
    audioURL: URL,
    job: VoiceJob?,
    produce: () async throws -> String,
    afterCopy: (String) async -> Void = { _ in }
  ) async {
    // Meeting segments run without a job: they can't be cancelled or superseded this way.
    let duringMeeting = job == nil
    do {
      let result = try await produce()

      // A shortcut press during processing cancels the job (the cancel paths drop `currentJob`),
      // but a result already in flight can still arrive afterwards — drop it instead of pasting a
      // cancelled result out of idle. Same staleness check as the error path below.
      let wasCancelled: Bool = await MainActor.run {
        if self.isSuperseded(job) {
          DebugLogger.log(
            "CANCELLATION: Dropping \(spec.logLabel.lowercased()) result for cancelled recording \(audioURL.lastPathComponent)")
          self.processedAudioURLs.remove(audioURL)
          return true
        }
        return false
      }
      if wasCancelled { return }

      if let deliver = spec.deliverInsteadOfPaste {
        // Spoken result: nothing is copied, pasted or popped up. The selection ⌘C already
        // overwrote the clipboard; put the user's previous contents back (no-op without a snapshot).
        await MainActor.run { [weak self] in
          self?.reviewPrompter.recordSuccessfulOperation()
        }
        PopupNotificationWindow.dismissProcessing()
        endAudioJobBookkeeping(job: job, audioURL: audioURL)
        if clipboardManager.restorePendingSnapshot(afterForeignWriteAt: NSPasteboard.general.changeCount) {
          DebugLogger.log("READ-ALOUD-PROMPT: Restored the clipboard contents from before the selection copy")
        }
        // A prompt job, never a TTS state (Read Aloud is refused while it processes): straight to idle.
        // The clipboard snapshot was restored above, so `transitionToIdleAndCleanup` is not used.
        appState = appState.finish()
        cleanupAudioFile(at: audioURL)
        await deliver(result)
        return
      }

      // Last chance to remember the user's clipboard before the result overwrites it. Dictate
      // Prompt already captured it before its synthetic ⌘C; this covers plain dictation.
      await MainActor.run { self.captureClipboardRestorePointIfEnabled() }
      spec.copyResult(result)
      if spec.mode == .transcription, !duringMeeting {
        await self.recordDictatedWritingSample(spec.learningText(result))
      }
      let pasteOutcome = await self.autoPasteIfEnabled()
      let didAutoPaste = pasteOutcome != nil
      if spec.mode == .transcription, !duringMeeting {
        // The onboarding test field shows the result even where nothing was pasted.
        await MainActor.run {
          NotificationCenter.default.post(
            name: .dictationResultDelivered, object: nil, userInfo: ["text": result])
        }
      }
      await afterCopy(result)
      if let pasteOutcome {
        ContextLogger.shared.logSignal(
          .pasted, mode: spec.interactionLogMode,
          detail: ["chars": String(pasteOutcome.chars), "targetBundleId": pasteOutcome.targetBundleId])
      }

      await MainActor.run { [weak self] in
        self?.reviewPrompter.recordSuccessfulOperation()
      }

      let modelInfo = await spec.modelInfo()

      await MainActor.run {
        if spec.dismissesProcessingBeforeResult {
          PopupNotificationWindow.dismissProcessing()
        }
        // When auto-paste ran, the pill fade-out is enough. When text stayed on the clipboard
        // (App Store build, or auto-paste off / no Accessibility), always show an explicit
        // ⌘V cue — otherwise users conclude dictation "did nothing" (text is in the clipboard).
        if didAutoPaste {
          // `duringMeeting` is listed explicitly because a segment's pill leaves with its recording
          // phase (see `updateRecordingIndicator`), so by now it is gone — without this a dictation
          // inside a meeting would raise a result popup over the meeting view, while the identical
          // dictation outside one shows nothing but the pasted text. A popup the result needs
          // (the Offline "Not in your dictation" warning) still shows during a meeting.
          if spec.resultNeedsPopup() || (!RecordingIndicatorManager.shared.isVisible && !duringMeeting) {
            spec.presentResult(result, modelInfo, nil)
          }
        } else {
          spec.presentResult(result, modelInfo, PasteTargetPolicy.copiedHint)
        }
        if duringMeeting {
          self.clearMeetingSegment()
        } else {
          self.appState = self.appState.showSuccess(spec.successMessage(didAutoPaste))
        }
        self.endAudioJobBookkeeping(job: job, audioURL: audioURL)
      }

      cleanupAudioFile(at: audioURL)
    } catch {
      // Nothing will be pasted, so drop the remembered clipboard — restoring it during some
      // later job would silently undo whatever the user copied in the meantime.
      await MainActor.run { self.clipboardManager.discardRestorePoint() }
      if Self.isCancellation(error) {
        if isSuperseded(job) {
          // The cancel path already reset the state machine and the popups. Touching `appState`
          // now could finish a recording the user started since; only this job's file is left.
          DebugLogger.log("CANCELLATION: \(spec.logLabel) task ended after its job was cancelled")
          processedAudioURLs.remove(audioURL)
          cleanupAudioFile(at: audioURL)
        } else if duringMeeting {
          DebugLogger.log("CANCELLATION: \(spec.logLabel) task was cancelled (\(type(of: error)))")
          await MainActor.run {
            self.clearMeetingSegment()
            self.processedAudioURLs.remove(audioURL)
          }
          cleanupAudioFile(at: audioURL)
        } else if spec.cancelsViaTransitionToIdle {
          DebugLogger.log("CANCELLATION: \(spec.logLabel) task was cancelled (\(type(of: error)))")
          // Also dismisses the popup, clears chunk state, drops the job and removes the file.
          await MainActor.run {
            self.transitionToIdleAndCleanup(cleanupAudioURL: audioURL, clearChunkStatuses: true)
          }
        } else {
          // Cancelled from inside SpeechService rather than by a cancel path: the job is over.
          if let job, currentJob === job { currentJob = nil }
          await cancelAudioJob(logLabel: spec.logLabel, error: error, audioURL: audioURL)
        }
        return
      }

      let isStale: Bool = await MainActor.run {
        if self.isSuperseded(job) {
          DebugLogger.log(
            "CANCELLATION: Ignoring \(spec.logLabel.lowercased()) error for stale audio URL \(audioURL.lastPathComponent)")
          self.processedAudioURLs.remove(audioURL)
          self.cleanupAudioFile(at: audioURL)
          return true
        }
        return false
      }
      if isStale { return }

      if duringMeeting {
        DebugLogger.logError("MEETING-SEGMENT: \(spec.logLabel) failed: \(error.logDescription)")
        let keepAudioForRetry = error.offersManualRetry
          && (spec.mode == .transcription || spec.mode == .prompt)
        let keptHint = retainFailedDictation(audioURL, error: error, mode: spec.mode)
        let message = [keptHint, SpeechErrorFormatter.formatForUser(error)]
          .compactMap { $0 }.joined(separator: "\n\n")
        await MainActor.run {
          self.clearMeetingSegment()
          self.processedAudioURLs.remove(audioURL)
          if keepAudioForRetry {
            DebugLogger.log("MEETING-SEGMENT: Keeping audio for manual retry")
            let isServerError = (error as? TranscriptionError)?.isServerOrUnavailable ?? false
            self.retainedRecordings.retryPopupOpened(for: audioURL)
            self.showRetryPopup(
              message: message, title: spec.errorTitle, audioURL: audioURL, mode: spec.mode,
              isServerError: isServerError)
          } else {
            PopupNotificationWindow.showError(
              verbatim: message, title: .verbatim(spec.errorTitle))
          }
        }
        if !keepAudioForRetry && keptHint == nil {
          cleanupAudioFile(at: audioURL)
        }
      } else {
        await handleProcessingError(error: error, audioURL: audioURL, mode: spec.mode)
        await MainActor.run {
          self.chunkStatuses = []
          if let job, self.currentJob === job {
            self.currentJob = nil
          }
          self.processedAudioURLs.remove(audioURL)
        }
      }
    }
  }

  // MARK: - Dictate Live

  /// Dictate Live's shortcut and menu item (plans/active/live-dictate-insert.md): text at the
  /// cursor after every short pause, Dragon-style. Starting needs offline Parakeet (downloaded, Apple
  /// silicon) or a cloud model with its API key, and the Accessibility permission; stopping,
  /// cancelling and "busy" behave exactly like the Dictate shortcut, so either key ends either recording.
  @objc func toggleLiveDictation() {
    #if APP_STORE
    return
    #else
    guard case .start = availability(.dictate) else {
      toggleTranscription()
      return
    }
    if let reason = liveUnavailableReason() {
      presentLiveUnavailable(reason)
      return
    }
    startLiveDictation()
    #endif
  }

  #if !APP_STORE
  private func liveUnavailableReason() -> LiveDictation.Unavailable? {
    let model = TranscriptionModel.loadSelected()
    return LiveDictation.unavailableReason(
      model: model, downloaded: model.isOfflineModelAvailable(),
      hasCredential: model.hasRequiredCredential,
      appleSilicon: LiveDictation.isAppleSilicon, duringMeeting: isLiveMeetingActive)
  }

  private func presentLiveUnavailable(_ reason: LiveDictation.Unavailable) {
    DebugLogger.log("LIVE-DICTATE: Not started (\(reason))")
    let dictationOnly = DictationOnlyMode.isEnabled
    let model = TranscriptionModel.loadSelected().offlineModelType
    // Normally called from the key handlers on the main thread; hop there when it is not.
    let show = { [reason] in
      let downloadRunning = MainActor.assumeIsolated {
        model.map { ModelManager.shared.downloadingModels.contains($0) } ?? false
      }
      PopupNotificationWindow.showInfo(
        verbatim: reason.message(dictationOnly: dictationOnly, downloadRunning: downloadRunning),
        title: LiveDictation.Unavailable.popupTitle(dictationOnly: dictationOnly), customDisplayDuration: 6)
    }
    if Thread.isMainThread { show() } else { DispatchQueue.main.async(execute: show) }
  }

  @discardableResult
  private func startLiveDictation() -> Bool {
    guard AccessibilityPermissionManager.hasAccessibilityPermission() else {
      DebugLogger.logWarning("LIVE-DICTATE: Not started — Accessibility permission missing")
      AccessibilityPermissionManager.requestAtUseTime(for: .dictateLive)
      return false
    }
    let model = TranscriptionModel.loadSelected()
    ContextLogger.shared.noteDictationStart(autoPasteAvailable: true)
    ConnectionPrewarmer.prewarm(for: model)
    discardStreamingSession()  // also drops any earlier live session

    // The same target `beginAudioCapture` records, taken here so the session exists before the
    // recorder starts: a start that fails at once (mic permission denied) then reaches
    // `discardStreamingSession` with this session in place instead of leaving it for the next
    // normal Dictate.
    let target = Self.pasteTarget(of: NSWorkspace.shared.frontmostApplication)
    liveTargetBundleId = target?.bundleId
    let readCaret = FocusedTextContext.characterBeforeCaret()
    let caret = LiveDictation.LastInsertion.seed(
      caret: readCaret, last: lastLiveInsertion, frontmostBundle: target?.bundleId, now: Date())
    if caret != readCaret {
      DebugLogger.log("LIVE-DICTATE: Caret context from last dictation (\(caret.logKind))")
    } else {
      DebugLogger.log("LIVE-DICTATE: Caret context \(caret.logKind)")
    }
    // The new session records its own ending; the old memory is spent either way.
    forgetLastLiveInsertion()
    let ownWindowAtStart = Self.ownFocusedTextWindowNumber()
    let speechService = self.speechService
    // A delayed restore from the previous Dictate would otherwise rewrite the clipboard mid-session.
    pasteGeneration += 1
    // A cancelled delayed restore still holds the user's clipboard. Take that point; snapshotting
    // now would capture the previous dictation's result and leave the old point for the next Dictate.
    liveClipboardSnapshot = Self.restoreClipboardEnabled
      ? (clipboardManager.takePendingRestore() ?? clipboardManager.snapshot()) : nil
    livePiecesUsedPasteboard = false
    let punctuationMode = PunctuationMode.effective(
      stored: .current, isOffline: model.isOffline, duringMeeting: false)
    livePunctuationMode = punctuationMode
    let timedMarks = model.isOffline
    liveTimedMarks = timedMarks
    liveDictationSession = LiveDictationSession(
      decode: { [weak self] url in
        let text = try await Self.decodeLivePiece(
          url, speechService: speechService, punctuationMode: punctuationMode, timedMarks: timedMarks)
        await MainActor.run { self?.notePieceHeard(url, text: text) }
        return text
      },
      insert: { [weak self] text in
        guard let self else { return false }
        return await self.insertLivePiece(text, target: target, ownWindowAtStart: ownWindowAtStart)
      },
      holdsPeriods: punctuationMode != .spokenOnly,
      caret: caret,
      decodesConcurrently: !model.isOffline)
    DebugLogger.log("LIVE-DICTATE: Starting (target \(target?.bundleId ?? "none"))")
    beginAudioCapture(mode: .transcription, rotation: .currentLive())
    recording?.isLiveDictation = true
    return isDictationRecordingActive()
  }
  #endif

  /// Remembers how this dictation ended so the next one can space and case its first piece when
  /// Accessibility cannot read the field. Any click, any key and any switch to another app forgets
  /// it again. The monitor exists only while a memory does, is installed after the last ⌘V of the
  /// dictation has been delivered, and looks at no key or character.
  private func rememberLastLiveInsertion(_ text: String) {
    forgetLastLiveInsertion()
    guard !AppConstants.isSidecarInstance,
      let memory = LiveDictation.LastInsertion.make(
        insertedText: text, bundleId: liveTargetBundleId, now: Date())
    else { return }
    lastLiveInsertion = memory
    // A global monitor also sees the synthesized ⌘V of our own paste. The last one is long
    // delivered (`livePieceGapDelay` after it), the grace period covers any straggler.
    lastInsertionArmedAt = Date().addingTimeInterval(0.3)
    lastInsertionEventMonitor = NSEvent.addGlobalMonitorForEvents(
      matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]
    ) { [weak self] _ in
      Task { @MainActor in
        guard let self, Date() >= self.lastInsertionArmedAt else { return }
        self.forgetLastLiveInsertion(reason: "input")
      }
    }
    lastInsertionActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
    ) { [weak self] note in
      let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
      guard let self, app?.bundleIdentifier != self.lastLiveInsertion?.bundleId else { return }
      self.forgetLastLiveInsertion(reason: "app switch")
    }
    DebugLogger.log("LIVE-DICTATE: Remembering how the dictation ended for the next one")
  }

  private func forgetLastLiveInsertion(reason: String? = nil) {
    if let monitor = lastInsertionEventMonitor {
      NSEvent.removeMonitor(monitor)
      lastInsertionEventMonitor = nil
    }
    if let observer = lastInsertionActivationObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(observer)
      lastInsertionActivationObserver = nil
    }
    if lastLiveInsertion != nil, let reason {
      DebugLogger.log("LIVE-DICTATE: Forgot the last dictation (\(reason))")
    }
    lastLiveInsertion = nil
  }

  /// One piece through the normal transcription path — Parakeet or the selected cloud model —
  /// the glossary-echo check, then the spoken layout commands. "" when the piece held no speech.
  /// `timedMarks` is true for Parakeet, which has token timings; a cloud model has none.
  /// Internal so the test-profile WAV harness runs this function unchanged. `transcribe` is given
  /// the URL as-is; the caller passes a copy when the file must survive.
  static func decodeLivePiece(
    _ url: URL, speechService: SpeechService, punctuationMode: PunctuationMode, timedMarks: Bool = true
  ) async throws -> String {
    do {
      let text = try await NoSpeechContext.run(.streamingChunk, audioURL: url) {
        // A text with a gap counts as a failed piece, never as "the complete text".
        try await PartialTranscriptionReport.requiringComplete {
          try await speechService.transcribe(
            audioURL: url, cancellable: false, reportsProgress: false, punctuationMode: punctuationMode)
        }
      }
      return LiveDictation.finishPiece(text, mode: punctuationMode, timedMarks: timedMarks)
    } catch TranscriptionError.noSpeechDetected {
      return ""
    } catch ChunkedTranscriptionError.partialSuccess(let text, let failedChunks) {
      throw ChunkedTranscriptionError.partialSuccess(
        text: LiveDictation.finishPiece(text, mode: punctuationMode, timedMarks: timedMarks),
        failedChunks: failedChunks)
    }
  }

  /// May a Dictate Live piece go in right now? Only into the app that was in front when the
  /// recording started (`PasteTargetPolicy`, never by pulling it forward mid-dictation), never
  /// without a recorded target, and never into a secure (password) field.
  @MainActor
  private func livePieceMayGoIn(target: PasteTarget?, ownWindowAtStart: Int?) -> Bool {
    guard target != nil, !IsSecureEventInputEnabled() else { return false }
    let ownTextWindow = Self.ownFocusedTextWindowNumber()
    return PasteTargetPolicy.action(
      frontmost: Self.pasteTarget(of: NSWorkspace.shared.frontmostApplication), recorded: target,
      own: Self.ownPasteTarget,
      ownTextFieldStillFocused: ownTextWindow != nil && ownTextWindow == ownWindowAtStart) == .pasteNow
  }

  /// Puts one Dictate Live piece at the cursor, or returns false when it has to wait. Text that
  /// waits goes in when the app is back (`retryHeld`) or ends on the clipboard — it is never typed
  /// into another app, which could hold another patient's record.
  @MainActor
  private func insertLivePiece(_ text: String, target: PasteTarget?, ownWindowAtStart: Int?) async -> Bool {
    guard livePieceMayGoIn(target: target, ownWindowAtStart: ownWindowAtStart),
      AccessibilityPermissionManager.hasAccessibilityPermission()
    else { return false }
    #if !APP_STORE
    // Chromium's renderer sometimes drops a synthesized ⌘V, and the pasteboard read cannot show
    // it. Typed Unicode key events always arrive, and leave the pasteboard alone.
    if LiveTextTyping.isChromium(bundleID: target?.bundleId) {
      let started = Date()
      let chunkCount = typeLivePiece(text)
      let ms = Int(Date().timeIntervalSince(started) * 1000)
      DebugLogger.log(
        "LIVE-DICTATE: Typed \(text.count) chars into \(target?.bundleId ?? "unknown") in \(ms) ms (chunks=\(chunkCount))"
      )
      notePasteOutcome(pasted: true, targetBundleId: target?.bundleId)
      let remaining = AppConstants.livePieceGapDelay - Date().timeIntervalSince(started)
      if remaining > 0 { try? await Task.sleep(for: .seconds(remaining)) }
      return true
    }
    #endif
    livePiecesUsedPasteboard = true
    clipboardManager.copyLivePiece(text: text)
    try? await Task.sleep(for: .milliseconds(50))
    // Checked again right before ⌘V: a ⌘Tab in the last 50 ms must not send the piece elsewhere.
    guard livePieceMayGoIn(target: target, ownWindowAtStart: ownWindowAtStart) else { return false }
    let postedAt = Date()
    simulatePaste()
    let front = NSWorkspace.shared.frontmostApplication
    // The receiving app reads the pasteboard when it handles ⌘V; the next piece must not replace
    // it first. The read is the proof of delivery: the piece sits on the pasteboard as a lazy
    // provider. Unread after 600 ms → one more ⌘V (Chrome sometimes drops the first one).
    if await clipboardManager.waitForLivePieceRead(timeout: 0.6) {
      DebugLogger.log(
        "LIVE-DICTATE: Target read the piece after \(clipboardManager.livePieceReadLatencyMs ?? -1) ms")
    } else if livePieceMayGoIn(target: target, ownWindowAtStart: ownWindowAtStart) {
      simulatePaste()
      let read = await clipboardManager.waitForLivePieceRead(timeout: 0.6)
      DebugLogger.log(
        "LIVE-DICTATE: Target did not read the piece; resent ⌘V (read=\(read))")
      if !read { DebugLogger.log("LIVE-DICTATE: Target never read the piece") }
    } else {
      DebugLogger.log("LIVE-DICTATE: Target never read the piece")
    }
    // A short gap: the restore margin (`clipboardRestoreDelay`) would stall live text. Never
    // shorter in total than before the read check existed.
    let remaining = AppConstants.livePieceGapDelay - Date().timeIntervalSince(postedAt)
    if remaining > 0 { try? await Task.sleep(for: .seconds(remaining)) }
    DebugLogger.log(
      "LIVE-DICTATE: Inserted \(text.count) chars into \(front?.bundleIdentifier ?? "unknown")")
    notePasteOutcome(pasted: true, targetBundleId: front?.bundleIdentifier ?? target?.bundleId)
    return true
  }

  /// Puts back what was on the clipboard before Dictate Live started ("Restore clipboard" on),
  /// unless the user copied something since.
  private func restoreLiveClipboard() {
    guard let snapshot = liveClipboardSnapshot else { return }
    liveClipboardSnapshot = nil
    if clipboardManager.restore(snapshot) {
      DebugLogger.log("LIVE-DICTATE: Restored the clipboard contents from before dictation")
    }
  }

  /// "Clear clipboard after paste" for Dictate Live, with restore off: after the last piece has had
  /// `clipboardRestoreDelay` to be read, empty the pasteboard unless something else wrote to it.
  private func clearLiveClipboardAfterLastPiece() {
    guard !Self.restoreClipboardEnabled, Self.clearClipboardEnabled,
      let ownCount = clipboardManager.lastOwnWriteChangeCount
    else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + AppConstants.clipboardRestoreDelay) {
      guard NSPasteboard.general.changeCount == ownCount else { return }
      NSPasteboard.general.clearContents()
      DebugLogger.log("LIVE-DICTATE: Cleared clipboard after last piece")
    }
  }

  /// A piece of the running dictation came back: update the pill's "Still recording".
  private func notePieceHeard(_ url: URL, text: String) {
    recording?.speechWatch.pieceHeard(url, text: text)
    updateStillRecordingHint()
  }

  /// Dictate only. Dictate Prompt transcribes after Stop, and its card already holds attention.
  private func updateStillRecordingHint() {
    guard let recording, !recording.stopRequested,
      case .recording(.transcription) = presentedState
    else { return }
    RecordingIndicatorManager.shared.updateStillRecording(recording.speechWatch.showsHint)
  }

  /// Hands a rotated or final dictate chunk to streaming and Dictate Live, inside this
  /// recording's trace job so a parallel meeting chunk cannot join its raw output.
  private func deliverDictationChunk(url: URL, index: Int, isSilent: Bool, isFinal: Bool) {
    if let startedAt = recording?.startedAt {
      recording?.speechWatch.pieceEnded(
        url, at: Date().timeIntervalSince(startedAt), isSilent: isSilent)
      updateStillRecordingHint()
    }
    let deliver = {
      if isFinal {
        self.dictateStreamingSession?.addFinalChunk(url: url, index: index, isSilent: isSilent)
      } else {
        self.dictateStreamingSession?.addChunk(url: url, index: index, isSilent: isSilent)
      }
      if self.recording?.isLiveDictation == true {
        self.liveDictationSession?.add(url, isSilent: isSilent)
      }
    }
    if let job = recording?.traceJobID {
      SpeechService.$requestTraceJob.withValue(job, operation: deliver)
    } else {
      deliver()
    }
  }

  /// Writes one history row, including the model trace for `traceJob`.
  private func recordTranscriptionHistory(
    _ text: String,
    mode: String,
    modelRaw: String,
    modelName: String,
    since: Date,
    traceJob: UUID,
    glossaryEchoRemoved: [String]? = nil,
    templateName: String? = nil,
    templateID: UUID? = nil,
    selectedText: String? = nil,
    selectionCaptured: Bool? = nil,
    userInstruction: String? = nil,
    frontAppBundleId: String? = nil,
    styleExamples: Int? = nil,
    styleContext: String? = nil,
    memoryStyleRules: Int? = nil,
    preCleanupText: String? = nil,
    cleanupOutcome: String? = nil
  ) {
    let trace = speechService.recordedTrace(job: traceJob)
    TranscriptionHistoryStore.shared.record(
      text, mode: mode, transcriptionModel: modelRaw, transcriptionModelName: modelName,
      glossaryEchoRemoved: glossaryEchoRemoved,
      rawOutput: trace.rawOutput, audioDurationSeconds: trace.audioDurationSeconds,
      templateName: templateName, templateID: templateID,
      promptChars: trace.promptChars, promptHash: trace.promptHash,
      configHash: ReportConfigFingerprint.current(), appVersion: AppConstants.appVersion,
      selectedText: selectedText, selectionCaptured: selectionCaptured,
      userInstruction: userInstruction, frontAppBundleId: frontAppBundleId,
      styleExamples: styleExamples, styleContext: styleContext,
      memoryStyleRules: memoryStyleRules,
      preCleanupText: preCleanupText, cleanupOutcome: cleanupOutcome)
  }

  /// After Stop: insert the rest, then finish the dictation like Dictate does — history, usage
  /// log, success pill — without pasting the whole text a second time.
  @MainActor
  private func performLiveDictation(
    audioURL: URL, job: VoiceJob, session: LiveDictationSession, traceJobID: UUID? = nil
  ) async {
    let traceJob = traceJobID ?? UUID()
    defer {
      if liveDictationSession === session { liveDictationSession = nil }
    }
    let service = self.speechService
    let model = TranscriptionModel.loadSelected()
    let outcome: LiveDictationSession.Outcome
    do {
      outcome = try await SpeechService.$requestTraceJob.withValue(traceJob) {
        try await session.finish(deliveredAudio: audioURL)
      }
    } catch {
      // Only a cancel ends here. The cancel path reset the state and kept the recording.
      DebugLogger.log("LIVE-DICTATE: Ended by cancellation")
      if isSuperseded(job) {
        processedAudioURLs.remove(audioURL)
      } else {
        transitionToIdleAndCleanup(cleanupAudioURL: audioURL, clearChunkStatuses: true)
        if currentJob === job { currentJob = nil }
      }
      return
    }
    if isSuperseded(job) {
      processedAudioURLs.remove(audioURL)
      return
    }

    var finalText = outcome.text
    var notice: String?
    var keepRecording = false
    if outcome.failedPieces > 0 {
      // A piece is missing from the document. The whole recording, decoded once, is the full copy.
      liveClipboardSnapshot = nil
      let whole = try? await SpeechService.$suppressRequestTrace.withValue(true) {
        try await Self.decodeLivePiece(
          audioURL, speechService: service, punctuationMode: livePunctuationMode, timedMarks: liveTimedMarks)
      }
      if isSuperseded(job) {
        processedAudioURLs.remove(audioURL)
        return
      }
      if let whole, !whole.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        finalText = whole
        clipboardManager.copyToClipboard(text: whole)
        notePasteOutcome(
          pasted: false,
          targetBundleId: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
        notice = String(
          localized: "Part of the dictation could not be inserted live. The complete text is on the clipboard.")
      } else {
        // No silent gap: say so, and keep the audio for "Transcribe Cancelled Recording".
        keepRecording = true
        notice = String(
          localized: "Part of the dictation could not be transcribed. Please check the text. The recording is kept: use Transcribe Cancelled Recording in the menu bar.")
      }
    } else if !outcome.heldText.isEmpty {
      liveClipboardSnapshot = nil
      clipboardManager.copyToClipboard(text: outcome.heldText.trimmingCharacters(in: .whitespaces))
      notePasteOutcome(
        pasted: false,
        targetBundleId: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
      notice = String(
        localized: "The end of the dictation was not inserted because another app was in front. It is on the clipboard.")
    } else if !outcome.text.isEmpty {
      rememberLastLiveInsertion(outcome.text)
      if liveClipboardSnapshot != nil {
        restoreLiveClipboard()
      } else {
        // Like Dictate: the whole result stays on the clipboard for a second ⌘V.
        clipboardManager.copyToClipboard(text: outcome.text)
        clearLiveClipboardAfterLastPiece()
      }
    } else {
      restoreLiveClipboard()
    }
    liveClipboardSnapshot = nil

    let hasText = !finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    if hasText {
      let modelName = await service.getTranscriptionModelInfo()
      if isSuperseded(job) {
        processedAudioURLs.remove(audioURL)
        return
      }
      recordTranscriptionHistory(
        finalText, mode: "Dictation", modelRaw: model.rawValue, modelName: modelName,
        since: session.startedAt, traceJob: traceJob)
      ContextLogger.shared.logTranscription(
        result: finalText, model: modelName, transcriptionModel: model.rawValue)
      let insertedChars = outcome.text.count - outcome.heldText.count
      if insertedChars > 0 {
        ContextLogger.shared.logSignal(
          .pasted, mode: InteractionMode.transcription.rawValue,
          detail: ["chars": String(insertedChars), "targetBundleId": pasteTargetAtRecordStart?.bundleId ?? "unknown"])
      }
      reviewPrompter.recordSuccessfulOperation()
    }

    if let notice {
      PopupNotificationWindow.showInfo(verbatim: notice, title: "Dictate Live", customDisplayDuration: 12)
    }
    if hasText && outcome.failedPieces == 0 {
      appState = appState.showSuccess(String(localized: "Inserted at the cursor"))
    } else {
      appState = appState.finish()
    }
    chunkStatuses = []
    if currentJob === job { currentJob = nil }
    processedAudioURLs.remove(audioURL)

    if keepRecording {
      retainCancelledRecording(audioURL)
      return
    }
    measureLiveDrift(inserted: outcome.text, failedPieces: outcome.failedPieces, audioURL: audioURL)
  }

  /// How much did cutting at pauses cost against decoding the whole file? Logged as counts only,
  /// then the recording is deleted. Waits until the app has been idle for a while and skips the
  /// measurement otherwise: the decode shares the Parakeet engine (~0.5 s per minute of audio), and
  /// a dictation the user starts must never queue behind it. Cloud models skip it entirely: a second
  /// upload of the whole recording would cost money. That decision uses the model captured at
  /// session start (`liveTimedMarks`), not a model loaded again here.
  private func measureLiveDrift(inserted: String, failedPieces: Int, audioURL: URL) {
    let service = self.speechService
    let punctuationMode = livePunctuationMode
    let timedMarks = liveTimedMarks
    Task { @MainActor [weak self] in
      defer { self?.cleanupAudioFile(at: audioURL) }
      guard timedMarks else {
        DebugLogger.log("LIVE-DICTATE: drift measurement skipped — cloud model")
        return
      }
      guard failedPieces == 0, !inserted.isEmpty else { return }
      try? await Task.sleep(for: .seconds(10))
      guard let self, !self.appState.isRecording, !self.appState.isProcessing else {
        DebugLogger.log("LIVE-DICTATE: drift measurement skipped — the app is busy")
        return
      }
      let decoded = try? await SpeechService.$suppressRequestTrace.withValue(true) {
        try await Self.decodeLivePiece(
          audioURL, speechService: service, punctuationMode: punctuationMode, timedMarks: timedMarks)
      }
      guard let whole = decoded else { return }
      let drift = LiveDictation.drift(inserted: inserted, wholeFile: whole)
      DebugLogger.log(
        "LIVE-DICTATE: drift insertedWords=\(drift.insertedWords) wholeFileWords=\(drift.wholeFileWords) "
          + "wordEditDistance=\(drift.editDistance)")
    }
  }

  /// `job` is nil for a live-meeting segment.
  @MainActor
  private func performTranscription(audioURL: URL, job: VoiceJob?, traceJobID: UUID? = nil) async {
    let traceJob = traceJobID ?? UUID()
    let duringMeeting = job == nil
    // Capture the session but leave the property set: cancelInFlightTranscription must
    // still be able to cancel it while we await the chunk transcripts below. Cleared on
    // exit (identity-checked so a newer recording's session is never clobbered).
    let streamingSession: DictateStreamingSession? = await MainActor.run { self.dictateStreamingSession }
    let recordingPeakDb: Float = await MainActor.run { self.audioRecorder.lastPeakPowerDb }
    defer {
      Task { @MainActor [weak self] in
        guard let self else { return }
        if self.dictateStreamingSession === streamingSession {
          self.dictateStreamingSession = nil
        }
      }
    }

    let transcriptionModelForCapture = TranscriptionModel.loadSelected()
    // Measured up front, while the source WAV still exists: a rapid next recording's
    // beginSession()/cleanup() can delete the delivered chunk/merged file before the result is
    // logged (the same race that used to break audio-sample capture, ~2% of dictations).
    let recordingDurationMs = AudioDuration.milliseconds(audioURL)
    // Taken before transcription starts, so strips logged by this dictation (and not an earlier
    // one) can be attached to its history entry.
    let dictationStart = Date()
    // Streaming chunks are transcribed while the user is still talking, before `dictationStart`.
    let traceSince = streamingSession?.startedAt ?? dictationStart
    // Job start to transcript ready (the same span a Dictate Prompt row reports as `latencyMs`);
    // set in `produce`, read in `afterCopy`.
    var transcriptLatencyMs: Int?
    // Dictate with "Clean up dictation": raw transcript and outcome of step 2, read in `afterCopy`.
    var rawBeforeCleanup: String?
    var cleanupOutcome: DictationCleanup.Outcome?
    // Filled when part of a long recording failed for good and the rest is delivered anyway.
    let partialReport = PartialTranscriptionReport()
    // "Only when spoken" is an offline-dictation setting; meeting segments keep model punctuation.
    let punctuationMode = PunctuationMode.effective(
      stored: .current, isOffline: transcriptionModelForCapture.isOffline, duringMeeting: duringMeeting)
    var spec = AudioJobSpec(
      mode: .transcription,
      logLabel: "Transcription",
      errorTitle: String(localized: "Transcription Error"),
      modelInfo: { await self.speechService.getTranscriptionModelInfo() },
      copyResult: {
        self.clipboardManager.copyTranscriptionToClipboard(
          text: $0, addTrailingPeriod: punctuationMode == .automatic)
      },
      presentResult: { text, info, title in
        if partialReport.isPartial {
          PopupNotificationWindow.showPartialTranscription(
            pasteHint: title, duringMeeting: self.isLiveMeetingActive)
        } else if let title {
          PopupNotificationWindow.showTranscriptionResponse(text, modelInfo: info, title: .verbatim(title))
        } else {
          PopupNotificationWindow.showTranscriptionResponse(text, modelInfo: info)
        }
      },
      successMessage: { $0 ? String(localized: "Transcription copied to clipboard") : PasteTargetPolicy.copiedHint },
      dismissesProcessingBeforeResult: true,
      cancelsViaTransitionToIdle: true)
    spec.learningText = { cleaned in rawBeforeCleanup ?? cleaned }
    spec.resultNeedsPopup = { partialReport.isPartial }

    await runAudioJob(
      spec,
      audioURL: audioURL,
      job: job,
      produce: {
        try await SpeechService.$requestTraceJob.withValue(traceJob) {
        let stopTime = CFAbsoluteTimeGetCurrent()
        let transcript: String
        let streamed = try await streamingSession?.finalTranscript()
        if let streamed, streamingSession?.hasGap != true {
          let waitMs = (CFAbsoluteTimeGetCurrent() - stopTime) * 1000
          DebugLogger.logSpeech(
            "SPEED: STREAMING-DICTATE: Transcript ready \(String(format: "%.0f", waitMs))ms after stop")
          transcript = streamed
        } else {
          // Single-shot: non-Gemini model, no rotation happened, or (part of) a chunk failed —
          // transcribe the merged WAV exactly as before streaming existed. A `streamed` text
          // with a gap is only delivered when this fails too.
          // Names already written in the focused field, GPT Transcribe only (spelling hint).
          // Terms only, never logged; nil in the App Store build and for meetings.
          var fieldTerms: [String]?
          #if !APP_STORE
          if !duringMeeting, transcriptionModelForCapture == .openAIGPTTranscribe,
            DictationPreferences.dictateFieldHintEnabled
          {
            let result = await Task.detached(priority: .userInitiated) {
              FocusedFieldSnapshot.readResult()
            }.value
            if let snapshot = result.snapshot {
              let terms = DictationFieldHint.terms(fromTextBeforeCaret: snapshot.textBeforeCaret)
              DebugLogger.log(
                "DICTATE-FIELD-HINT: \(terms.count) term(s) from field (app=\(result.bundleID ?? "unknown"))")
              fieldTerms = terms.isEmpty ? nil : terms
            } else {
              DebugLogger.log("DICTATE-FIELD-HINT: no readable field (\(result.reason))")
            }
          }
          #endif
          let hintTerms = fieldTerms
          transcript = try await NoSpeechContext.run(
            duringMeeting ? .meetingSegment : .dictation, audioURL: audioURL, peakDb: recordingPeakDb
          ) {
            try await DictationFieldHint.$current.withValue(hintTerms) {
              try await partialReport.collecting(fallback: streamed) {
                try await self.speechService.transcribe(
                  audioURL: audioURL, cancellable: !duringMeeting, punctuationMode: punctuationMode)
              }
            }
          }
          // Before the shared success path, which deletes every recording that is not retained.
          if partialReport.isPartial {
            await MainActor.run { self.retainCancelledRecording(audioURL) }
          }
        }
        transcriptLatencyMs = Int(Date().timeIntervalSince(dictationStart) * 1000)
        // Offline Dictate, on the joined transcript so a command at a chunk edge still attaches.
        // Cloud text is unchanged. Same steps as Dictate Live (`OfflineTranscriptFinisher`).
        let finished = OfflineTranscriptFinisher.finish(
          transcript, model: transcriptionModelForCapture, mode: punctuationMode)
        // Optional step 2 (Dictate only): a text model from the same provider cleans the text.
        guard !duringMeeting, DictationPreferences.dictateCleanupEnabled,
          DictationCleanup.cleanupModel(for: transcriptionModelForCapture) != nil,
          DictationCleanup.shouldRun(transcript: finished)
        else { return finished }
        await MainActor.run {
          if self.appState.isProcessing { self.appState = .processing(.cleaning) }
        }
        let outcome = await DictationCleanup.clean(
          finished, transcriptionModel: transcriptionModelForCapture,
          glossary: self.speechService.glossaryTermsForReport(),
          spokenPunctuationOnly: punctuationMode == .spokenOnly)
        try Task.checkCancellation()
        cleanupOutcome = outcome
        switch outcome {
        case .cleaned(let text, _, _):
          rawBeforeCleanup = finished
          return text
        case .fellBack(let reason, _):
          if reason == .timeout {
            ContextLogger.shared.logSignal(
              .requestTimedOut, mode: RequestOrigin.transcription.rawValue,
              detail: ["phase": "dictation-cleanup"])
          }
          return finished
        case .skipped:
          return finished
        }
        }
      },
      afterCopy: { result in
        // Recorded regardless of the interaction-logging toggle (that one gates *persistence*
        // inside the store) so "Copy Last Transcription" always works for the current session.
        let modelDisplayName = await self.speechService.getTranscriptionModelInfo()
        self.recordTranscriptionHistory(
          result, mode: "Dictation", modelRaw: transcriptionModelForCapture.rawValue,
          modelName: modelDisplayName, since: traceSince, traceJob: traceJob,
          glossaryEchoRemoved: self.speechService.glossaryEchoStrips(since: dictationStart),
          preCleanupText: rawBeforeCleanup, cleanupOutcome: cleanupOutcome?.label)
        ContextLogger.shared.logTranscription(
          result: result,
          model: modelDisplayName,
          transcriptionModel: transcriptionModelForCapture.rawValue,
          durationMs: recordingDurationMs,
          latencyMs: transcriptLatencyMs
        )
      })
  }

  /// `job` is nil for a live-meeting segment. `inputs.selection` is the capture taken for this
  /// recording; nil means nothing was selected (or the selection is read from a screenshot), and
  /// the turn runs as compose.
  @MainActor
  private func performPrompting(
    audioURL: URL,
    job: VoiceJob?,
    inputs: FinishedPromptInputs = FinishedPromptInputs(),
    traceJobID: UUID? = nil
  ) async {
    let instruction = inputs.quickActionInstruction
    let isEditQuickAction = inputs.isEditQuickAction
    let templateInstruction = inputs.templateInstruction
    let templateName = inputs.templateName
    let templateID = inputs.templateID
    let recordingWasSilent = inputs.recordingWasSilent
    let selection = inputs.selection
    let speakResult = inputs.speakResult
    let traceJob = traceJobID ?? UUID()
    // Words of the on-device reply the dictation does not contain (Offline Mode only). They
    // replace the result popup with a warning; the pasted text is never touched.
    var undictatedWords: [String] = []
    var spec = AudioJobSpec(
      mode: .prompt,
      logLabel: "Prompt",
      errorTitle: String(localized: "Dictate Prompt Error"),
      modelInfo: { self.speechService.getPromptModelInfo() },
      copyResult: { self.clipboardManager.copyToClipboard(text: $0) },
      presentResult: { text, info, title in
        if !undictatedWords.isEmpty {
          PopupNotificationWindow.showUndictatedWords(undictatedWords, pasteHint: title)
        } else if let title {
          PopupNotificationWindow.showPromptResponse(text, modelInfo: info, title: .verbatim(title))
        } else {
          PopupNotificationWindow.showPromptResponse(text, modelInfo: info)
        }
      },
      successMessage: { $0 ? String(localized: "AI response copied to clipboard") : PasteTargetPolicy.copiedHint })
    spec.resultNeedsPopup = { !speakResult && !undictatedWords.isEmpty }
    if speakResult {
      spec.deliverInsteadOfPaste = { text in
        await MainActor.run { self.readAloud(text) }
      }
    }

    let promptStartedAt = Date()
    await runAudioJob(
      spec,
      audioURL: audioURL,
      job: job,
      produce: {
        // Bounded by the copy poll (≤ 0.5 s after the shortcut press), so in practice already
        // resolved by the time a recording has been spoken and stopped. The field snapshot is
        // the same capture, including on a retry.
        let selectedText: String?
        let fieldContext: FocusedFieldSnapshot?
        let fieldAllowsWindowImage: Bool
        if let selection {
          async let text = selection.value()
          async let field = selection.fieldValue()
          async let allowsImage = selection.fieldAllowsWindowImage()
          selectedText = await text
          fieldContext = await field
          fieldAllowsWindowImage = await allowsImage
        } else {
          selectedText = nil
          fieldContext = nil
          fieldAllowsWindowImage = true
        }
        let result = try await SpeechService.$requestTraceJob.withValue(traceJob) {
          try await self.speechService.executePrompt(
            audioURL: audioURL, mode: .togglePrompting, instruction: instruction,
            isEditQuickAction: isEditQuickAction, templateInstruction: templateInstruction,
            templateName: templateName, selectedText: selectedText,
            recordingWasSilent: recordingWasSilent,
            selectionIsFromService: selection?.isFromService ?? false,
            fieldContext: fieldContext,
            fieldAllowsWindowImage: fieldAllowsWindowImage,
            outputIsSpoken: speakResult)
        }
        if !speakResult {
          undictatedWords = self.speechService.lastPromptUnsupportedWords
          if self.speechService.lastPromptReplyTruncated {
            // The text is still pasted; the user just has to know its end may be missing.
            await MainActor.run { PopupNotificationWindow.showReplyTruncated() }
          }
        }
        return result
      },
      afterCopy: { result in
        let identity = self.speechService.selectedPromptModelIdentity()
        let isTemplate = templateInstruction != nil
        self.recordTranscriptionHistory(
          result,
          mode: isTemplate ? "Template" : "Dictate Prompt",
          modelRaw: identity.rawValue,
          modelName: identity.displayName,
          since: promptStartedAt, traceJob: traceJob,
          templateName: isTemplate ? templateName : nil,
          templateID: isTemplate ? templateID : nil,
          selectedText: isTemplate ? nil : self.speechService.lastPromptSelectedText,
          selectionCaptured: isTemplate ? nil : self.speechService.lastPromptSelectionCaptured,
          userInstruction: isTemplate ? nil : self.speechService.lastPromptUserInstruction,
          frontAppBundleId: isTemplate ? nil : self.pasteTargetAtRecordStart?.bundleId,
          styleExamples: isTemplate ? nil : self.speechService.lastPromptStyleExamples,
          styleContext: isTemplate ? nil : self.speechService.lastPromptStyleContext,
          memoryStyleRules: isTemplate ? nil : self.speechService.lastPromptMemoryStyleRules)
        #if !APP_STORE
        if !isTemplate, self.speechService.lastPromptSelectionCaptured == true {
          PromptSelectionContextPrompt.scheduleAfterEditRun { [weak self] in
            guard let self else { return true }
            return self.appState.isBusy || self.appState == .speaking || self.isLiveMeetingActive
          }
        }
        #endif
        // A spoken result is not a writing sample and is not kept as a template recording.
        guard !speakResult else { return }
        // Keep the audio when this run was a template turn. A meeting segment has no job.
        guard templateInstruction != nil, job != nil, self.speechService.lastPromptAppliedTemplate else {
          return
        }
        self.retainLastTemplateRecording(from: audioURL, templateName: templateName)
      })
  }

  /// True if the error represents a user-initiated cancellation — Swift's `CancellationError`,
  /// `URLError(.cancelled)`, or the bridged `NSURLErrorCancelled`. Cancellation is a normal
  /// operation and must never surface as an error popup with "Contact Support".
  private static func isCancellation(_ error: Error) -> Bool {
    if error is CancellationError { return true }
    if let urlError = error as? URLError, urlError.code == .cancelled { return true }
    let nsError = error as NSError
    if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return true }
    return false
  }

  @objc private func apiKeyUpdated() {
    // Update menu state when API key changes
    DispatchQueue.main.async {
      self.updateUI()
    }
  }

  @objc private func shortcutsChanged(_ notification: Notification) {
    if let newConfig = notification.object as? ShortcutConfig {
      currentConfig = newConfig
      DispatchQueue.main.async {
        // Recreate menu with updated shortcuts; keep the delegate so review prompts still fire.
        let menu = self.createMenu()
        menu.delegate = self
        self.statusItem?.menu = menu
        self.updateUI()
      }
    }
  }

  @objc private func modelChanged(_ notification: Notification) {
    if let newModel = notification.object as? TranscriptionModel {
      speechService.setModel(newModel)
      // Picking an offline model is the user saying they want to dictate with it. Downloading it
      // then and there is what every comparable app does; making them find a Download button in a
      // second section is how you end up dictating into a model that is not there.
      if newModel.isOffline, let offlineModelType = newModel.offlineModelType {
        prepareModelInBackground(ModelManager.shared, offlineModelType, label: "offline", reason: "selection")
      }
      // Qwen3-ASR is on-device but not an `OfflineModelType` (see `TranscriptionModels`), so it
      // needs its own branch — otherwise selecting it left the user to find the download row.
      if newModel == .qwen3ASR, Qwen3ModelType.asr.isOfferable {
        prepareModelInBackground(Qwen3ModelManager.shared, Qwen3ModelType.asr, label: "Qwen3-ASR", reason: "selection")
      }
      if let cohereType = newModel.cohereModelType, cohereType.isOfferable {
        prepareModelInBackground(
          CohereModelManager.shared, cohereType, label: "Cohere", reason: "selection")
      }
    }
  }

  @objc private func promptModelChanged(_ notification: Notification) {
    guard let newModel = notification.object as? PromptModel,
          let mlxType = newModel.localMLXModelType
    else { return }
    prepareModelInBackground(LocalLLMModelManager.shared, mlxType, label: "MLX", reason: "selection")
  }

  /// Loads an offline model in the background, downloading it first only when asked to.
  ///
  /// `downloadIfMissing` is the difference between the two callers: choosing a model is a request
  /// for it, so that path fetches it; starting the app is not, so that path only warms what is
  /// already on disk. Failures are logged and not surfaced — nobody asked for this to happen right
  /// now, and the dictation path reports properly if the model is still missing when it matters.
  /// Downloads (if allowed) and loads an on-device model without blocking anything.
  ///
  /// Silent on purpose: the user did not ask for a multi-gigabyte download to start right now,
  /// and the dictation, Dictate Prompt and Chat paths all report progress properly when the
  /// model is still missing at the moment it actually matters. WhisperKit at launch passes
  /// `downloadIfMissing: false` for the same reason; MLX always fetches because both of its
  /// callers are a deliberate selection.
  private func prepareModelInBackground<M: DownloadableModel>(
    _ store: ModelStore<M>, _ type: M, label: String, reason: String, downloadIfMissing: Bool = true
  ) {
    Task { @MainActor in
      let alreadyThere = store.isModelAvailable(type)
      guard alreadyThere || downloadIfMissing else {
        DebugLogger.log(
          "MENU-BAR: \(type.displayName) is selected but not downloaded — leaving it that way "
            + "(\(reason)); the next dictation will offer to fetch it")
        return
      }
      DebugLogger.log(
        "MENU-BAR: Preparing \(label) model \(type.displayName) in background (\(reason), "
          + "\(alreadyThere ? "downloaded" : "needs download"))")
      do {
        try await store.ensureReady(type)
        DebugLogger.logSuccess("MENU-BAR: \(label) model \(type.displayName) ready")
      } catch is CancellationError {
        DebugLogger.log("MENU-BAR: \(label) prepare cancelled for \(type.displayName)")
      } catch {
        DebugLogger.logError(
          "MENU-BAR: Could not prepare \(label) \(type.displayName): \(error.localizedDescription)")
      }
    }
  }

  @objc private func rateLimitWaiting(_ notification: Notification) {
    guard let waitTime = notification.userInfo?["waitTime"] as? TimeInterval else { return }
    let waitSeconds = Int(ceil(waitTime))
    DebugLogger.log("MENU-BAR: Rate limit detected, showing wait notification for \(waitSeconds)s")
    PopupNotificationWindow.showProcessing(
      "Rate limited by API. Automatically retrying in \(waitSeconds) seconds...",
      title: "⏳ Waiting for API"
    )
  }

  @objc private func rateLimitResolved() {
    DebugLogger.log("MENU-BAR: Rate limit wait complete, dismissing notification")
    PopupNotificationWindow.dismissProcessing()
  }

  // MARK: - Utility

  /// Dismisses processing popup, optionally cleans up one audio URL and chunk statuses, then transitions to idle.
  private func transitionToIdleAndCleanup(cleanupAudioURL: URL? = nil, clearChunkStatuses: Bool = false) {
    PopupNotificationWindow.dismissProcessing()
    // A cancelled job never pastes, so any clipboard it remembered must not outlive it.
    clipboardManager.discardRestorePoint()
    if clearChunkStatuses {
      chunkStatuses = []
    }
    if let url = cleanupAudioURL {
      if currentJob?.audioURL == url {
        currentJob = nil
      }
      cleanupAudioFile(at: url)
      processedAudioURLs.remove(url)
    }
    let wasTTS = isTTSRunning
    appState = appState.finish()
    if wasTTS {
      NotificationCenter.default.post(name: .ttsDidStop, object: nil)
    }
  }

  /// Safely removes an audio file, logging any errors. Already-gone files are a normal
  /// outcome (cancel and completion paths can both try to clean the same recording).
  private func cleanupAudioFile(at url: URL?) {
    if let url {
      let forget = {
        _ = self.finishedPromptInputs.removeValue(forKey: url)
      }
      if Thread.isMainThread {
        forget()
      } else {
        DispatchQueue.main.async(execute: forget)
      }
    }
    guard let url = url, FileManager.default.fileExists(atPath: url.path) else { return }
    // The retained cancelled recording outlives its job on purpose (see `retainCancelledRecording`);
    // the cancelled job's own cleanup tail must not delete it. `retainedRecordings` is main-only;
    // the off-main callers (live-meeting chunks) never hold such a URL.
    if Thread.isMainThread, retainedRecordings.contains(url) {
      DebugLogger.logDebug("Keeping retained cancelled recording: \(url.lastPathComponent)")
      return
    }
    do {
      try FileManager.default.removeItem(at: url)
      DebugLogger.logDebug("Cleaned up audio file: \(url.lastPathComponent)")
    } catch {
      DebugLogger.logWarning("Failed to clean up audio file \(url.lastPathComponent): \(error.logDescription)")
    }
  }
  
  /// Tracks the outer Read Aloud pipeline (rewrite + TTS + playback handoff). `speechService.cancelTTS()`
  /// only aborts the inner TTS network call; cancelling this handle also kills the rewrite stage and
  /// stops a not-yet-started TTS from racing past a user-initiated Stop.
  private var currentReadAloudTask: Task<Void, Never>?
  /// A logged Read Aloud request that has neither finished playing nor been stopped, so a Stop
  /// is logged once and only for a request that exists.
  private var readAloudRequestIsOpen = false

  /// Tears down an active Read Aloud session and posts `ttsDidStop` so chat/menu UI reset.
  private func finishReadAloudSession(
    cancelNetworkWork: Bool = true,
    stopPlayback: Bool = true,
    transitionToIdle: Bool = true,
    userStopped: Bool = false
  ) {
    // The user ended a reading that had not finished: a verdict on the `readAloud` row.
    if userStopped, readAloudRequestIsOpen {
      readAloudRequestIsOpen = false
      ContextLogger.shared.logSignal(.readAloudStopped, mode: InteractionMode.readAloud.rawValue)
    }
    // Capture BEFORE `transitionToIdleAndCleanup` flips `appState` to idle. It only posts
    // `ttsDidStop` when leaving a TTS-synthesizing state (`isTTSRunning == true`); for the
    // audio-playing path the prior state is `.speaking` and it won't post on its own.
    let transitionWillPostStop = transitionToIdle && isTTSRunning
    // Stop first when playback is being torn down. `refuseFurtherChunks` closes the stream once
    // chunks have been scheduled, so a producer error or cancel can let those buffers finish and
    // then end the session. After `stop()` nothing is scheduled, so an explicit Stop stays a
    // teardown and does not take that completion path. If the queue had already drained, the
    // refusal ends playback itself and stays silent (no `onPlaybackCompleted`), so the single
    // `ttsDidStop` below is the only one and the error path never flashes "Audio playback completed".
    // If buffers are still playing (or paused), `onPlaybackCompleted` posts the one `ttsDidStop`
    // once they drain, so this method must not post it as well.
    if stopPlayback {
      ttsPlayback.stop()
    }
    ttsPlayback.refuseFurtherChunks()
    let playbackStillDraining = ttsPlayback.isPlaying
    // While refused-but-undrained audio still plays the request is open (a Stop is a real stop;
    // `onPlaybackCompleted` clears it on drain); otherwise an error/cancel path just ended it.
    if !playbackStillDraining { readAloudRequestIsOpen = false }
    currentReadAloudTask?.cancel()
    if cancelNetworkWork {
      speechService.cancelTTS()
    }
    if transitionToIdle {
      transitionToIdleAndCleanup()
    }
    // Post `ttsDidStop` exactly once. Skip when `transitionToIdleAndCleanup` already did
    // (the synthesizing path); post explicitly otherwise — audio-playing toggle-off, or
    // in-task catch paths that skip the transition entirely.
    if Self.finishShouldPostStop(
      transitionPostedStop: transitionWillPostStop, playbackStillDraining: playbackStillDraining)
    {
      NotificationCenter.default.post(name: .ttsDidStop, object: nil)
    }
  }

  /// Whether `finishReadAloudSession` itself posts `ttsDidStop`. Never when the transition already
  /// did, and never while refused-but-undrained audio is still playing: that playback's
  /// `onPlaybackCompleted` owns the single stop notification.
  static func finishShouldPostStop(transitionPostedStop: Bool, playbackStillDraining: Bool) -> Bool {
    !transitionPostedStop && !playbackStillDraining
  }

  /// Handles the "Read Aloud is already busy — treat this trigger as Stop" cases. Returns true
  /// when the trigger was consumed as a stop (caller should `return`), false when the caller
  /// should proceed to start a new Read Aloud.
  private func attemptReadAloudToggleOff() -> Bool {
    switch availability(.readAloudChat) {
    case .stop:
      if isTTSRunning {
        finishReadAloudSession(userStopped: true)
      } else {
        // With progressive playback, audio can already be playing while later chunks are still
        // being synthesized, so Stop has to kill the network work too — unless the stream is
        // already closed, in which case there is nothing left to cancel.
        finishReadAloudSession(cancelNetworkWork: !ttsPlayback.isStreamClosed, userStopped: true)
      }
      return true
    case .ignored(.otherProcessing):
      DebugLogger.logWarning("READ-ALOUD: ignoring — another operation is processing")
      return true
    default:
      return false
    }
  }

  /// Drives the Read Aloud pipeline: sets app state, posts `ttsDidStart`, and runs the producer,
  /// which streams synthesized chunks back through the sink it is handed. Playback therefore starts
  /// on the first chunk instead of after the merge; the producer's returned `Data` is only used as
  /// a fallback for producers that never emit a chunk. The producer call runs inside
  /// `currentReadAloudTask` so a subsequent Stop trigger can cancel it mid-flight.
  /// - Parameter text: What is about to be spoken, before any Smart Rewrite; its length seeds the
  ///   scrubber's provisional total (`TTSPlaybackSession.begin(expectedCharacters:)`).
  private func beginReadAloudProcessing(
    text: String,
    producer: @escaping (_ onChunkReady: @escaping (Data, Int, Int) -> Void) async throws -> Data
  ) {
    if let type = ReadAloudPreferences.model.qwen3ModelType,
       !Qwen3ModelManager.shared.isModelAvailable(type) {
      let isDownloading = MainActor.assumeIsolated {
        Qwen3ModelManager.shared.downloadingModels.contains(type)
      }
      DebugLogger.log(
        "READ-ALOUD: Qwen3 voice \(type.displayName) not downloaded (downloading=\(isDownloading)) — not starting")
      let message = isDownloading
        ? String(localized: "The voice is still downloading. Read Aloud works once the download is done. Dictation keeps working in the meantime.")
        : String(localized: "The voice is not downloaded yet. Download it in Settings → Read Aloud.")
      PopupNotificationWindow.showInfo(
        verbatim: message,
        title: "Read Aloud",
        customDisplayDuration: 6)
      return
    }
    appState = .processing(.ttsProcessing)
    NotificationCenter.default.post(name: .ttsDidStart, object: nil)
    TelemetryService.shared.started(.readAloud)
    // One row per user request, here at the single entry every Read Aloud path goes through.
    let readAloudModel = ReadAloudPreferences.model
    let frontmost = NSWorkspace.shared.frontmostApplication
    let isOwnApp = frontmost?.isCurrentProcess == true
    ContextLogger.shared.logReadAloud(
      text: text, model: readAloudModel.rawValue, voice: ReadAloudPreferences.voice(for: readAloudModel),
      app: frontmost.flatMap { isOwnApp ? nil : InteractionTargetApp(bundleId: $0.bundleIdentifier, name: $0.localizedName) })
    LastResultStore.shared.recordReadAloud(.init(
      ts: Date(),
      text: text,
      model: readAloudModel.rawValue,
      voice: ReadAloudPreferences.voice(for: readAloudModel)))
    readAloudRequestIsOpen = true
    let playbackGeneration = ttsPlayback.begin(expectedCharacters: text.count)

    currentReadAloudTask = Task { [weak self] in
      do {
        // `ChunkTTSService` invokes this on the main actor, in playback order.
        let audioData = try await producer({ [weak self] pcm, index, total in
          self?.ttsPlayback.enqueue(pcm, index: index, totalChunks: total, generation: playbackGeneration)
        })
        // Must check on the read-aloud task, not inside MainActor.run (different task context).
        guard !Task.isCancelled else {
          DebugLogger.log("CANCELLATION: Read Aloud producer finished after cancel — skipping playback")
          // attemptReadAloudToggleOff already flipped state to idle when Stop fired, but a late
          // `mergingStarted` callback may have re-entered a `.processing` state on top of that —
          // without this, the menu bar would stay busy until the next user action, blocking
          // every other shortcut.
          await MainActor.run { [weak self] in
            guard let self, self.isTTSRunning else { return }
            self.finishReadAloudSession(cancelNetworkWork: false, stopPlayback: false)
          }
          return
        }
        await MainActor.run { [weak self] in
          guard let self else { return }
          PopupNotificationWindow.dismissProcessing()
          if self.ttsPlayback.hasScheduledChunks {
            // Streaming path: audio is already playing. Just declare the stream finished so the
            // last buffer's completion can tear the session down.
            self.ttsPlayback.closeStream()
          } else {
            // No chunk ever arrived (a producer that doesn't stream). Play the merged result.
            self.ttsPlayback.play(audioData: audioData)
          }
        }
      } catch {
        if Self.isCancellation(error) {
          DebugLogger.log("CANCELLATION: Read Aloud task was cancelled (\(type(of: error)))")
          await MainActor.run { [weak self] in
            guard let self, self.isTTSRunning else { return }
            self.finishReadAloudSession(cancelNetworkWork: false, stopPlayback: false)
          }
          return
        }
        DebugLogger.logError("READ-ALOUD-ERROR: \(error.logDescription)")
        TelemetryService.shared.failed(.readAloud, error: error)
        let userMessage: String
        let shortTitle: String
        if let chunkedError = error as? ChunkedTTSError,
           case .allChunksFailed(let errors) = chunkedError,
           let firstError = errors.first?.error as? TranscriptionError {
          userMessage = SpeechErrorFormatter.format(firstError)
          shortTitle = SpeechErrorFormatter.shortStatus(firstError)
        } else if let transcriptionError = error as? TranscriptionError {
          userMessage = SpeechErrorFormatter.format(transcriptionError)
          shortTitle = SpeechErrorFormatter.shortStatus(transcriptionError)
        } else {
          userMessage = SpeechErrorFormatter.formatForUser(error)
          shortTitle = SpeechErrorFormatter.shortStatusForUser(error)
        }
        await MainActor.run { [weak self] in
          self?.finishReadAloudSession(cancelNetworkWork: false, stopPlayback: false, transitionToIdle: false)
          self?.presentError(shortTitle: shortTitle, message: userMessage, dismissProcessingFirst: true)
        }
      }
      // Intentionally don't nil-out `currentReadAloudTask` here: the next `beginReadAloudProcessing`
      // call overwrites it, and `cancel()` on an already-finished Task is a no-op. Nilling it out
      // through an awaited main-actor hop would race against a fresh Read Aloud trigger that may
      // have already replaced this slot during the suspension.
    }
  }

  private func readAloud(_ text: String) {
    if attemptReadAloudToggleOff() { return }
    let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedText.isEmpty else { return }
    // Chat-reply path: the text is LLM-generated prose intended for human reading, so skip the
    // Smart Rewrite Gemini call. The global-selection path keeps the default (true) because a
    // selection can be code/markdown/log-output.
    beginReadAloudProcessing(text: trimmedText) { [speechService] onChunkReady in
      try await speechService.readProseAloud(trimmedText, onChunkReady: onChunkReady)
    }
  }

  /// Ensures the permission Dictate Prompt needs for the current selection-capture mode is granted,
  /// and starts capturing this recording's selection. In screenshot-selection mode (App Store build)
  /// this gates on Screen Recording — the selection is read from a screenshot, so we abort before
  /// recording audio when it's missing — and returns no capture. Otherwise it gates on
  /// Accessibility and copies the selection via ⌘C. `ready` is false (after showing guidance) when
  /// the required permission is missing.
  ///
  /// The returned capture is the ONLY source of selected text for this recording: a selection
  /// counts only when the pasteboard demonstrably changed for it. Nothing selected → the capture
  /// resolves to nil and the turn runs as compose, instead of feeding the model whatever was copied
  /// last (in a practice: possibly the previous patient's note).
  private func prepareDictatePromptSelection(
    logPrefix: String, model: PromptModel
  ) -> (ready: Bool, selection: DictatePromptSelectionCapture?) {
    if model.dictatePromptSelectionPermission == .screenRecording {
      if PermissionStatusChecker.status(for: .screenRecording) != .granted {
        DebugLogger.logWarning("\(logPrefix): Screen Recording missing — Dictate Prompt needs it for the screenshot")
        Self.showScreenRecordingPermissionError()
        return (false, nil)
      }
      return (true, nil)
    }
    // A local model in the App Store build: the selection comes from the clipboard, but the
    // synthetic ⌘C is exactly the Accessibility permission this build exists to avoid. The user
    // copies first. The clipboard counts as a selection only if it changed since the last Dictate
    // Prompt took its decision (or since launch) and the change was not the app's own result copy
    // or restore — see `DictatePromptSelectionDecision.clipboardIsFreshSelection` for the residual
    // risk (a stale copy the user made by hand still looks fresh).
    if model.dictatePromptSelectionPermission == nil {
      let current = NSPasteboard.general.changeCount
      let fresh = DictatePromptSelectionDecision.clipboardIsFreshSelection(
        currentChangeCount: current,
        lastConsumedChangeCount: lastConsumedPromptClipboardChangeCount,
        lastOwnWriteChangeCount: clipboardManager.lastOwnWriteChangeCount)
      lastConsumedPromptClipboardChangeCount = current
      let text = fresh ? NSPasteboard.general.string(forType: .string) : nil
      let selection = DictatePromptSelectionCapture.resolved(text)
      DebugLogger.log(
        "\(logPrefix): Local model, no synthetic ⌘C in this build — "
          + (fresh ? "clipboard changed since the last run, using it as the selection"
            : "clipboard unchanged or our own write, running as compose"))
      return (true, selection)
    }
    if !AccessibilityPermissionManager.checkPermissionForPromptUsage(for: .dictatePrompt) { return (false, nil) }
    // Snapshot before the synthetic ⌘C, not after: from here on the pasteboard holds the
    // user's selection, so a later snapshot would "restore" that instead of what they copied.
    captureClipboardRestorePointIfEnabled()
    // At press time, on the main actor: a WhisperShortcut window in front receives the ⌘C.
    let ownAppFrontmost = NSWorkspace.shared.isOwnAppFrontmost
    if ownAppFrontmost {
      DebugLogger.log("\(logPrefix): WhisperShortcut window was frontmost at press — ⌘C cannot see the other app's selection")
    }
    let selection = DictatePromptSelectionCapture(ownAppWasFrontmost: ownAppFrontmost)
    #if !APP_STORE
    // The field as it is at shortcut press, before ⌘C moves the selection. Counts and the
    // bundle id only — the text itself is never logged.
    // Opt-in: field text and the window picture are both off by default. Read on the main actor.
    let sendsField = DictationPreferences.promptSendsFocusedFieldTextEnabled
    let sendsWindow = DictationPreferences.screenshotInPromptModeEnabled
    // The app in front now, before the card or any other window of ours shows.
    let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
    if !sendsField && !sendsWindow {
      DebugLogger.log("PROMPT-CONTEXT: field text and front window both off, field not read")
      selection.resolveField(nil)
    } else {
      Task.detached(priority: .userInitiated) {
        let result = FocusedFieldSnapshot.readResult(frontmostPID: frontmostPID)
        if !sendsField {
          // Read only for the password-field / password-manager check; the text is dropped here.
          DebugLogger.log(
            "PROMPT-CONTEXT: field text off, field read only for the password check (app=\(result.bundleID ?? "unknown"))")
          selection.resolveField(nil, allowsWindowImage: result.allowsWindowImage)
        } else if let field = result.snapshot {
          let bundleID = result.bundleID ?? "unknown"
          DebugLogger.log("PROMPT-CONTEXT: field read (\(field.totalCount) chars, app=\(bundleID))")
          selection.resolveField(field)
        } else {
          DebugLogger.log("PROMPT-CONTEXT: no readable field (\(result.reason))")
          selection.resolveField(nil, allowsWindowImage: result.allowsWindowImage)
        }
      }
    }
    #endif
    // The capture is held strongly by this task, so it always resolves within the deadline
    // and a waiting job can never hang on it. The late watch is logging only and must not
    // delay that resolve.
    Task { @MainActor in
      switch await copySelection(logPrefix: logPrefix, watchLateCopy: true) {
      case .selected(let text):
        selection.resolve(text)
      case .editorLineCopy, .nothing:
        selection.resolve(nil)
      }
    }
    return (true, selection)
  }


  #if !APP_STORE
  /// Appends whatever the user has selected to the Glossary.
  ///
  /// Still no model and no network, so it works in Offline Mode, where every model-driven learning
  /// route is switched off. The selection is the correct spelling and is stored verbatim. New: the
  /// last dictation (`TranscriptionHistoryStore.mostRecent`, at most 10 minutes old) is searched
  /// for the word most similar to a single-word selection (`GlossaryMisheard`); that word is what
  /// the engine heard and is stored as `Term (not "heard")`, which the Parakeet vocabulary guard
  /// accepts below its 0.6 similarity floor ("Lasse" for "Lasègue").
  @objc internal func addSelectionToGlossary() {
    guard AccessibilityPermissionManager.checkPermissionForPromptUsage(for: .glossary) else { return }
    // A Dictate Prompt job may already hold the restore point; on "nothing selected" only a point
    // taken here is dropped, never that job's.
    let ownsRestorePoint = captureClipboardRestorePointIfEnabled()

    Task { @MainActor in
      switch await self.copySelection(logPrefix: "GLOSSARY") {
      case .selected(let selection):
        var misheard: String?
        if let last = TranscriptionHistoryStore.shared.mostRecent {
          misheard = GlossaryMisheard.misheardForm(
            correct: SystemPromptsStore.normaliseTerm(selection), dictation: last.text,
            dictationDate: last.ts, isKnownWord: GlossaryFastLearner.isKnownWordInDictationLanguages)
        }
        self.reportGlossaryAppend(
          SystemPromptsStore.shared.appendToWhisperGlossary(
            selection, misheard: misheard, source: .glossaryShortcut))
        // `restorePendingSnapshot()` compares against our own last write. A synthetic ⌘C is
        // another app's write, so that guard can never pass — name the foreign change count.
        if self.clipboardManager.restorePendingSnapshot(
          afterForeignWriteAt: NSPasteboard.general.changeCount)
        {
          DebugLogger.log("GLOSSARY: Restored the clipboard contents from before the selection copy")
        }
      case .editorLineCopy, .nothing:
        DebugLogger.log("GLOSSARY: Nothing copied — no selection to add")
        if ownsRestorePoint { self.clipboardManager.discardRestorePoint() }
        PopupNotificationWindow.showInfo(
          "Select the correctly spelled term first, then press the shortcut again.",
          title: "Nothing Selected")
      }
    }
  }
  #endif

  private func reportGlossaryAppend(_ result: SystemPromptsStore.GlossaryAppendResult) {
    switch result {
    case .added(let term):
      TelemetryService.shared.count(.glossaryAdd, .used)
      PopupNotificationWindow.showInfo("\"\(term)\" added to your Glossary.", title: "Glossary")
    case .learned(let term, let misheard):
      TelemetryService.shared.count(.glossaryAdd, .used)
      PopupNotificationWindow.showInfo(
        "\"\(term)\" added to your Glossary (heard as \"\(misheard)\").",
        title: "Glossary")
    case .duplicate(let term):
      PopupNotificationWindow.showInfo("\"\(term)\" is already in your Glossary.", title: "Glossary")
    case .notATerm(let text):
      PopupNotificationWindow.showInfo(
        "Select a single term — a name or a piece of jargon — not a sentence. The Glossary is a spelling reference, and a whole sentence in it makes every dictation worse.",
        title: "Not a Glossary Term")
      DebugLogger.log("GLOSSARY: Rejected selection of \(text.count) chars")
    case .budgetExceeded(let term):
      PopupNotificationWindow.showInfo(
        "Your Glossary is full — Whisper only reads the first ~224 tokens of it, so \"\(term)\" would never be used. Remove terms you no longer need in Settings → Dictate.",
        title: "Glossary Full")
    }
  }

  func addToGlossaryFromService(text: String) {
    reportGlossaryAppend(SystemPromptsStore.shared.appendToWhisperGlossary(text, source: .glossaryShortcut))
  }

  /// What the shared synthetic ⌘C poll found.
  private enum SelectionCopyResult {
    case selected(String)
    case editorLineCopy
    case nothing
  }

  /// Synthetic ⌘C, then a poll of `NSPasteboard.changeCount`: "nothing was copied" and "the app
  /// was slow to copy" are otherwise indistinguishable. Callers snapshot the restore point
  /// first — once this runs, the pasteboard holds the selection, and a later snapshot would
  /// restore that instead of what the user had copied.
  ///
  /// `watchLateCopy` stays Dictate-Prompt-only. The decision is already `.nothing`; the extra
  /// wait only logs a slow ⌘C. Running it for Glossary or Read Aloud would let that watch call
  /// `noteSelectionCopy` on a newer job's restore point.
  @MainActor
  private func copySelection(logPrefix: String, watchLateCopy: Bool = false) async -> SelectionCopyResult {
    // The speaking pill or card may hold key: the ⌘C would land in our own panel.
    let releasedKeyFocus = await RecordingIndicatorManager.shared.releaseKeyFocusAndWait(logPrefix: logPrefix)
    defer {
      if releasedKeyFocus {
        RecordingIndicatorManager.shared.reclaimKeyFocusAfterCopy()
      }
    }
    let before = NSPasteboard.general.changeCount
    let copyStarted = Date()
    DebugLogger.log("\(logPrefix): Posting synthetic Cmd+C; before changeCount = \(before)")
    simulateCopy()
    // Dictate Prompt's logs name the compose turn; the other callers do not have one.
    let compose = watchLateCopy ? " — compose turn" : ""
    let deadline = copyStarted.addingTimeInterval(DictatePromptSelectionCapture.pollDeadline)
    while Date() < deadline {
      try? await Task.sleep(for: DictatePromptSelectionCapture.pollInterval)
      let after = NSPasteboard.general.changeCount
      let text = NSPasteboard.general.string(forType: .string)
      let ownWrite = clipboardManager.lastOwnWriteChangeCount
      // Editor metadata stays unread until this tick could already be a selection. The
      // Chromium custom-data blob is not a few bytes, and a pending tick never looks at it.
      if case .pending = DictatePromptSelectionDecision.classifyPollTick(
        changeCountBefore: before, changeCountAfter: after, lastOwnWriteChangeCount: ownWrite,
        string: text, customData: nil, vscodeEditorData: nil)
      {
        continue
      }
      let customData = NSPasteboard.general.data(
        forType: NSPasteboard.PasteboardType("org.chromium.web-custom-data"))
      let editorData = NSPasteboard.general.string(
        forType: NSPasteboard.PasteboardType("vscode-editor-data"))
      switch DictatePromptSelectionDecision.classifyPollTick(
        changeCountBefore: before, changeCountAfter: after, lastOwnWriteChangeCount: ownWrite,
        string: text, customData: customData, vscodeEditorData: editorData)
      {
      case .pending:
        continue
      case .editorLineCopy:
        clipboardManager.noteSelectionCopy(atChangeCount: after)
        DebugLogger.log(
          "\(logPrefix): ⌘C copied the whole line from an empty editor selection\(compose)")
        return .editorLineCopy
      case .selected(let selected):
        clipboardManager.noteSelectionCopy(atChangeCount: after)
        DebugLogger.log("\(logPrefix): Captured selection (\(selected.count) chars)")
        return .selected(selected)
      }
    }
    clipboardManager.noteSelectionCopy(atChangeCount: NSPasteboard.general.changeCount)
    DebugLogger.log("\(logPrefix): Nothing selected (⌘C copied nothing)\(compose)")
    if watchLateCopy {
      let baseline = before
      let started = copyStarted
      let prefix = logPrefix
      Task { @MainActor in
        await self.watchLateSelectionCopy(
          logPrefix: prefix, changeCountBefore: baseline, copyStarted: started)
      }
    }
    return .nothing
  }

  /// The decision stands. Keep watching only so a slow ⌘C shows up in the logs instead of
  /// looking identical to "nothing was selected".
  @MainActor
  private func watchLateSelectionCopy(logPrefix: String, changeCountBefore: Int, copyStarted: Date) async {
    let watchUntil = copyStarted.addingTimeInterval(DictatePromptSelectionCapture.lateCopyWatch)
    while Date() < watchUntil {
      try? await Task.sleep(for: DictatePromptSelectionCapture.pollInterval)
      let after = NSPasteboard.general.changeCount
      guard DictatePromptSelectionDecision.copyProducedSelection(
        changeCountBefore: changeCountBefore, changeCountAfter: after)
      else { continue }
      // Log only: any pasteboard change in the window (the user's own copy, another job's ⌘C)
      // would otherwise be recorded as this job's selection copy.
      let elapsedMs = Int(Date().timeIntervalSince(copyStarted) * 1000)
      DebugLogger.logWarning(
        "\(logPrefix): ⌘C copy arrived late after \(elapsedMs) ms (deadline 500 ms) — treated as compose")
      return
    }
  }

  /// Simulates Cmd+C to copy the current selection to the clipboard (virtual key 0x08 = 'C').
  private func simulateCopy() {
    postCommandChord(virtualKey: 0x08)
  }

  /// Simulates Cmd+V paste keystroke to paste clipboard contents at cursor position
  /// (virtual key 0x09 = 'V').
  private func simulatePaste() {
    postCommandChord(virtualKey: 0x09)
  }

  /// Posts ⌘ down, key down, key up, ⌘ up with a short gap between the events, the way a real
  /// chord arrives. Back-to-back V events without a Command key event (same microsecond) were
  /// sometimes ignored by Chrome while Electron apps took them. Synchronous on purpose: the whole
  /// chord takes about 30 ms and callers are not async.
  private func postCommandChord(virtualKey: CGKeyCode) {
    // Private event source so modifier keys physically held (e.g. Option or Fn from the global
    // shortcut) do not leak into the synthetic chord and turn ⌘V into ⌘⌥V ("Paste and Match
    // Style") or ⌘C into ⌘⌥C.
    let source = CGEventSource(stateID: .privateState)
    let commandKey: CGKeyCode = 0x37
    let steps: [(CGKeyCode, Bool, CGEventFlags)] = [
      (commandKey, true, .maskCommand),
      (virtualKey, true, .maskCommand),
      (virtualKey, false, .maskCommand),
      (commandKey, false, []),
    ]
    for (index, step) in steps.enumerated() {
      let event = CGEvent(keyboardEventSource: source, virtualKey: step.0, keyDown: step.1)
      event?.flags = step.2
      event?.post(tap: .cghidEventTap)
      if index < steps.count - 1 { usleep(10_000) }
    }
  }

  #if !APP_STORE
  /// Types `text` as synthesized Unicode key events (at most 20 UTF-16 units each), Shift+Return for
  /// line breaks. Flags are cleared on every event so a held modifier cannot leak in. Synchronous like
  /// `postCommandChord`; returns the number of chunks posted.
  @MainActor
  private func typeLivePiece(_ text: String) -> Int {
    let source = CGEventSource(stateID: .privateState)
    let chunks = LiveTextTyping.chunks(text)
    for chunk in chunks {
      switch chunk {
      case .text(let string):
        let units = Array(string.utf16)
        for down in [true, false] {
          let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
          event?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
          event?.flags = []
          event?.post(tap: .cghidEventTap)
          usleep(2_000)
        }
      case .newline:
        for down in [true, false] {
          let event = CGEvent(keyboardEventSource: source, virtualKey: 0x24, keyDown: down)
          // Shift+Return, not Return: in a browser a bare Return submits a single-line <input> and
          // sends in chat-like web apps, while Shift+Return is a line break in textareas and
          // contenteditable (Gmail body) and does nothing in an <input>.
          event?.flags = .maskShift
          event?.post(tap: .cghidEventTap)
          usleep(2_000)
        }
      }
    }
    return chunks.count
  }
  #endif

  /// Non-destructive paste: remembers the current clipboard so `autoPasteIfEnabled()` can put it
  /// back after the synthetic ⌘V. No-op unless the user turned the setting on.
  /// - Returns: `true` when this job took the restore point; `false` when it is disabled or an
  ///   in-flight job already holds one (only that job may discard it).
  @discardableResult
  private func captureClipboardRestorePointIfEnabled() -> Bool {
    guard Self.restoreClipboardEnabled else { return false }
    // A restore still pending from an auto-paste a moment ago must not act on this job's ⌘C:
    // its `.discard` would drop the restore point this job now relies on. The old point stays.
    pasteGeneration += 1
    return clipboardManager.captureRestorePointIfNeeded()
  }

  private static var restoreClipboardEnabled: Bool {
    #if APP_STORE
    return false  // No auto-paste in the App Store build, so there is nothing to restore after.
    #else
    return UserDefaults.standard.object(forKey: UserDefaultsKeys.restoreClipboardAfterPaste) != nil
      ? UserDefaults.standard.bool(forKey: UserDefaultsKeys.restoreClipboardAfterPaste)
      : SettingsDefaults.restoreClipboardAfterPaste
    #endif
  }

  private static var clearClipboardEnabled: Bool {
    #if APP_STORE
    return false
    #else
    return UserDefaults.standard.object(forKey: UserDefaultsKeys.clearClipboardAfterAutoPaste) != nil
      ? UserDefaults.standard.bool(forKey: UserDefaultsKeys.clearClipboardAfterAutoPaste)
      : SettingsDefaults.clearClipboardAfterAutoPaste
    #endif
  }

  /// Incremented by every `autoPasteIfEnabled` call; a delayed restore only acts if it still holds
  /// the latest value (see `ClipboardPasteGuard.delayedAction`).
  private var pasteGeneration = 0

  /// Set by menu re-runs that run from idle (no recording start, so no recorded paste target):
  /// their result is copied only, never pasted into whatever app got the last dictation.
  private var clipboardOnlyForNextResult = false

  /// The app that was frontmost when the current Dictate / Dictate Prompt recording started. Auto-paste
  /// goes there, not to whatever the user has switched to since.
  private var pasteTargetAtRecordStart: PasteTarget?

  /// The own window (e.g. Chat) whose text field had focus when that recording started, so a
  /// dictation into WhisperShortcut's own input can be pasted there too.
  private var ownTextWindowAtRecordStart: Int?

  /// Window number of this app's key window when it is active and an editable text view has focus.
  private static func ownFocusedTextWindowNumber() -> Int? {
    guard NSApp.isActive, let window = NSApp.keyWindow,
      let textView = window.firstResponder as? NSTextView, textView.isEditable
    else { return nil }
    return window.windowNumber
  }

  /// Stores a dictation as a Writing Style sample when it was meant for a known app (mail,
  /// messenger, work chat). Never logs the text.
  @MainActor
  private func recordDictatedWritingSample(_ text: String) {
    guard UserDefaults.standard.bool(forKey: UserDefaultsKeys.writingStyleEnabled) else { return }
    let bundleID = pasteTargetAtRecordStart?.bundleId
    let frontmostIsRecordedApp = pasteTargetAtRecordStart.map {
      NSWorkspace.shared.frontmostApplication?.processIdentifier == $0.pid
    } ?? false
    let context: WritingContext
    if frontmostIsRecordedApp, WritingContextResolver.isBrowser(bundleID: bundleID) {
      context = WritingContextResolver.context(forBundleID: bundleID, webURL: FocusedWebURL.current())
    } else {
      context = WritingContextResolver.context(forBundleID: bundleID)
    }
    guard context != .defaultContext,
      let sample = WritingStyleStore.dictatedSample(text: text, context: context)
    else { return }
    let added = WritingStyleStore.shared.addSamples([sample])
    DebugLogger.log("WRITING-STYLE: dictated sample context=\(context.rawValue) added=\(added)")
  }

  private static func pasteTarget(of app: NSRunningApplication?) -> PasteTarget? {
    app.map { PasteTarget(pid: $0.processIdentifier, bundleId: $0.bundleIdentifier) }
  }

  private static var ownPasteTarget: PasteTarget {
    PasteTarget(
      pid: ProcessInfo.processInfo.processIdentifier, bundleId: Bundle.main.bundleIdentifier)
  }

  /// How long to wait for the recorded app to come to the front before giving up on pasting.
  private static let pasteActivationTimeout: TimeInterval = 0.4

  /// Brings `app` to the front and polls (10 ms) until it is frontmost or the timeout passes.
  @MainActor
  private func activateAndWaitForFront(_ app: NSRunningApplication) async -> Bool {
    app.activate()
    let deadline = Date().addingTimeInterval(Self.pasteActivationTimeout)
    while Date() < deadline {
      if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier {
        return true
      }
      try? await Task.sleep(for: .milliseconds(10))
    }
    return NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier
  }

  /// Whether this build and this user's settings can auto-paste at all.
  ///
  /// Separate from `autoPasteIfEnabled()` because outcome signals need to answer the same question
  /// *before* a job runs: without auto-paste there is no `pasted` signal, which changes how a
  /// `dictationRestart` has to be read.
  static var autoPasteAvailable: Bool {
    #if APP_STORE
    // Auto-paste synthesizes a ⌘V keystroke, which requires the Accessibility permission Apple
    // rejects under Guideline 2.4.5. The App Store build omits it; the result stays on the
    // clipboard for the user to paste manually.
    return false
    #else
    // Stored true/false wins. When the user has never set the toggle, auto-paste is on only
    // once Accessibility is granted (`AutoPasteDefault.effectiveDefault`) — a missing grant
    // stays off, so this path never raises the permission dialog on its own.
    return AutoPasteDefault.currentValue
    #endif
  }

  /// Performs auto-paste if enabled in settings.
  /// - Returns: the paste details when ⌘V was posted (the caller logs `pasted` once the interaction
  ///   is logged); `nil` when the result stays on the clipboard for the
  ///   user to paste manually (App Store build, setting off, missing Accessibility permission, or
  ///   no safe target app: WhisperShortcut itself, or the recorded app would not come forward).
  /// `useOverrides` pastes into the given target (Paste Last Dictation: the app in front now)
  /// instead of the app that was frontmost when the recording started.
  @MainActor
  private func autoPasteIfEnabled(
    into recordedOverride: PasteTarget? = nil,
    ownTextWindowAtStart ownWindowOverride: Int? = nil,
    honorClipboardOnly: Bool = true,
    useOverrides: Bool = false
  ) async -> AutoPasteOutcome? {
    let recordedTarget = useOverrides ? recordedOverride : pasteTargetAtRecordStart
    let ownWindowAtStart = useOverrides ? ownWindowOverride : ownTextWindowAtRecordStart
    #if APP_STORE
    notePasteOutcome(
      pasted: false,
      targetBundleId: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
    return nil
    #else
    if Self.autoPasteAvailable {
      // Every job is a generation, pasting or not: a delayed restore from an earlier job must not
      // touch the restore point of this one.
      pasteGeneration += 1
      let generation = pasteGeneration
      guard AccessibilityPermissionManager.hasAccessibilityPermission() else {
        DebugLogger.logWarning("AUTO-PASTE: Skipped — accessibility permission not granted, showing permission dialog")
        AccessibilityPermissionManager.requestAtUseTime(for: .autoPaste)
        // Nothing was pasted, so the result has to stay on the clipboard for the user's own ⌘V.
        clipboardManager.discardRestorePoint()
        notePasteOutcome(
          pasted: false,
          targetBundleId: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
        return nil
      }
      if honorClipboardOnly, clipboardOnlyForNextResult {
        clipboardOnlyForNextResult = false
        DebugLogger.log("AUTO-PASTE: Not pasting — re-run from the menu, result stays on the clipboard")
        clipboardManager.discardRestorePoint()
        notePasteOutcome(
          pasted: false,
          targetBundleId: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
        return nil
      }
      // What we just wrote; ⌘V is sent only while the pasteboard still holds exactly this.
      let writtenChangeCount = NSPasteboard.general.changeCount
      let writtenText = NSPasteboard.general.string(forType: .string)
      // Small delay to ensure clipboard is ready
      try? await Task.sleep(for: AppConstants.autoPastePreDelay)

      // The result can arrive minutes after the recording started, with another app (or this one)
      // in front. ⌘V there replaces whatever that app has selected, so paste only into the app the
      // user dictated into; into our own windows only when it was the same focused text field.
      let recorded = recordedTarget
      let frontApp = NSWorkspace.shared.frontmostApplication
      let ownTextWindow = Self.ownFocusedTextWindowNumber()
      var action = PasteTargetPolicy.action(
        frontmost: Self.pasteTarget(of: frontApp), recorded: recorded, own: Self.ownPasteTarget,
        ownTextFieldStillFocused: ownTextWindow != nil && ownTextWindow == ownWindowAtStart)
      if action == .activateRecordedThenPaste {
        if let recorded,
          let app = NSRunningApplication(processIdentifier: recorded.pid),
          !app.isTerminated,
          await activateAndWaitForFront(app)
        {
          action = .pasteNow
        } else {
          action = .clipboardOnly
        }
      }
      guard action == .pasteNow else {
        DebugLogger.logWarning(
          "AUTO-PASTE: Not pasting — target app is not in front "
            + "(frontmost: \(frontApp?.bundleIdentifier ?? "none"), "
            + "recorded: \(recorded?.bundleId ?? "none")); result stays on the clipboard")
        // The user pastes this themselves, so the old clipboard must not be restored over it.
        clipboardManager.discardRestorePoint()
        notePasteOutcome(pasted: false, targetBundleId: recorded?.bundleId ?? frontApp?.bundleIdentifier)
        return nil
      }

      guard
        ClipboardPasteGuard.pasteAllowed(
          changeCountAtWrite: writtenChangeCount,
          currentChangeCount: NSPasteboard.general.changeCount,
          expectedText: writtenText,
          currentText: NSPasteboard.general.string(forType: .string))
      else {
        DebugLogger.logWarning("AUTO-PASTE: Skipped, clipboard changed before paste")
        // Whatever is on the pasteboard now is not ours to overwrite with an old snapshot.
        clipboardManager.discardRestorePoint()
        notePasteOutcome(
          pasted: false,
          targetBundleId: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
        return nil
      }

      let postAccess = CGPreflightPostEventAccess()
      if !postAccess {
        DebugLogger.logWarning(
          "AUTO-PASTE: CGPreflightPostEventAccess false — macOS may drop the ⌘V. Result stays on the clipboard")
      }

      let replaced = BundleReplacementCheck.currentMismatch()
      if let r = replaced {
        DebugLogger.logWarning(
          "AUTO-PASTE: App was replaced on disk while running "
            + "(running \(r.running), on disk \(r.onDisk)); "
            + "macOS may drop the ⌘V — restart the app. Result stays on the clipboard")
      }
      let keepOnClipboard = !postAccess || replaced != nil

      simulatePaste()
      // Log *where* the synthetic ⌘V went. Without the target and payload size on record, a report
      // of "my text was suddenly gone" is undiagnosable after the fact.
      let target = NSWorkspace.shared.frontmostApplication
      let chars = NSPasteboard.general.string(forType: .string)?.count ?? 0
      DebugLogger.log(
        "AUTO-PASTE: Sent ⌘V (\(chars) chars) to "
          + "\(target?.localizedName ?? "unknown") "
          + "(\(target?.bundleIdentifier ?? "no bundle id")) — delivery not confirmed")

      // Non-destructive paste: give the receiving app time to read the pasteboard, then put
      // the user's previous clipboard back. With restore off, the optional "clear" setting empties
      // the pasteboard instead, so a later manual ⌘V cannot paste this dictation.
      // CGPreflightPostEventAccess false, or a bundle replaced under a still-running process,
      // can have its ⌘V dropped, so that result stays on the clipboard instead of being
      // restored over or cleared.
      if !keepOnClipboard {
        let clearInsteadOfRestore = !Self.restoreClipboardEnabled && Self.clearClipboardEnabled
        DispatchQueue.main.asyncAfter(deadline: .now() + AppConstants.clipboardRestoreDelay) { [weak self] in
          guard let self else { return }
          switch ClipboardPasteGuard.delayedAction(
            generation: generation, latestGeneration: self.pasteGeneration,
            changeCountAtWrite: writtenChangeCount,
            currentChangeCount: NSPasteboard.general.changeCount)
          {
          case .ignore:
            // A newer job owns the clipboard and its restore point now.
            return
          case .discard:
            // Clipboard managers and Citrix/RDP sync rewrite the pasteboard right after a paste, which
            // moves the count without changing the text. If it is still our text, clear anyway.
            if clearInsteadOfRestore, writtenText != nil,
              NSPasteboard.general.string(forType: .string) == writtenText
            {
              NSPasteboard.general.clearContents()
              DebugLogger.log("AUTO-PASTE: Cleared clipboard after paste (count moved, text still ours)")
            } else {
              DebugLogger.log("AUTO-PASTE: Skipping clipboard restore — pasteboard changed since write")
            }
            self.clipboardManager.discardRestorePoint()
          case .restore:
            if clearInsteadOfRestore {
              NSPasteboard.general.clearContents()
              DebugLogger.log("AUTO-PASTE: Cleared clipboard after paste")
            } else if self.clipboardManager.restorePendingSnapshot() {
              DebugLogger.log("AUTO-PASTE: Restored the clipboard contents from before dictation")
            }
          }
        }
      } else {
        clipboardManager.discardRestorePoint()
      }
      let targetBundleId = target?.bundleIdentifier ?? "unknown"
      notePasteOutcome(pasted: !keepOnClipboard, targetBundleId: targetBundleId)
      return AutoPasteOutcome(chars: chars, targetBundleId: targetBundleId)
    }
    // Auto-paste is off: the result stays on the clipboard, so there is nothing to restore.
    clipboardManager.discardRestorePoint()
    notePasteOutcome(
      pasted: false,
      targetBundleId: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
    return nil
    #endif
  }

  private func notePasteOutcome(pasted: Bool, targetBundleId: String?) {
    LastPasteOutcome.note(
      targetBundleId: targetBundleId,
      kind: pasted ? .pasted : .clipboardFallback)
  }

  func cleanup() {
    liveMeeting.preserveForTermination()
    discardLastTemplateRecording()
    // Only this process knows these files, so after a quit nothing could reach or delete them:
    // the kept ones, and those a job is still reading (a retry has left the slot by then).
    let open = retainedRecordings.all.union(processedAudioURLs)
    retainedRecordings = RetainedRecordings()
    open.forEach { cleanupAudioFile(at: $0) }
    LeftoverDictationRecordings.removeFromOwnContainer(startedBefore: Date())
    stopBlinking()
    shortcuts.cleanup()
    audioRecorder.cleanup()
    statusItem = nil
    NotificationCenter.default.removeObserver(self)
  }

}

// MARK: - AudioRecorderDelegate (Clean State Transitions)
extension MenuBarController: AudioRecorderDelegate {
  func audioRecorderDidBeginRecording() {
    guard var intent = recording, !intent.captureStarted else { return }
    DebugLogger.log("SPEED: PILL fn→micHot=\(StartLatencyTrace.sinceMs())ms")
    intent.captureStarted = true
    recording = intent
    switch intent.target {
    case .meetingSegment(let segment):
      beginMeetingSegment(segment)
    case .mode(let mode):
      appState = appState.startRecording(mode)
    }
  }

  func audioRecorderDidFinishRecording(audioURL: URL) {
    let fileSize = (try? FileManager.default.attributesOfItem(atPath: audioURL.path)[.size] as? Int64) ?? 0
    let recordingModeStr = String(describing: appState.recordingMode ?? .none)
    DebugLogger.logDebug("audioRecorderDidFinishRecording called - audioURL: \(audioURL.lastPathComponent), fileSize: \(fileSize), appState: \(appState), recordingMode: \(recordingModeStr)")

    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      // Prevent processing the same audio file multiple times (race condition protection)
      guard !self.processedAudioURLs.contains(audioURL) else {
        DebugLogger.logWarning("AUDIO: Ignoring duplicate audioRecorderDidFinishRecording for \(audioURL.lastPathComponent)")
        return
      }

      // The recording is over: its intent goes with this audio and nowhere else, so nothing from it
      // can reach the next recording.
      // Only an intent whose capture started belongs to this audio. So does one discarded before
      // the mic came up (Fn+key, indicator ✕). A new recording that is still
      // waiting for mic permission (possible when a double stop already returned the app to idle)
      // is not this recording's, and taking it would strand that recorder.
      let intent = self.recording?.ownsFinishedAudio == true ? self.recording : nil
      if intent != nil { self.recording = nil }

      // Cancelled via the recording indicator's ✕ — discard the audio, don't process
      if intent?.discardOnFinish == true {
        DebugLogger.log("AUDIO: Discarding cancelled recording \(audioURL.lastPathComponent)")
        self.clipboardManager.discardRestorePoint()
        self.discardStreamingSession()
        self.cleanupAudioFile(at: audioURL)
        // Discarding a segment ends the segment, not the meeting: `appState` belongs to the meeting
        // here, and finishing it would strand a recorder that is still running.
        if self.activeMeetingSegment != nil {
          self.clearMeetingSegment()
        } else {
          self.appState = self.appState.finish()
        }
        return
      }

      // Meeting segment path: recording finished for a parallel action during live meeting
      if let segment = self.activeMeetingSegment {
        DebugLogger.log("MEETING-SEGMENT: Recording finished for segment \(segment), dispatching pipeline")
        self.processedAudioURLs.insert(audioURL)
        self.markMeetingSegmentProcessing()
        let traceJobID = intent?.traceJobID
        Task { @MainActor in
          switch segment {
          case .dictation:
            await self.performTranscription(audioURL: audioURL, job: nil, traceJobID: traceJobID)
          case .prompt:
            // Kept for Retry: a meeting-segment failure no longer deletes the audio, and the
            // re-run reads these instead of a selection that may have moved on.
            var inputs = FinishedPromptInputs()
            inputs.quickActionInstruction = intent?.quickActionInstruction
            inputs.isEditQuickAction = intent?.isEditQuickAction ?? false
            inputs.selection = intent?.promptSelection
            inputs.recordingWasSilent = self.audioRecorder.lastRecordingWasSilent
            inputs.speakResult = intent?.speakResult ?? false
            self.finishedPromptInputs[audioURL] = inputs
            await self.performPrompting(
              audioURL: audioURL, job: nil, inputs: inputs, traceJobID: traceJobID)
          }
        }
        return
      }

      // During a meeting `appState` belongs to the meeting, so unclaimed audio must not run the
      // standard finish path.
      guard case .recording(let recordingMode) = self.appState, recordingMode != .liveMeeting else {
        // The audio is the only copy of what the user said. Never drop it: a dictation is kept as
        // the recoverable cancelled recording ("Transcribe Cancelled Recording" in the status
        // menu); an instruction recording (prompt) would be pasted as dictation,
        // so that one is removed.
        self.discardStreamingSession()
        self.clipboardManager.discardRestorePoint()
        let isDictation: Bool = {
          guard let intent else { return true }
          if case .mode(.transcription) = intent.target { return true }
          return false
        }()
        if isDictation {
          DebugLogger.logWarning(
            "AUDIO: Recording \(audioURL.lastPathComponent) arrived while appState is \(self.appState) — kept as the cancelled recording")
          self.retainCancelledRecording(audioURL)
        } else {
          DebugLogger.logWarning(
            "AUDIO: Instruction recording \(audioURL.lastPathComponent) arrived while appState is \(self.appState) — discarded")
          self.cleanupAudioFile(at: audioURL)
        }
        return
      }

      var promptInputs = self.finishedPromptInputs[audioURL] ?? FinishedPromptInputs()
      if self.activeMeetingSegment == nil, let instruction = intent?.quickActionInstruction {
        promptInputs.quickActionInstruction = instruction
        promptInputs.isEditQuickAction = intent?.isEditQuickAction ?? false
      }
      if self.activeMeetingSegment == nil,
         let template = intent?.boundTemplate,
         intent?.templateEnabled == true,
         intent?.quickActionInstruction == nil {
        promptInputs.templateInstruction = template.instructions
        promptInputs.templateName = template.displayName
        promptInputs.templateID = template.id
        DictationTemplateStore.lastUsedTemplateID = template.id
      }
      if let selection = intent?.promptSelection {
        promptInputs.selection = selection
      }
      promptInputs.recordingWasSilent = self.audioRecorder.lastRecordingWasSilent
      promptInputs.speakResult = intent?.speakResult ?? false
      if promptInputs.quickActionInstruction != nil || promptInputs.selection != nil
          || promptInputs.templateInstruction != nil
          || promptInputs.speakResult
          || (recordingMode == .prompt && promptInputs.recordingWasSilent) {
        self.finishedPromptInputs[audioURL] = promptInputs
      }
      let quickActionInstruction = promptInputs.quickActionInstruction

      // Recording safeguard: confirm above duration (same pattern as AccessibilityPermissionManager).
      // A quick action never sends the audio, so the cost warning does not apply.
      let threshold = ConfirmAboveDuration.loadFromUserDefaults()

      // The cost warning only makes sense when the run costs money: an offline / on-device model
      // has no API bill, and a modal on a long local dictation is just a hurdle.
      let runCostsMoney = Self.recordingUsesCloudAPI(recordingMode)
      // Dictate with a streaming session has already sent its chunks while the user spoke: the cost
      // is spent and the transcript is nearly done, so asking now only offers to throw it away.
      // Prompt mode still asks (its LLM call is still ahead), as does single-shot transcription.
      let alreadyTranscribedWhileRecording =
        recordingMode == .transcription && self.dictateStreamingSession != nil

      if quickActionInstruction == nil,
         threshold != .never,
         runCostsMoney,
         !alreadyTranscribedWhileRecording,
         let duration = self.speechService.getAudioDuration(url: audioURL),
         duration > threshold.rawValue
      {
        let mins = Int(duration) / 60
        let secs = Int(duration) % 60
        let timeStr = Duration.seconds(Int(duration)).formatted(.units(allowed: [.minutes, .seconds], width: .abbreviated))
        // Recording has finished; leave "Recording…" before the modal would be misleading.
        self.appState = self.appState.stopRecording()
        let alert = NSAlert()
        alert.messageText = String(localized: "Long recording")
        alert.informativeText = String(localized: "This recording is \(timeStr) long. Process anyway? (API usage may incur costs.)")
        alert.alertStyle = .informational
        alert.addButton(withTitle: String(localized: "Process", comment: "Alert button: go ahead and transcribe the long recording"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        let stateBeforeModal = self.appState
        let response = alert.runModal()
        // The processing state set above has no job yet, so a cancel hotkey pressed while the modal
        // is open resets the state to idle without anything to cancel. "Process" must not start
        // a job over that.
        if self.appState != stateBeforeModal {
          DebugLogger.log("RECORDING-SAFEGUARD: Processing was cancelled while the long-recording dialog was open")
          // The cancel already reset the state and the streaming session; only this file is left.
          if recordingMode == .transcription {
            self.retainCancelledRecording(audioURL)
          } else {
            self.cleanupAudioFile(at: audioURL)
          }
          return
        }
        if response != .alertFirstButtonReturn {
          DebugLogger.log("RECORDING-SAFEGUARD: User cancelled processing for long recording (\(timeStr))")
          self.discardStreamingSession()
          // Nothing will be pasted, so the remembered clipboard must not outlive this run.
          self.clipboardManager.discardRestorePoint()
          // Cancel is one click and a long recording is the only copy of what was said: keep it
          // recoverable ("Transcribe Cancelled Recording") instead of deleting it. Instruction
          // recordings would be pasted as dictation there, so those are still removed.
          if recordingMode == .transcription {
            self.retainCancelledRecording(audioURL)
          } else {
            self.cleanupAudioFile(at: audioURL)
          }
          self.appState = self.appState.finish()
          return
        }
      }

      // Mark this URL as processed to prevent duplicate processing
      self.processedAudioURLs.insert(audioURL)

      // Digital zero for a whole recording is never a quiet user: CoreAudio delivers all-zero
      // input when TCC denies the process (e.g. an app launched from a since-deleted worktree),
      // or the input device is dead. Surface it instead of the silent "didn't catch that" skip,
      // on every path — offline Whisper cannot transcribe zeros either (queue #11).
      if quickActionInstruction == nil,
        self.audioRecorder.lastPeakPowerDb <= Self.digitalSilenceThresholdDb,
        case let digitalSilenceDurationMs = Self.audioDurationMs(of: audioURL),
        digitalSilenceDurationMs >= Self.digitalSilenceMinDurationMs
      {
        let peakDb = String(format: "%.1f", self.audioRecorder.lastPeakPowerDb)
        DebugLogger.logWarning(
          "AUDIO: No input signal — peak \(peakDb) dB over \(digitalSilenceDurationMs) ms, microphone delivered digital silence")
        ContextLogger.shared.logNoInputSignal(
          peakDb: peakDb, durationMs: String(digitalSilenceDurationMs), logPrefix: "DICTATION")
        self.discardStreamingSession()
        self.clipboardManager.discardRestorePoint()
        self.processedAudioURLs.remove(audioURL)
        self.cleanupAudioFile(at: audioURL)
        self.appState = self.appState.stopRecording()
        self.appState = self.appState.finish()
        PopupNotificationWindow.showError(
          "Microphone delivered no audio — check System Settings ▸ Privacy ▸ Microphone or restart WhisperShortcut.",
          title: "No microphone input")
        return
      }

      if self.audioRecorder.lastRecordingWasSilent, quickActionInstruction == nil {
        // Only gate cloud-backed paths — offline Whisper has no API cost to protect against,
        // and gating silently has caused real recordings to be dropped on low-gain mics.
        // Same decision as the cost warning: a fully local Dictate Prompt is not cloud.
        let usesCloudAPI = Self.recordingUsesCloudAPI(recordingMode)

        if usesCloudAPI {
          // A template turn that already has a selection may be a press-and-stop: the selection
          // is the content. Wait for the copy, and reject only when nothing was selected.
          if promptInputs.templateInstruction != nil, let selection = promptInputs.selection {
            let url = audioURL
            let mode = recordingMode
            let inputs = promptInputs
            let instruction = quickActionInstruction
            let traceJobID = intent?.traceJobID
            Task {
              let text = await selection.value()
              DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if text == nil {
                  self.rejectSilentCloudRecording(audioURL: url)
                } else {
                  self.startProcessingFinishedRecording(
                    audioURL: url, recordingMode: mode,
                    quickActionInstruction: instruction, promptInputs: inputs,
                    traceJobID: traceJobID)
                }
              }
            }
            return
          }
          self.rejectSilentCloudRecording(audioURL: audioURL)
          return
        } else {
          DebugLogger.logWarning("AUDIO: Recording flagged silent, but proceeding with offline transcription")
        }
      } else if quickActionInstruction != nil, self.audioRecorder.lastRecordingWasSilent {
        DebugLogger.log("AUDIO: Quick action — skipping silence precheck for \(audioURL.lastPathComponent)")
      }

      self.startProcessingFinishedRecording(
        audioURL: audioURL, recordingMode: recordingMode,
        quickActionInstruction: quickActionInstruction, promptInputs: promptInputs,
        traceJobID: intent?.traceJobID)
    }
  }

  /// Cloud silence gate: nothing was said and there is no selection for a template to format.
  private func rejectSilentCloudRecording(audioURL: URL) {
    DebugLogger.log("AUDIO: Skipping API call — recording was silent")
    let durationMs = Self.audioDurationMs(of: audioURL)
    ContextLogger.shared.logNoSpeechDetected(
      source: "localSilenceGate",
      peakDb: String(format: "%.1f", self.audioRecorder.lastPeakPowerDb),
      durationMs: String(durationMs),
      logPrefix: "DICTATION",
      origin: .dictation)
    self.discardStreamingSession()
    self.clipboardManager.discardRestorePoint()
    // Mirror the explicit-remove pattern used by every other early-return path; without
    // this line the URL stayed in `processedAudioURLs` forever for each silent recording.
    self.processedAudioURLs.remove(audioURL)
    self.cleanupAudioFile(at: audioURL)
    self.appState = self.appState.stopRecording()
    self.appState = self.appState.finish()
    PopupNotificationWindow.showInfo(
      "Nothing to transcribe. Check the microphone and try again.",
      title: "Didn't catch that",
      customDisplayDuration: Self.noSpeechInfoDuration
    )
  }

  /// Hands a finished recording to transcription or Dictate Prompt. The URL is already in
  /// `processedAudioURLs`.
  private func startProcessingFinishedRecording(
    audioURL: URL,
    recordingMode: AppState.RecordingMode,
    quickActionInstruction: String?,
    promptInputs: FinishedPromptInputs,
    traceJobID: UUID? = nil
  ) {
    if !self.appState.isProcessing {
      self.appState = self.appState.stopRecording()
    }

    switch recordingMode {
    case .transcription:
      if let live = liveDictationSession {
        // Dictate Live: most of the text is already at the cursor; insert the rest.
        self.startVoiceJob(mode: .transcription, audioURL: audioURL) { job in
          await self.performLiveDictation(
            audioURL: audioURL, job: job, session: live, traceJobID: traceJobID)
        }
        return
      }
      // No pre-emptive popup here any more: `ModelManager.ensureReady` reports what is
      // actually happening (downloading N%, preparing, transcribing) from inside the
      // transcription path, instead of one static "can take several minutes" line.
      self.startVoiceJob(mode: .transcription, audioURL: audioURL) { job in
        await self.performTranscription(audioURL: audioURL, job: job, traceJobID: traceJobID)
      }
    case .prompt:
      self.startVoiceJob(mode: .prompt, audioURL: audioURL) { job in
        var inputs = promptInputs
        inputs.quickActionInstruction = quickActionInstruction
        await self.performPrompting(
          audioURL: audioURL, job: job, inputs: inputs, traceJobID: traceJobID)
      }
    case .liveMeeting:
      DebugLogger.logWarning("AUDIO: Unexpected liveMeeting recording in standard AudioRecorderDelegate")
      self.cleanupAudioFile(at: audioURL)
    }
  }

  func audioRecorderDidFailWithError(_ error: Error) {
    // A meeting owns `appState`; a failed segment shows its popup only.
    let meetingOwnsState = isLiveMeetingActive
    recording = nil
    RecordingIndicatorManager.shared.hide()
    clipboardManager.discardRestorePoint()
    dismissQuickActions()
    let errorCode = (error as NSError).code
    let errorDomain = (error as NSError).domain
    DebugLogger.logDebug("audioRecorderDidFailWithError called - errorCode: \(errorCode), errorDomain: \(errorDomain), errorDescription: \(error.logDescription), appState: \(appState), isEmptyFileError: \(errorCode == 1004)")
    discardStreamingSession()
    if activeMeetingSegment != nil {
      DebugLogger.logWarning("MEETING-SEGMENT: Recording failed during meeting segment, clearing segment")
      clearMeetingSegment()
    }
    // Microphone permission denied/restricted: offer a direct jump to the Microphone
    // privacy pane instead of leaving the user with only "Contact Support".
    if errorDomain == "WhisperShortcut" && errorCode == 1001 {
      presentError(
        shortTitle: String(localized: "Microphone Is Off"),
        message: String(localized: "Turn on WhisperShortcut under Privacy & Security › Microphone."),
        dismissProcessingFirst: false,
        retryAction: { PermissionStatusChecker.requestThenOpenSystemSettings(for: .microphone) },
        retryActionTitle: "Open System Settings",
        changesAppState: !meetingOwnsState,
        showsSupport: false
      )
      return
    }
    presentError(shortTitle: String(localized: "Recording Error"), message: SpeechErrorFormatter.formatForUser(error), dismissProcessingFirst: false, changesAppState: !meetingOwnsState)
  }
}

// MARK: - ShortcutDelegate (Simple Forwarding)
extension MenuBarController: ShortcutDelegate {
  func toggleDictation() {
    #if !APP_STORE
    guard case .start = availability(.dictate) else {
      // Stop, cancel, busy … behave exactly as today: the Dictate key ends whichever
      // recording is running, Live included, same as Live's own shortcut.
      toggleTranscription()
      return
    }
    #endif
    startDictateForCurrentMode()
  }

  /// Starts Dictate, or Dictate Live when that mode is selected. Returns false when Live is
  /// refused. Each caller keeps its own guard: ⌘1 only reaches here on `.start`, Fn only when
  /// nothing is already recording or processing.
  @discardableResult
  private func startDictateForCurrentMode() -> Bool {
    #if APP_STORE
    toggleTranscription()
    return true
    #else
    switch LiveDictation.startDecision(
      mode: DictateMode.loadFromUserDefaults(), unavailable: liveUnavailableReason())
    {
    case .startDictate:
      toggleTranscription()
    case .startLive:
      DebugLogger.log("SHORTCUTS: Dictate shortcut starts Dictate Live (mode)")
      toggleLiveDictation()
    case .refuse(let reason):
      presentLiveUnavailable(reason)
      return false
    }
    return true
    #endif
  }

  func toggleTemplatePrompting(id: UUID) {
    if templateShortcutShouldYieldToDictatePrompt() { return }
    guard let template = DictationTemplateStore.template(id: id), template.isUsable else {
      DebugLogger.log("DICTATION-TEMPLATE: Shortcut ignored — template is missing or has no instructions")
      return
    }
    togglePrompting(template: template)
  }

  /// A second press, or any press that is not a fresh start, is the Dictate Prompt toggle:
  /// it stops the recording. The first press applies the last-used template, and offers the
  /// others on the card when more than one has instructions.
  func toggleTemplatePicker() {
    if templateShortcutShouldYieldToDictatePrompt() { return }
    let promptRecording = pendingRecordingMode == .prompt
      || pendingMeetingSegment == .prompt
      || activeMeetingSegment == .prompt
      || appState.recordingMode == .prompt
    if promptRecording || availability(.dictatePrompt) != .start {
      togglePrompting(template: nil)
      return
    }
    guard let started = TemplatePicker.start(
      templates: DictationTemplateStore.load(),
      lastUsedID: DictationTemplateStore.lastUsedTemplateID
    ) else {
      DebugLogger.log("DICTATION-TEMPLATE: template shortcut ignored — no template with instructions")
      return
    }
    DebugLogger.log("DICTATION-TEMPLATE: \(started.initial.displayName)")
    togglePrompting(template: started.initial, choices: started.choices)
  }

  /// A template key must not stop a Dictate Prompt (⌘2) recording. It still stops a recording
  /// that a template key started. There is no on-card hint yet; the log is the signal.
  private func templateShortcutShouldYieldToDictatePrompt() -> Bool {
    let promptRecording = pendingRecordingMode == .prompt
      || pendingMeetingSegment == .prompt
      || activeMeetingSegment == .prompt
      || appState.recordingMode == .prompt
    guard promptRecording, recording?.boundTemplate == nil else { return false }
    DebugLogger.log("DICTATION-TEMPLATE: ignored, Dictate Prompt recording active")
    return true
  }

  /// Whether a dictation recording is running — mirrors what `toggleTranscription` treats as
  /// active, including a parallel segment during a live meeting. Used by the Fn toggle.
  func isDictationRecordingActive() -> Bool {
    if pendingRecordingMode == .transcription || pendingMeetingSegment == .dictation { return true }
    if isLiveMeetingActive { return activeMeetingSegment == .dictation }
    return appState.recordingMode == .transcription
  }

  // togglePrompting is already implemented above
  // openSettings is already implemented above
  func openChat() { openChatWindowFromShortcut() }

  /// Mouse-down / mouse-up sample taken while `screencapture -i` is running.
  /// Written by the polling timer, read on main after the tool exits; the lock keeps it simple.
  private final class ScreenshotClickTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var downPoint: NSPoint?
    private var upPoint: NSPoint?

    func noteDown(_ point: NSPoint) {
      lock.lock()
      downPoint = point
      lock.unlock()
    }

    func noteUp(_ point: NSPoint) {
      lock.lock()
      upPoint = point
      lock.unlock()
    }

    func points() -> (down: NSPoint?, up: NSPoint?) {
      lock.lock()
      defer { lock.unlock() }
      return (downPoint, upPoint)
    }
  }

  @objc func takeScreenshot() {
    if DictationOnlyMode.blocks("Screenshot") { return }
    if !Thread.isMainThread {
      DispatchQueue.main.async { [weak self] in self?.takeScreenshot() }
      return
    }
    // Always capture to a temp PNG (not screencapture's own `-c`) so we get a definitive
    // success signal: a file means the capture worked, no file means it didn't. We then
    // copy the image to the clipboard ourselves and, when enabled, persist it to the
    // user-selected folder. Without this we can't tell a successful capture apart from a
    // silent failure — which is exactly what happens when Screen Recording permission is
    // missing: screencapture launches fine (no thrown error) but produces nothing.
    //
    // A click (mouse down + up, moved < 5 pt) makes `screencapture -i` exit with no file.
    // That captures the whole screen under the click, not a cancel. Esc still produces no
    // file and no click, and stays a cancel.
    let tempURL = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("whispershortcut-\(UUID().uuidString).png")
    let saveToFolder = ScreenshotSaveLocation.isEnabled
    DebugLogger.logUI("📷 SCREENSHOT: Launching interactive capture (save=\(saveToFolder))")

    // Poll the button state instead of using a global event monitor: while screencapture's
    // overlay is up, macOS delivers the clicks to screencapture only, so a monitor never sees
    // them (verified 2026-10-10). `pressedMouseButtons` reads the hardware state and needs no
    // permission.
    let clicks = ScreenshotClickTracker()
    var sawDown = false
    let pollTimer = Timer(timeInterval: 0.01, repeats: true) { _ in
      let pressed = NSEvent.pressedMouseButtons & 1 != 0
      if pressed && !sawDown {
        sawDown = true
        clicks.noteDown(NSEvent.mouseLocation)
      } else if !pressed && sawDown {
        sawDown = false
        clicks.noteUp(NSEvent.mouseLocation)
      }
    }
    RunLoop.main.add(pollTimer, forMode: .common)

    DispatchQueue.global(qos: .userInitiated).async {
      let task = Process()
      task.launchPath = "/usr/sbin/screencapture"
      // -i interactive (drag rectangle / space-bar for window), -o no shadow on window grabs.
      task.arguments = ["-i", "-o", tempURL.path]
      var launchError: Error?
      do {
        try task.run()
        task.waitUntilExit()
      } catch {
        launchError = error
        DebugLogger.logError("SCREENSHOT: Failed to launch screencapture: \(error)")
      }

      DispatchQueue.main.async {
        pollTimer.invalidate()
        // screencapture exits on the release, which can beat the next timer tick.
        if sawDown && NSEvent.pressedMouseButtons & 1 == 0 {
          clicks.noteUp(NSEvent.mouseLocation)
        }
        if launchError != nil { return }

        guard FileManager.default.fileExists(atPath: tempURL.path),
          let data = try? Data(contentsOf: tempURL)
        else {
          // No file: the user cancelled, Screen Recording permission is missing, or they
          // clicked without dragging. Permission is checked first so a missing grant is
          // never treated as a click.
          if PermissionStatusChecker.status(for: .screenRecording) != .granted {
            DebugLogger.logWarning("SCREENSHOT: No capture file and no Screen Recording permission")
            Self.showScreenRecordingPermissionError()
            return
          }
          let sample = clicks.points()
          DebugLogger.log("SCREENSHOT: no file; click sample down=\(String(describing: sample.down)) up=\(String(describing: sample.up))")
          if let down = sample.down, let up = sample.up,
            hypot(up.x - down.x, up.y - down.y) < 5
          {
            DebugLogger.log("SCREENSHOT: click with no selection — capturing the whole screen")
            Self.captureWholeScreen(atCocoaPoint: up, saveToFolder: saveToFolder)
          } else {
            DebugLogger.log("SCREENSHOT: No capture file (selection cancelled)")
          }
          return
        }

        Self.deliverScreenshot(data, saveToFolder: saveToFolder)
        try? FileManager.default.removeItem(at: tempURL)
      }
    }
  }

  /// Captures the whole display that contains `point` (Cocoa coordinates) and delivers it like a
  /// dragged selection.
  private static func captureWholeScreen(atCocoaPoint point: NSPoint, saveToFolder: Bool) {
    guard let screen = NSScreen.screens.first(where: { NSMouseInRect(point, $0.frame, false) }),
      let primary = NSScreen.screens.first
    else {
      DebugLogger.logWarning("SCREENSHOT: no screen contains the click at \(point)")
      return
    }
    // screencapture -R takes global points with a top-left origin on the primary display.
    let frame = screen.frame
    let rect = "\(Int(frame.minX)),\(Int(primary.frame.maxY - frame.maxY)),\(Int(frame.width)),\(Int(frame.height))"
    let tempURL = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("whispershortcut-\(UUID().uuidString).png")
    DispatchQueue.global(qos: .userInitiated).async {
      let task = Process()
      task.launchPath = "/usr/sbin/screencapture"
      task.arguments = ["-R", rect, tempURL.path]
      do {
        try task.run()
        task.waitUntilExit()
      } catch {
        DebugLogger.logError("SCREENSHOT: Failed to launch screencapture: \(error)")
        return
      }
      guard let data = try? Data(contentsOf: tempURL) else {
        DebugLogger.logWarning("SCREENSHOT: whole-screen capture produced no file (rect \(rect))")
        return
      }
      DispatchQueue.main.async {
        DebugLogger.log("SCREENSHOT: whole screen captured (rect \(rect), \(data.count) bytes)")
        deliverScreenshot(data, saveToFolder: saveToFolder)
        try? FileManager.default.removeItem(at: tempURL)
      }
    }
  }

  /// Copies the PNG to the clipboard and, when enabled, writes it to the screenshot folder.
  private static func deliverScreenshot(_ pngData: Data, saveToFolder: Bool) {
    TelemetryService.shared.count(.screenshot, .used)
    if let image = NSImage(data: pngData) {
      NSPasteboard.general.clearContents()
      NSPasteboard.general.writeObjects([image])
    }
    if saveToFolder {
      ScreenshotSaveLocation.save(pngData)
    }
  }

  /// Surfaces a missing Screen Recording permission. The first time, only the native macOS
  /// prompt is shown — it registers the app and has its own Open System Settings button.
  /// After that request, a popup explains how to turn Screen Recording on and offers to open
  /// System Settings. The shortcut otherwise fails silently.
  private static func showScreenRecordingPermissionError() {
    let alreadyRequested = UserDefaults.standard.bool(forKey: UserDefaultsKeys.hasRequestedScreenRecording)
    PermissionStatusChecker.requestScreenRecordingAccess()
    if !alreadyRequested { return }
    PopupNotificationWindow.showError(
      "Turn on WhisperShortcut under Screen & System Audio Recording, then quit and reopen WhisperShortcut.",
      title: "Screen Recording Is Off",
      retryAction: { PermissionStatusChecker.openSystemSettings(for: .screenRecording) },
      retryActionTitle: "Open System Settings",
      showsSupport: false)
  }

  /// Read Aloud for text a macOS Service already supplied. No clipboard snapshot: the pasteboard
  /// was never touched. Pressing the service again while playback is running stops it.
  func readAloudFromService(text: String) {
    if DictationOnlyMode.blocks("Read Aloud (service)") { return }
    if attemptReadAloudToggleOff() { return }
    switch availability(.readAloudSelection) {
    case .ignored(.liveMeetingActive):
      DebugLogger.logWarning("READ-ALOUD-SERVICE: ignoring during live meeting")
      return
    case .ignored(.otherModeRecording):
      DebugLogger.logWarning("READ-ALOUD-SERVICE: ignoring while another recording is active")
      return
    case .blocked(let reason):
      presentBlocked(reason)
      return
    case .start:
      break
    default:
      return
    }
    beginReadAloudProcessing(text: text) { [speechService] onChunkReady in
      try await speechService.readSelectionAloud(text, onChunkReady: onChunkReady)
    }
  }

  // Selection-based Read Aloud (HotKey + menu item + everything it needs) copies via ⌘C, which
  // requires Accessibility. The App Store build omits the menu item, the hotkey wiring, and the
  // settings row — so these entry points have no caller there. Compile them out too rather than
  // keep an unreachable error-popup branch. The Services entry point above stays in both builds.
  #if !APP_STORE
  /// HotKey entry point: copies the user's selection, then runs Read Aloud on it. Pressing the
  /// shortcut again while a TTS phase is running cancels playback (mirrors the chat read-aloud
  /// stop semantics).
  func readAloud() { triggerReadSelectedTextAloud() }

  /// Menu-item entry point: AppKit requires `@objc` for menu selectors. Same behavior as the
  /// HotKey path.
  @objc func readAloudFromMenu() { triggerReadSelectedTextAloud() }

  func toggleReadAloudPrompting() {
    if DictationOnlyMode.blocks("Read Aloud Prompt") { return }
    switch availability(.dictatePrompt) {
    case .stop, .cancelPendingStart, .cancelProcessing:
      togglePrompting(template: nil)
      return
    default:
      break
    }
    if attemptReadAloudToggleOff() { return }
    if isLiveMeetingActive {
      DebugLogger.log("READ-ALOUD-PROMPT: ignoring during live meeting")
      return
    }
    // Same gates as Dictate Prompt's `.start` (non-meeting): a missing key or a busy run must
    // not begin a recording whose result cannot be spoken.
    switch availability(.dictatePrompt) {
    case .blocked(let reason):
      presentDictatePromptBlocked(reason)
      return
    case .ignored:
      return
    case .start:
      break
    default:
      return
    }
    let promptModel = Self.selectedPromptModel()
    let preparation = prepareDictatePromptSelection(logPrefix: "READ-ALOUD-PROMPT", model: promptModel)
    guard preparation.ready else { return }
    guard startDictatePrompt(
      feature: "Read Aloud Prompt", selection: preparation.selection, speak: true)
    else { return }
    DebugLogger.log("READ-ALOUD-PROMPT: started")
  }

  @objc func readAloudPromptFromMenu() { toggleReadAloudPrompting() }

  private func triggerReadSelectedTextAloud() {
    if DictationOnlyMode.blocks("Read Aloud") { return }
    if attemptReadAloudToggleOff() { return }
    switch availability(.readAloudSelection) {
    case .ignored(.liveMeetingActive):
      DebugLogger.logWarning("READ-ALOUD-SHORTCUT: ignoring during live meeting")
      return
    case .ignored(.otherModeRecording):
      DebugLogger.logWarning("READ-ALOUD-SHORTCUT: ignoring while another recording is active")
      return
    case .blocked(let reason):
      presentBlocked(reason)
      return
    case .start:
      break
    default:
      return
    }
    guard AccessibilityPermissionManager.checkPermissionForPromptUsage(for: .readAloud) else { return }

    // A blind delay isn't enough: some apps respond to Cmd+C slower than others, and a fixed
    // wait either reads the stale clipboard (too short) or stalls Read Aloud (too long). Poll
    // `NSPasteboard.changeCount` instead — as soon as the frontmost app finishes writing the
    // copy, we read; if no change lands within the deadline, the selection didn't get copied
    // (no focus, no selection, or no accessibility permission for the app being copied from).
    // Snapshot before the synthetic ⌘C overwrites the user's clipboard (same setting and mechanism
    // as Dictate Prompt); `performReadSelectedTextAloud` puts it back once the selection is read.
    // A Dictate Prompt job may already hold the restore point; only a point taken here is dropped.
    let ownsRestorePoint = captureClipboardRestorePointIfEnabled()
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      Task { @MainActor [weak self] in
        guard let self else { return }
        let start = Date()
        let result = await self.copySelection(logPrefix: "READ-ALOUD")
        switch result {
        case .selected:
          let elapsedMs = Int(Date().timeIntervalSince(start) * 1000)
          DebugLogger.log("READ-ALOUD: Pasteboard changed after \(elapsedMs) ms")
          // The user may have triggered another operation during the poll window; only
          // proceed if we're still idle.
          guard case .idle = self.appState else {
            DebugLogger.logWarning("READ-ALOUD: Poll completed but state is no longer idle — abandoning")
            if ownsRestorePoint { self.clipboardManager.discardRestorePoint() }
            return
          }
          self.performReadSelectedTextAloud(ownsRestorePoint: ownsRestorePoint)
        case .editorLineCopy, .nothing:
          if case .nothing = result {
            DebugLogger.logWarning(
              "READ-ALOUD: Pasteboard never changed — Cmd+C did not land on a selection")
          }
          if ownsRestorePoint { self.clipboardManager.discardRestorePoint() }
          guard case .idle = self.appState else {
            DebugLogger.logWarning(
              "READ-ALOUD: Poll timed out but state is no longer idle — skipping info popup")
            return
          }
          self.showNoTextSelectedForReadAloud()
        }
      }
    }
  }

  /// Brief info popup shown when Read Aloud finds no selection. Not an error state (no
  /// "Contact Support" button) — pressing the shortcut without selecting text is normal.
  private func showNoTextSelectedForReadAloud() {
    PopupNotificationWindow.showInfo(
      "No text selected. Highlight text first, then press the Read Aloud shortcut.",
      title: "Read Aloud"
    )
  }

  private func performReadSelectedTextAloud(ownsRestorePoint: Bool) {
    // Re-check toggle-off: between the poll-window dispatch and now, the user may have
    // pressed the shortcut again, which would otherwise double-fire `beginReadAloudProcessing`
    // and orphan the first task.
    if attemptReadAloudToggleOff() {
      if ownsRestorePoint { clipboardManager.discardRestorePoint() }
      return
    }
    // Spoken as copied. The old clipboard cleaner cut runs of identical characters
    // ("1000000" became "1000"); whitespace is the only normalization left.
    let copiedText = clipboardManager.getClipboardText()?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    // The selection is in hand: give the user their previous clipboard back (no paste follows, so
    // there is no receiving app to wait for).
    if clipboardManager.restorePendingSnapshot(afterForeignWriteAt: NSPasteboard.general.changeCount) {
      DebugLogger.log("READ-ALOUD: Restored the clipboard contents from before the selection copy")
    }
    guard let selectedText = copiedText, !selectedText.isEmpty else {
      DebugLogger.logWarning("READ-ALOUD: Pasteboard changed but text is empty")
      showNoTextSelectedForReadAloud()
      return
    }
    beginReadAloudProcessing(text: selectedText) { [speechService] onChunkReady in
      try await speechService.readSelectionAloud(selectedText, onChunkReady: onChunkReady)
    }
  }
  #endif
}

// MARK: - FnDictationToggleDelegate (Fn Key Dictation)
extension MenuBarController: FnDictationToggleDelegate {
  func fnDictationStart() -> Bool {
    // fn-down must never cancel in-flight work or stop a recording the user started
    // otherwise — it only ever begins a fresh dictation.
    guard !isTranscriptionProcessing, !isDictationRecordingActive() else { return false }
    guard startDictateForCurrentMode() else {
      fnStartedRecordingID = nil
      return false
    }
    fnStartedRecordingID = recording?.id
    return isDictationRecordingActive()
  }

  func fnDictationStop() {
    guard isDictationRecordingActive() else { return }
    toggleTranscription()
  }

  func fnDictationIsRecording() -> Bool {
    // Fn only ends the recording it started, never one another shortcut began — even of the same kind.
    guard isDictationRecordingActive(), let id = fnStartedRecordingID else { return false }
    return recording?.id == id
  }

  // Same decision as ⌘1. Dictate Live inserting its last pieces, and a Dictate Prompt still in
  // the chunk phases, are not `.cancelProcessing`. A meeting never is either — that branch runs
  // first in `ModeAvailability` — so Fn falls through to starting a dictation segment.
  func fnDictationIsProcessing() -> Bool {
    availability(.dictate) == .cancelProcessing
  }

  func fnDictationCancelProcessing() {
    guard fnDictationIsProcessing() else { return }
    DebugLogger.log("SHORTCUTS: Cancelling in-flight transcription via Fn")
    cancelInFlightTranscription()
  }

  func fnDictationDiscard() {
    guard isDictationRecordingActive() else { return }
    // During a live meeting the discard flag would strand the active segment (the discard
    // branch in audioRecorderDidFinishRecording runs before segment cleanup), so let an
    // accidental tap flow through the normal pipeline — a ~0.3s clip transcribes to nothing.
    if isLiveMeetingActive {
      toggleTranscription()
      return
    }
    DebugLogger.log("AUDIO: Discarding Fn dictation recording")
    RecordingIndicatorManager.shared.hide()
    if audioRecorder.stopRecording() {
      recording?.discardOnFinish = true
    } else {
      cancelPendingRecordingStart()
      if case .recording = appState { appState = appState.finish() }
    }
  }
}

// MARK: - ChunkProgressDelegate (Chunked Transcription Progress)
extension MenuBarController: ChunkProgressDelegate {

  /// Generate status grid string for popup display
  /// Example: "1:● 2:◐ 3:◐ 4:○"
  private func generateStatusGrid() -> String {
    return chunkStatuses.enumerated().map { index, status in
      "\(index + 1):\(status.symbol)"
    }.joined(separator: " ")
  }

  /// Chunk context (`tts` / `transcription`) of the in-flight processing state. Falls back to
  /// `.transcription` when not in `.processing` — only reached if a delegate callback lands
  /// after teardown, where the safe default keeps captions readable.
  private var currentChunkContext: AppState.ProcessingMode.ChunkContext {
    if case .processing(let mode) = appState { return mode.chunkContext }
    return .transcription
  }

  /// Assigns a chunk-progress processing state, but only while the app is still in a processing
  /// phase. With progressive Read Aloud playback, chunks 2…N finish *after* chunk 1 started
  /// playing and `appState` moved to `.speaking`; a late `.processingChunks` assignment there
  /// would drag the menu bar back into a busy state and — worse — make `isTTSRunning` true again,
  /// so the next Stop press would take the "cancel synthesis" branch instead of stopping audio.
  private func setChunkProcessingState(_ state: AppState) -> Bool {
    guard case .processing = appState else { return false }
    appState = state
    return true
  }

  /// Whether the chunk pipeline may raise its progress popups at all.
  ///
  /// Two flows must never see them. The bottom-center pill already shows processing for
  /// pill-driven flows, so a popup on top is redundant feedback (same rule as the success popup
  /// in `performTranscription`). And a live meeting has no business raising progress UI at all —
  /// its chunks now pass `reportsProgress: false` so they never reach this delegate, and this
  /// clause keeps that true for any future caller that forgets, including the meeting-resume
  /// path. A dictation started *during* a meeting is unaffected: it shows the pill, so the first
  /// clause already suppressed its popups.
  private var showsChunkProgressPopups: Bool {
    !RecordingIndicatorManager.shared.isVisible && !isLiveMeetingActive
  }

  func chunkingStarted(totalChunks: Int) {
    // Initialize all chunks as pending
    chunkStatuses = Array(repeating: .pending, count: totalChunks)

    // Derive TTS vs transcription from current appState (we're still in .ttsProcessing or .transcribing)
    let context = currentChunkContext
    let isTTS = context == .tts

    // A live meeting owns `appState`; a chunked segment inside it must not overwrite it (R107).
    guard setChunkProcessingState(.processing(.splitting(context: context))) else { return }
    updateMenuBarIcon()

    // The bottom-center pill already shows processing for pill-driven flows — chunk
    // popups on top would be redundant feedback (same rule as the success popup in
    // performTranscription). Popups remain for pill-less flows like TTS chunking.
    if showsChunkProgressPopups {
      if isTTS {
        PopupNotificationWindow.showProcessing(
          "Splitting text into \(totalChunks) chunks...",
          title: "Processing Long Text"
        )
      } else {
        PopupNotificationWindow.showProcessing(
          "Splitting audio into \(totalChunks) chunks...",
          title: "Processing Long Audio"
        )
      }
    }

    DebugLogger.log("CHUNK-PROGRESS: Started chunking, \(totalChunks) total chunks (TTS: \(isTTS))")
  }

  /// The one transition every per-chunk callback makes: record the chunk's status, move the
  /// state machine (only while still processing — see `setChunkProcessingState`), refresh the
  /// icon, and redraw the status grid in the popup. `popupSuffix` is an extra line under the
  /// grid; `logIfSkipped` is what to say when the transition was refused because playback
  /// already started.
  private func applyChunkStatus(
    _ status: ChunkStatus, at index: Int, popupSuffix: String? = nil, logIfSkipped: String? = nil
  ) -> Bool {
    chunkStatuses[index] = status
    let context = currentChunkContext
    guard setChunkProcessingState(
      .processing(.processingChunks(statuses: chunkStatuses, context: context)))
    else {
      if let logIfSkipped { DebugLogger.logDebug("CHUNK-PROGRESS: \(logIfSkipped)") }
      return false
    }
    updateMenuBarIcon()
    updateChunkPopup(context: context, popupSuffix: popupSuffix)
    return true
  }

  /// Popups only for pill-less flows, see `chunkingStarted`.
  private func updateChunkPopup(context: AppState.ProcessingMode.ChunkContext, popupSuffix: String? = nil) {
    guard showsChunkProgressPopups else { return }
    let statusGrid = generateStatusGrid()
    PopupNotificationWindow.updateProcessing(
      title: context == .tts ? "Synthesizing Speech" : "Processing Audio",
      verbatim: popupSuffix.map { "\(statusGrid)\n\($0)" } ?? statusGrid
    )
  }

  func chunkStarted(index: Int) {
    guard index >= 0 && index < chunkStatuses.count else { return }
    guard applyChunkStatus(.active, at: index) else { return }
    DebugLogger.log("CHUNK-PROGRESS: Chunk \(index) started processing")
  }

  func chunkProgressUpdated(completed: Int, total: Int) {
    // This is now a fallback/summary - individual states tracked via other callbacks
    updateMenuBarIcon()
    DebugLogger.log("CHUNK-PROGRESS: \(completed)/\(total) chunks complete")
  }

  func chunkCompleted(index: Int, text: String) {
    guard index >= 0 && index < chunkStatuses.count else { return }
    guard applyChunkStatus(
      .completed, at: index,
      logIfSkipped: "Chunk \(index) completed while already playing back")
    else { return }
    DebugLogger.log("CHUNK-PROGRESS: Chunk \(index) completed \(DebugLogger.redacted(text))")
  }

  func chunkFailed(index: Int, error: Error, willRetry: Bool) {
    guard index >= 0 && index < chunkStatuses.count else { return }

    if willRetry {
      // Keep as active (will be re-started via chunkStarted); only the popup changes.
      DebugLogger.logWarning("CHUNK-PROGRESS: Chunk \(index) failed, retrying...")
      updateChunkPopup(context: currentChunkContext, popupSuffix: String(localized: "Retrying chunk \(index + 1)..."))
      return
    }

    if Self.isCancellation(error) {
      DebugLogger.log("CHUNK-PROGRESS: Chunk \(index) cancelled")
      _ = applyChunkStatus(.failed, at: index)
      return
    }

    guard applyChunkStatus(.failed, at: index) else {
      DebugLogger.logError("CHUNK-PROGRESS: Chunk \(index) failed during playback: \(error.logDescription)")
      return
    }
    DebugLogger.logError("CHUNK-PROGRESS: Chunk \(index) failed: \(error.logDescription)")
    // Log to file (replaces CrashLogger)
    DebugLogger.logError(error, context: "Chunk \(index) transcription failed", state: appState)
  }

  func mergingStarted() {
    // Clear chunk statuses (no longer needed for display)
    chunkStatuses = []

    let context = currentChunkContext
    // Read Aloud reaches the merge step with audio already playing (the merged buffer is only a
    // fallback there), so this is a no-op in the common TTS case.
    guard setChunkProcessingState(.processing(.merging(context: context))) else { return }
    updateMenuBarIcon()

    let isTTS = context == .tts

    // Update processing popup with appropriate message (pill-less flows only, see chunkingStarted)
    if showsChunkProgressPopups {
      PopupNotificationWindow.updateProcessing(
        title: "Almost Done",
        verbatim: isTTS ? String(localized: "Merging audio chunks...") : String(localized: "Merging transcription results...")
      )
    }

    DebugLogger.log("CHUNK-PROGRESS: Merging \(isTTS ? "audio chunks" : "transcripts")...")
  }
}

// MARK: - AI app proposals
extension MenuBarController {
  @objc func showAIAppProposals() {
    MCPProposalWindows.shared.showAll()
  }
}

// MARK: - NSMenuDelegate
extension MenuBarController: NSMenuDelegate {
  /// Fires a previously-armed review/support prompt when the user opens the menu (i.e. is
  /// focused on this app rather than the one they were dictating into). No-ops when nothing
  /// is pending.
  func menuWillOpen(_ menu: NSMenu) {
    ReviewPrompter.shared.showPendingPromptIfNeeded()
    // Titles, Stop row, onboarding and history rows are otherwise only refreshed on an `appState`
    // change, which leaves them stale right after launch.
    refreshMenu(menu)
    recordImproveNudgeImpression(menu)
    updateMeetingBacklogItems(menu)
  }

  /// The one-time usage statistics notice waits for the menu to close: a window opened while the
  /// menu is tracking would sit behind it. If the chosen item opened Settings or Chat, that
  /// window's own firing point gets there first and this call finds the notice already spent.
  func menuDidClose(_ menu: NSMenu) {
    DispatchQueue.main.async {
      UsageStatisticsNotice.shared.showIfDue()
    }
  }
}

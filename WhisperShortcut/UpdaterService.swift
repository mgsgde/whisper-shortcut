#if !APP_STORE && canImport(Sparkle)
import AppKit
import Combine
import Foundation
import os
import Sparkle

/// Wraps Sparkle 2 for the direct (GitHub) build. Stable shows a notice and the user decides.
/// Latest downloads in the background and installs and relaunches by itself when the Mac is idle
/// and nothing records. Not compiled into the App Store build.
@MainActor
final class UpdaterService: NSObject, ObservableObject {
  static let shared = UpdaterService()

  @Published private(set) var canCheckForUpdates: Bool = false
  @Published private(set) var lastUpdateCheckDate: Date?
  /// Feed the direct build checks. Stable until the user picks Latest. See `UpdateChannel`.
  @Published private(set) var channel: UpdateChannel = UpdateChannel.current()

  /// Bridges `SPUUpdater.automaticallyChecksForUpdates` for the Settings toggle.
  var automaticallyChecksForUpdates: Bool {
    get { controller.updater.automaticallyChecksForUpdates }
    set {
      objectWillChange.send()
      controller.updater.automaticallyChecksForUpdates = newValue
      DebugLogger.log("UPDATER: automatic checks \(newValue ? "enabled" : "disabled")")
    }
  }

  private var controller: SPUStandardUpdaterController!
  /// A scheduled update that arrived while a meeting recorded or Dictate Live ran and was held back
  /// (see `standardUserDriverShouldHandleShowingScheduledUpdate`). Shown when that ends.
  private var deferredScheduledUpdate = false
  /// True from the start of a Dictate Live recording until its last piece is inserted. A lock, not
  /// MainActor state, because Sparkle's delegate callbacks are nonisolated.
  nonisolated private static let dictateLiveActive = OSAllocatedUnfairLock(initialState: false)
  /// True whenever `appState` is not idle. Same reason as `dictateLiveActive`: Sparkle calls back
  /// off the main actor.
  nonisolated private static let appBusy = OSAllocatedUnfairLock(initialState: false)
  /// Chat view models with a request in flight. Chat runs outside `appState`, and a relaunch
  /// would cut its answer off.
  nonisolated private static let chatSending = OSAllocatedUnfairLock(initialState: Set<ObjectIdentifier>())

  /// Set by `MenuBarController` when Dictate Live starts and clears.
  nonisolated static func setDictateLiveActive(_ active: Bool) {
    dictateLiveActive.withLock { $0 = active }
  }

  /// Set by `MenuBarController` on every `appState` change.
  nonisolated static func setAppBusy(_ busy: Bool) {
    appBusy.withLock { $0 = busy }
  }

  /// Set by `ChatViewModel` while one of its sessions has a request in flight.
  nonisolated static func setChatSending(_ owner: ObjectIdentifier, _ sending: Bool) {
    chatSending.withLock {
      if sending {
        $0.insert(owner)
      } else {
        $0.remove(owner)
      }
    }
  }

  /// Latest only: an update already downloaded, installed by calling this once the Mac is idle.
  /// Calling it quits and relaunches the app.
  private var pendingSilentInstall: (() -> Void)?
  private var pendingSilentInstallVersion: String?
  private var silentInstallTimer: Timer?
  /// The waiting line is logged once per downloaded version, not on every timer tick.
  private var silentInstallWaitLoggedForVersion: String?
  private var started = false
  private var observations: [NSKeyValueObservation] = []

  private override init() {
    super.init()
    controller = SPUStandardUpdaterController(
      startingUpdater: false, updaterDelegate: self, userDriverDelegate: self)
  }

  /// Idempotent. Called once from `applicationDidFinishLaunching`.
  func start() {
    guard !started else { return }
    started = true
    let updater = controller.updater
    do {
      try updater.start()
    } catch {
      DebugLogger.log("UPDATER: failed to start Sparkle: \(error.logDescription)")
    }
    applyChannelPolicy(channel)

    canCheckForUpdates = updater.canCheckForUpdates
    lastUpdateCheckDate = updater.lastUpdateCheckDate
    observations = [
      updater.observe(\.canCheckForUpdates, options: [.new]) { [weak self] _, change in
        let value = change.newValue ?? false
        Task { @MainActor in self?.canCheckForUpdates = value }
      },
      updater.observe(\.lastUpdateCheckDate, options: [.new]) { [weak self] updater, _ in
        let value = updater.lastUpdateCheckDate
        Task { @MainActor in self?.lastUpdateCheckDate = value }
      },
    ]
    DebugLogger.log("UPDATER: started (channel \(channel.rawValue))")
  }

  /// Persists the channel and, once Sparkle is running, reschedules the check so the next cycle
  /// reads the new channel.
  func setChannel(_ newValue: UpdateChannel) {
    UserDefaults.standard.set(newValue.rawValue, forKey: UserDefaultsKeys.updateChannel)
    channel = newValue
    DebugLogger.log("UPDATER: channel \(newValue.rawValue)")
    if newValue != .latest {
      let hadPending = pendingSilentInstall != nil || pendingSilentInstallVersion != nil
        || silentInstallTimer != nil
      silentInstallTimer?.invalidate()
      silentInstallTimer = nil
      pendingSilentInstall = nil
      pendingSilentInstallVersion = nil
      if hadPending {
        DebugLogger.log("UPDATER: pending silent install cancelled (channel \(newValue.rawValue))")
      }
    }
    if started {
      applyChannelPolicy(newValue)
      controller.updater.resetUpdateCycleAfterShortDelay()
    }
  }

  /// Latest downloads and may install with no click. Stable keeps the notice and waits for Install.
  private func applyChannelPolicy(_ channel: UpdateChannel) {
    let automatic = channel == .latest
    controller.updater.automaticallyDownloadsUpdates = automatic
    DebugLogger.log(
      "UPDATER: automatic install \(automatic ? "on" : "off") for channel \(channel.rawValue)")
  }

  /// Stores Sparkle's install block and retries once a minute until the Mac is idle and this
  /// process is not recording or otherwise busy. The block quits and relaunches the app.
  private func beginSilentInstall(version: String, handler: @escaping () -> Void) {
    silentInstallTimer?.invalidate()
    pendingSilentInstall = handler
    pendingSilentInstallVersion = version
    silentInstallWaitLoggedForVersion = nil
    DebugLogger.log("UPDATER: \(version) downloaded, installing when idle")
    silentInstallTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
      Task { @MainActor in
        self?.trySilentInstall()
      }
    }
    trySilentInstall()
  }

  private func trySilentInstall() {
    guard let handler = pendingSilentInstall, let version = pendingSilentInstallVersion else {
      silentInstallTimer?.invalidate()
      silentInstallTimer = nil
      return
    }
    let idleSeconds = CGEventSource.secondsSinceLastEventType(
      .combinedSessionState,
      eventType: CGEventType(rawValue: ~0)!
    )
    let ready = !Self.thisProcessIsBusyWithLiveWork() && idleSeconds >= 120
    guard ready else {
      if silentInstallWaitLoggedForVersion != version {
        silentInstallWaitLoggedForVersion = version
        DebugLogger.log("UPDATER: silent install waiting (busy or user active)")
      }
      return
    }
    silentInstallTimer?.invalidate()
    silentInstallTimer = nil
    pendingSilentInstall = nil
    pendingSilentInstallVersion = nil
    DebugLogger.log("UPDATER: installing \(version) silently and relaunching")
    handler()
  }

  /// Called when a live meeting or Dictate Live has finished. A held-back scheduled update is brought up now;
  /// Sparkle keeps that update session open and shows it in focus on the next check.
  func showDeferredUpdateIfAny() {
    guard deferredScheduledUpdate else { return }
    deferredScheduledUpdate = false
    DebugLogger.log("UPDATER: meeting or dictation ended, showing the deferred scheduled update")
    controller.checkForUpdates(nil)
  }

  /// User-initiated check.
  func checkForUpdates() {
    DebugLogger.log("UPDATER: user-initiated check")
    controller.checkForUpdates(nil)
  }
}

extension UpdaterService: SPUUpdaterDelegate {
  nonisolated func feedURLString(for updater: SPUUpdater) -> String? {
    #if DEBUG
    if let override = UserDefaults.standard.string(forKey: "SparkleFeedURLOverride"), !override.isEmpty {
      DebugLogger.log("UPDATER: using feed override \(override)")
      return override
    }
    #endif
    return AppConstants.sparkleFeedURL
  }

  /// Stable allows no extra channel (untagged items only). Latest also allows `latest`.
  nonisolated func allowedChannels(for updater: SPUUpdater) -> Set<String> {
    UpdateChannel.current().allowedSparkleChannels
  }

  /// Latest takes the downloaded update and installs it later, with no window, once the Mac is idle.
  /// Stable returns false so Sparkle keeps today's notice. Returning true stalls later cycles until
  /// the stored block runs; that block quits and relaunches the app.
  nonisolated func updater(
    _ updater: SPUUpdater,
    willInstallUpdateOnQuit item: SUAppcastItem,
    immediateInstallationBlock immediateInstallHandler: @escaping () -> Void
  ) -> Bool {
    guard UpdateChannel.current() == .latest else { return false }
    let version = item.displayVersionString
    let handler = immediateInstallHandler
    Task { @MainActor in
      UpdaterService.shared.beginSilentInstall(version: version, handler: handler)
    }
    return true
  }

  nonisolated func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
    if let error {
      DebugLogger.log("UPDATER: update cycle finished with error: \(error.logDescription)")
    } else {
      DebugLogger.log("UPDATER: update cycle finished")
      // Sparkle only reports "no update" here, never the feed's newest version, so the log
      // cannot compare the two without new plumbing. Record what the client is and which
      // channel it reads: a "no update found" on Stable may simply mean the channel is
      // behind the newest release, not that the app is current. Latest sees every release.
      let channel = UpdateChannel.current()
      let hint =
        channel == .stable
        ? "; on Stable this can mean the channel is behind the newest release"
        : "; Latest sees every published release"
      DebugLogger.log(
        "UPDATER: no update found for \(AppConstants.appVersion) (build \(AppConstants.appBuildNumber)) "
          + "on channel \(channel.rawValue)" + hint
      )
    }
  }
}

extension UpdaterService: SPUStandardUserDriverDelegate {
  nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }

  nonisolated func standardUserDriverShouldHandleShowingScheduledUpdate(
    _ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool
  ) -> Bool {
    // A scheduled update must not pop a window (and steal focus) while this process records a
    // live meeting or inserts Dictate Live pieces. Declining here defers it until that ends.
    if Self.thisProcessIsBusyWithLiveWork() {
      DebugLogger.log(
        "UPDATER: deferring scheduled update \(update.displayVersionString) (meeting recording or Dictate Live)")
      Task { @MainActor in UpdaterService.shared.deferredScheduledUpdate = true }
      return false
    }
    return true
  }

  nonisolated private static func thisProcessIsBusyWithLiveWork() -> Bool {
    thisProcessIsRecordingMeeting() || dictateLiveActive.withLock { $0 } || appBusy.withLock { $0 }
      || chatSending.withLock { !$0.isEmpty }
  }

  /// True when the live-meeting marker belongs to this process (written at session start, cleared
  /// at the end). File-based so it is safe from Sparkle's nonisolated delegate callbacks.
  nonisolated private static func thisProcessIsRecordingMeeting() -> Bool {
    guard let payload = LiveMeetingRecordingMarker.read()?.payload else { return false }
    return payload.pid == getpid()
  }

  nonisolated func standardUserDriverWillHandleShowingUpdate(
    _ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState
  ) {
    guard !state.userInitiated else { return }
    guard handleShowingUpdate, !Self.thisProcessIsBusyWithLiveWork() else { return }
    DebugLogger.log("UPDATER: scheduled update found: \(update.displayVersionString)")
    // Menu-bar (LSUIElement) app: bring Sparkle's alert in front of other windows.
    Task { @MainActor in NSApp.activate(ignoringOtherApps: true) }
  }
}
#endif

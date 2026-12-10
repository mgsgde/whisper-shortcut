//
//  ImproveNudge.swift
//  WhisperShortcut
//
//  Whether the menu-bar "Improve Setup…" row shows a dot. `shouldShow` is pure: the menu
//  caches one Bool and the tests never touch the disk, the network, or a model.
//

import Foundation

extension Notification.Name {
  /// Posted when `/improve` takes the online path, so the menu drops its nudge without
  /// waiting for the next eligibility pass.
  static let improveDidRun = Notification.Name("improveDidRun")
}

enum ImproveNudge {
  static let minimumInteractions = 200
  static let minimumRetrySignals = 3
  static let maximumImpressions = 3
  /// A run newer than this keeps the nudge off.
  static let lastRunStaleAfter: TimeInterval = 42 * day
  /// One impression per this window, and the nudge stays off until the window ends.
  static let impressionWindow: TimeInterval = 30 * day
  /// `dictationRestart` + `promptRetry` only count inside this window.
  static let retryWindow: TimeInterval = 14 * day
  static let launchDelay: TimeInterval = 60
  static let refreshInterval: TimeInterval = 6 * 60 * 60
  /// While a recording or a live meeting is running the refresh is skipped and tried again.
  static let busyRetryDelay: TimeInterval = 60

  private static let day: TimeInterval = 24 * 60 * 60

  struct Snapshot: Equatable {
    var usageDataSavingOn: Bool
    var interactionCount: Int
    var lastRunAt: Date?
    var nudgeCount: Int
    var nudgeShownAt: Date?
    var hasFinding: Bool
    var retrySignalCount: Int
    var now: Date
  }

  /// Usage data on, enough history, no recent review, fewer than three impressions and the
  /// last one outside the window, and something concrete: a settings finding or three
  /// restart/retry signals.
  static func shouldShow(_ snapshot: Snapshot) -> Bool {
    guard snapshot.usageDataSavingOn else { return false }
    guard snapshot.interactionCount >= minimumInteractions else { return false }
    if let lastRunAt = snapshot.lastRunAt,
      snapshot.now.timeIntervalSince(lastRunAt) <= lastRunStaleAfter
    {
      return false
    }
    guard snapshot.nudgeCount < maximumImpressions else { return false }
    if let shownAt = snapshot.nudgeShownAt,
      snapshot.now.timeIntervalSince(shownAt) <= impressionWindow
    {
      return false
    }
    return snapshot.hasFinding || snapshot.retrySignalCount >= minimumRetrySignals
  }

  /// Reads the logs and the settings findings. No LLM, no network. Does not call
  /// `SettingsAdvisor.review` (that suppresses nag-once model findings).
  static func loadSnapshot(now: Date = Date(), defaults: UserDefaults = .standard) -> Snapshot {
    let interactionFiles = UserContextLog.files(
      stream: .interactions,
      in: ContextLogger.shared.directoryURL,
      lastDays: ContextLogger.contentRetentionDays,
      now: now)
    // One extra day of files so a signal just inside `retryWindow` is not dropped because
    // its file's midnight sits before the calendar cutoff.
    let signalFiles = ContextLogger.shared.signalLogFiles(lastDays: 15)
    let signals = UserContextLog.decodeLines(signalFiles, as: SignalLogEntry.self)
    // Permission and Service Management reads belong on the main thread. The log scan above
    // does not, and the menu never waits on either: it only reads the cached Bool.
    let hasFinding = onMain {
      !SettingsAdvisor.findingsWithoutSideEffects(
        catalog: AppSettingsChatTool.liveCatalog,
        deps: .live,
        suppressions: ImproveSuppressions(defaults: defaults)
      ).isEmpty
    }
    return Snapshot(
      usageDataSavingOn: defaults.bool(forKey: UserDefaultsKeys.contextLoggingEnabled),
      interactionCount: countNonEmptyLines(in: interactionFiles),
      lastRunAt: defaults.object(forKey: UserDefaultsKeys.improveLastRunAt) as? Date,
      nudgeCount: defaults.integer(forKey: UserDefaultsKeys.improveNudgeCount),
      nudgeShownAt: defaults.object(forKey: UserDefaultsKeys.improveNudgeShownAt) as? Date,
      hasFinding: hasFinding,
      retrySignalCount: retrySignalCount(in: signals, now: now),
      now: now)
  }

  /// Counts this 30-day window once. False when the window was already counted.
  @discardableResult
  static func recordImpression(defaults: UserDefaults = .standard, now: Date = Date()) -> Bool {
    if let shownAt = defaults.object(forKey: UserDefaultsKeys.improveNudgeShownAt) as? Date,
      now.timeIntervalSince(shownAt) <= impressionWindow
    {
      return false
    }
    defaults.set(now, forKey: UserDefaultsKeys.improveNudgeShownAt)
    let count = defaults.integer(forKey: UserDefaultsKeys.improveNudgeCount) + 1
    defaults.set(count, forKey: UserDefaultsKeys.improveNudgeCount)
    return true
  }

  /// The online `/improve` path ran. Offline and on-device paths do not call this.
  static func noteRan(defaults: UserDefaults = .standard, now: Date = Date()) {
    defaults.set(now, forKey: UserDefaultsKeys.improveLastRunAt)
  }

  /// `dictationRestart` uses the same auto-paste filter as `UsageReport`; `promptRetry` counts
  /// as itself. Both have to fall inside `retryWindow`.
  static func retrySignalCount(in signals: [SignalLogEntry], now: Date) -> Int {
    var count = 0
    for entry in signals {
      guard let date = UserContextLog.timestamp(entry.ts) else { continue }
      let age = now.timeIntervalSince(date)
      guard age >= 0, age <= retryWindow else { continue }
      if OutcomeSignal(rawValue: entry.kind) == .promptRetry || UsageReport.isCountedDictationRestart(entry) {
        count += 1
      }
    }
    return count
  }

  private static func onMain<T>(_ body: () -> T) -> T {
    if Thread.isMainThread { return body() }
    return DispatchQueue.main.sync(execute: body)
  }

  private static func countNonEmptyLines(in files: [URL]) -> Int {
    var count = 0
    for url in files {
      guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
      for line in text.split(whereSeparator: \.isNewline) {
        if !line.trimmingCharacters(in: .whitespaces).isEmpty { count += 1 }
      }
    }
    return count
  }
}

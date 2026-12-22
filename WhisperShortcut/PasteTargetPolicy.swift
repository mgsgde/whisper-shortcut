import Foundation

/// An app that can receive the synthetic ⌘V: its process id plus bundle id (either may match; a
/// restarted app gets a new pid but keeps its bundle id).
struct PasteTarget: Equatable {
  let pid: Int32
  let bundleId: String?

  func isSameApp(as other: PasteTarget) -> Bool {
    if pid == other.pid { return true }
    if let bundleId, let otherBundle = other.bundleId, bundleId == otherBundle { return true }
    return false
  }
}

/// Where auto-paste may send ⌘V. A dictation can finish minutes after it started, so the frontmost
/// app at paste time is not necessarily the one the user dictated into — and ⌘V into the wrong app
/// replaces whatever it has selected. The rule: paste only into the app that was frontmost when the
/// recording started. WhisperShortcut's own windows get ⌘V only when the user dictated into one of
/// their text fields (the Chat input) and that same field still has focus.
///
/// Pure function of the three apps so it is testable without a window server.
enum PasteTargetPolicy {
  enum Action: Equatable {
    /// The frontmost app is the right one (or nothing was recorded and it is not us): post ⌘V.
    case pasteNow
    /// WhisperShortcut (or nothing) is in front: bring the recorded app forward, wait for it to
    /// become frontmost, then post ⌘V.
    case activateRecordedThenPaste
    /// Do not post ⌘V: leave the result on the clipboard for the user's own paste.
    case clipboardOnly
  }

  /// The pill text shown when the result stayed on the clipboard.
  static let copiedHint = String(localized: "Copied – press ⌘V to paste")

  /// - Parameter ownTextFieldStillFocused: WhisperShortcut had an editable text field focused when
  ///   the recording started, and the same window still has one focused now. Without it the
  ///   frontmost own window is the pill, Settings or a popup, where ⌘V lands nowhere useful.
  static func action(
    frontmost: PasteTarget?, recorded: PasteTarget?, own: PasteTarget,
    ownTextFieldStillFocused: Bool = false
  ) -> Action {
    if let recorded, recorded.isSameApp(as: own) {
      let frontmostIsOwn = frontmost.map { $0.isSameApp(as: own) } ?? false
      return frontmostIsOwn && ownTextFieldStillFocused ? .pasteNow : .clipboardOnly
    }
    let frontmostIsOwn = frontmost.map { $0.isSameApp(as: own) } ?? false
    guard let recorded else {
      return frontmostIsOwn || frontmost == nil ? .clipboardOnly : .pasteNow
    }
    if let frontmost, !frontmostIsOwn {
      // The user moved on to another app on purpose: do not yank focus back, and do not paste
      // into an app they never dictated into.
      return frontmost.isSameApp(as: recorded) ? .pasteNow : .clipboardOnly
    }
    // Only our own window (or nothing) is in front, e.g. after the user clicked the pill or
    // Settings: hand focus back to where they dictated.
    return .activateRecordedThenPaste
  }
}

/// When "Paste Last Dictation" may touch the clipboard. It shares the restore point with the
/// running job, so it runs only when no recording or processing could own one. A live meeting by
/// itself holds `appState` for hours without using the clipboard, so it does not block.
enum PasteLastDictationPolicy {
  /// - Parameters:
  ///   - recordingIntentActive: a recording exists, including one still waiting for the mic while
  ///     `appState` is idle (Dictate Prompt has taken its restore point by then).
  ///   - meetingSegmentActive: a Dictate / Dictate Prompt inside a meeting, recording or processing.
  static func isAllowed(
    state: AppState, recordingIntentActive: Bool, meetingSegmentActive: Bool
  ) -> Bool {
    guard !recordingIntentActive, !meetingSegmentActive else { return false }
    switch state {
    case .idle, .feedback, .speaking, .recording(.liveMeeting): return true
    case .recording(.transcription), .recording(.prompt), .processing: return false
    }
  }
}

/// Whether the pasteboard still holds exactly what auto-paste put there. The synthetic ⌘V is read
/// by the receiving app some time later (lazily in browsers, Citrix, RDP), so a pasteboard that
/// changed in between would paste the previous clipboard — or a previous dictation — instead.
///
/// Pure functions of the counts and strings so they are testable without a pasteboard.
enum ClipboardPasteGuard {
  /// ⌘V may be sent only while the pasteboard is the one we wrote.
  static func pasteAllowed(
    changeCountAtWrite: Int, currentChangeCount: Int, expectedText: String?, currentText: String?
  ) -> Bool {
    guard currentChangeCount == changeCountAtWrite else { return false }
    return currentText == expectedText
  }

  /// The old clipboard may be put back only if nothing wrote since our write (the user copying
  /// something new must not be overwritten).
  static func restoreAllowed(changeCountAtWrite: Int, currentChangeCount: Int) -> Bool {
    currentChangeCount == changeCountAtWrite
  }

  enum DelayedAction: Equatable {
    /// A newer paste owns the pasteboard and its restore point: touch nothing.
    case ignore
    /// Newest paste, pasteboard still ours: put the old clipboard back (or clear it).
    case restore
    /// Newest paste, something else wrote meanwhile: drop the restore point, leave the pasteboard.
    case discard
  }

  /// What the closure scheduled after a paste may do once its delay is over. Only the closure of
  /// the newest paste acts; a stale one must not discard a newer job's restore point.
  static func delayedAction(
    generation: Int, latestGeneration: Int, changeCountAtWrite: Int, currentChangeCount: Int
  ) -> DelayedAction {
    guard generation == latestGeneration else { return .ignore }
    return restoreAllowed(changeCountAtWrite: changeCountAtWrite, currentChangeCount: currentChangeCount)
      ? .restore : .discard
  }
}

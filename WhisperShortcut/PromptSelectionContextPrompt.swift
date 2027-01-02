#if !APP_STORE
import AppKit

/// Asks a user who switched on screen context before it covered selected text whether it may.
///
/// Asked once by itself, shortly after a Dictate Prompt run on selected text has pasted its result:
/// that is where the missing context was felt, and never at launch or over a recording. A "no"
/// leaves everything as it was; Settings → Dictate Prompt keeps the offer.
@MainActor
enum PromptSelectionContextPrompt {
  private static var isShowing = false

  /// Call after an edit run. `isBusy` is read again when the dialog is about to show: if the user
  /// already started the next recording, the question waits for a later run.
  static func scheduleAfterEditRun(isBusy: @escaping @MainActor () -> Bool) {
    guard !TestHost.isActive, !OfflineMode.isEnabled, PromptSelectionContextConsent.shouldAsk() else { return }
    Task { @MainActor in
      try? await Task.sleep(for: .seconds(2))
      guard !isBusy(), PromptSelectionContextConsent.shouldAsk() else { return }
      present()
    }
  }

  /// Shows the question for every kind still waiting. Also behind the button in Settings.
  static func present(onFinish: @escaping () -> Void = {}) {
    let kinds = PromptSelectionContextConsent.pendingKinds()
    guard !isShowing, !kinds.isEmpty else { return }
    let alert = makeAlert(for: kinds)

    isShowing = true
    let finish: (NSApplication.ModalResponse) -> Void = { response in
      isShowing = false
      let allowed = response == .alertFirstButtonReturn
      if allowed { kinds.forEach { PromptSelectionContextConsent.grant($0) } }
      PromptSelectionContextConsent.markAsked()
      DebugLogger.log("PROMPT-CONTEXT: selection consent \(allowed ? "granted" : "declined") (\(kinds.count) kinds)")
      onFinish()
    }
    if let window = NSApp.keyWindow, window.isVisible {
      alert.beginSheetModal(for: window, completionHandler: finish)
    } else {
      NSApp.activate(ignoringOtherApps: true)
      finish(alert.runModal())
    }
  }

  static func makeAlert(for kinds: [PromptSelectionContextConsent.Kind]) -> NSAlert {
    let list = kinds.map { "• " + label(for: $0) }.joined(separator: "\n")

    let alert = NSAlert()
    alert.alertStyle = .informational
    alert.messageText = String(localized: "Send context with selected text too?")
    alert.informativeText = String(localized: "Until now, Dictate Prompt sent this only when nothing was selected:\n\n\(list)\n\nIf you allow it, it is also sent when text is selected, so \"format this like the bullet above\" works. With a cloud model, it goes to its provider. Never for password fields or password managers.\n\nYou can change this in Settings → Dictate Prompt.")
    // No Return key on Allow: the dialog can appear while the user is typing, and a line break
    // must not count as consent.
    alert.addButton(withTitle: String(localized: "Allow")).keyEquivalent = ""
    let decline = alert.addButton(withTitle: String(localized: "Only Without Selection"))
    decline.keyEquivalent = "\u{1b}"
    // With keyboard navigation on, Space presses the focused button: that must not be Allow either.
    alert.layout()
    alert.window.initialFirstResponder = decline
    return alert
  }

  private static func label(for kind: PromptSelectionContextConsent.Kind) -> String {
    switch kind {
    case .fieldText: return String(localized: "Text around the cursor, up to 4,000 characters")
    case .windowImage: return String(localized: "A picture of the front window")
    }
  }
}
#endif

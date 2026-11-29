import Foundation

/// Where Dictate Prompt's "selected text" comes from — decided per recording, never from a generic
/// clipboard read.
///
/// The bug this exists for: the synthetic ⌘C copies nothing when nothing is selected, the pasteboard
/// still holds whatever was copied last, and that text used to reach the model as the selection. In
/// a practice that can be the previous patient's note. So a selection only counts when the
/// pasteboard demonstrably changed for *this* recording; everything else is a compose turn.
///
/// The decisions are pure functions of `NSPasteboard.changeCount` values so they can be tested
/// without a pasteboard, a keystroke, or a frontmost app.
enum DictatePromptSelectionDecision {
  /// Did the synthetic ⌘C copy anything? Only a changed `changeCount` proves it did — an unchanged
  /// one means the pasteboard still holds an older copy that has nothing to do with this recording.
  static func copyProducedSelection(changeCountBefore: Int, changeCountAfter: Int) -> Bool {
    changeCountAfter != changeCountBefore
  }

  /// Whether a poll tick of the synthetic ⌘C may take the pasteboard as the selection: the change
  /// count moved AND the pasteboard already exposes a string. A changed count with no string yet
  /// (the source app is still writing its flavors) keeps the poll running until the deadline.
  static func acceptsCopy(changeCountBefore: Int, changeCountAfter: Int, string: String?) -> Bool {
    copyProducedSelection(changeCountBefore: changeCountBefore, changeCountAfter: changeCountAfter)
      && string != nil
  }

  /// One tick of the shared synthetic-⌘C poll (Dictate Prompt, Add to Glossary, Read Aloud).
  enum PollTick: Equatable {
    /// The pasteboard now holds the text ⌘C just copied.
    case selected(String)
    /// VS Code-family ⌘C with nothing selected copied the whole current line.
    case editorLineCopy
    /// Unchanged, flavors still arriving, or a delayed restore of our own paste.
    case pending
  }

  /// A delayed clipboard restore from the previous paste also bumps the change count; that is
  /// the old clipboard (maybe the previous patient's note), not what ⌘C just copied. A
  /// VS Code-family whole-line copy is not a selection either. No string yet means the source
  /// app is still writing flavors, so the caller keeps polling.
  static func classifyPollTick(
    changeCountBefore: Int,
    changeCountAfter: Int,
    lastOwnWriteChangeCount: Int?,
    string: String?,
    customData: Data?,
    vscodeEditorData: String?
  ) -> PollTick {
    if let lastOwnWriteChangeCount, changeCountAfter == lastOwnWriteChangeCount {
      return .pending
    }
    guard
      acceptsCopy(
        changeCountBefore: changeCountBefore, changeCountAfter: changeCountAfter, string: string),
      let string
    else { return .pending }
    if isEditorEmptySelectionLineCopy(customData: customData, vscodeEditorData: vscodeEditorData) {
      return .editorLineCopy
    }
    return .selected(string)
  }

  /// True when the copied pasteboard content is a VS Code-family "copy with no selection".
  ///
  /// In VS Code, Cursor and Windsurf, ⌘C with nothing selected copies the whole current line. That
  /// line is not a selection, so it must not reach the model as one (incident 2026-11-06: ⌘2 over
  /// an empty bullet "  - " sent the selection "-" with a 2.5-minute packing list). The editor
  /// marks such copies with `"isFromEmptySelection":true` in its `vscode-editor-data` metadata,
  /// exposed either as that pasteboard type directly or inside Chromium's
  /// `org.chromium.web-custom-data` pickle (strings are UTF-16LE there; UTF-8 is a fallback).
  static func isEditorEmptySelectionLineCopy(customData: Data?, vscodeEditorData: String?) -> Bool {
    if let vscodeEditorData, containsEmptySelectionMarker(vscodeEditorData) { return true }
    guard let customData else { return false }
    if let utf16 = String(data: customData, encoding: .utf16LittleEndian),
      containsEmptySelectionMarker(utf16)
    {
      return true
    }
    if let utf8 = String(data: customData, encoding: .utf8), containsEmptySelectionMarker(utf8) {
      return true
    }
    return false
  }

  private static func containsEmptySelectionMarker(_ text: String) -> Bool {
    text.range(of: #""isFromEmptySelection"\s*:\s*true"#, options: .regularExpression) != nil
  }

  /// App Store build with a local model: there is no synthetic ⌘C (it would need Accessibility), so
  /// the user copies first and the clipboard is read as-is. It counts as a selection only when the
  /// pasteboard changed since the last Dictate Prompt run consumed it (or since launch) **and** that
  /// change was not the app's own write — its result copy or its clipboard restore.
  ///
  /// Residual risk, by construction: a copy the user made themselves and then forgot about (say the
  /// previous patient's note, copied by hand into another program) still looks fresh to the next
  /// Dictate Prompt. Nothing on the pasteboard says *why* it was copied; only a real selection read
  /// (⌘C, which this build may not post) could tell.
  static func clipboardIsFreshSelection(
    currentChangeCount: Int, lastConsumedChangeCount: Int, lastOwnWriteChangeCount: Int?
  ) -> Bool {
    guard currentChangeCount != lastConsumedChangeCount else { return false }
    if let lastOwnWriteChangeCount, currentChangeCount == lastOwnWriteChangeCount { return false }
    return true
  }

  /// Copied text as Dictate Prompt uses it: trimmed, nil when nothing is left.
  static func selectionText(from raw: String?) -> String? {
    guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty
    else { return nil }
    return trimmed
  }

  /// Whether a Dictate Prompt turn must be refused because it edits a selection that isn't there:
  /// nothing selected, no screenshot standing in for the selection, and the instruction is an edit
  /// quick action or only a bare edit command. The timeout placeholder is not judged.
  static func refusesEditWithoutSelection(
    hasSelection: Bool, hadScreenshot: Bool, instruction: String, isEditQuickAction: Bool,
    isTemplateTurn: Bool = false
  ) -> Bool {
    // A template note that starts with "Korrigiere …" is content for the format, not an edit command.
    if isTemplateTurn { return false }
    return !hasSelection && !hadScreenshot
      && instruction != SpeechService.voiceInstructionPlaceholder
      && (isEditQuickAction || isBareEditCommand(instruction))
  }

  /// True when the spoken instruction is only a filler ("Mhm.", "Äh, ähm."), a lone "0"
  /// (what the transcriber writes for a breath), or `SpeechService.noSpokenInstructionMarker`
  /// (the history transcription heard nothing). Nothing was asked, so the turn must not paste.
  /// Empty input is not a filler: that is the timeout placeholder's neighbor, and a real
  /// instruction ("Korrigiere", "Oh, kürze das") stays false. The timeout placeholder stays false.
  static func isFillerOnlyInstruction(_ instruction: String) -> Bool {
    if instruction == SpeechService.noSpokenInstructionMarker { return true }
    let trimmed = instruction.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !trimmed.isEmpty else { return false }
    let stripped = trimmed
      .trimmingCharacters(in: fillerPunctuation)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if stripped.isEmpty { return true }
    let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ","))
    let tokens = stripped.components(separatedBy: separators).compactMap { piece -> String? in
      let token = piece.trimmingCharacters(in: fillerPunctuation)
      return token.isEmpty ? nil : token
    }
    guard !tokens.isEmpty else { return true }
    return tokens.allSatisfy(isFillerToken)
  }

  /// A filler-only spoken instruction is refused. A quick action's text is typed, and a
  /// template turn formats its selection, so neither is judged here.
  static func refusesFillerOnlyInstruction(
    instruction: String, isQuickAction: Bool, isTemplateTurn: Bool
  ) -> Bool {
    !isQuickAction && !isTemplateTurn && isFillerOnlyInstruction(instruction)
  }

  /// ".", ",", "!", "?" and the ellipsis, stripped from both ends before the filler check.
  private static let fillerPunctuation = CharacterSet(charactersIn: ".,!?…")

  private static func isFillerToken(_ token: String) -> Bool {
    switch token {
    case "mhm", "mm-hmm", "hm", "äh", "ähm", "öhm", "ehm", "oh", "ah", "0":
      return true
    default:
      // "hmm" and longer: h followed by two or more m. A single "hm" is the case above.
      return token.count >= 3 && token.first == "h" && token.dropFirst().allSatisfy { $0 == "m" }
    }
  }

  /// True when the instruction is only an edit command ("Korrigiere", "Rephrase this") and
  /// nothing else. A compose turn with one of these used to let the model invent the text it
  /// was "editing". Extra words ("Korrigiere, mein Geburtsdatum ist 15.08.91", "schreib eine
  /// Notiz") are a real compose request and return false.
  static func isBareEditCommand(_ instruction: String) -> Bool {
    var text = instruction.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    while let last = text.last, last == "." || last == "!" || last == "?" {
      text.removeLast()
    }
    text = strippingLeadingFiller(text.trimmingCharacters(in: .whitespacesAndNewlines))
    guard !text.isEmpty else { return false }
    let range = NSRange(text.startIndex..<text.endIndex, in: text)
    return bareEditCommandRegex.firstMatch(in: text, range: range) != nil
  }

  /// "Ähm, korrigiere" is the same command as "korrigiere". One leading filler only, and only
  /// when it is its own word — "ähmlich" must stay intact.
  private static func strippingLeadingFiller(_ text: String) -> String {
    let fillers = ["ähm", "äh", "hm"]
    for filler in fillers {
      guard text.hasPrefix(filler) else { continue }
      var rest = text.dropFirst(filler.count)
      if rest.first == "," {
        rest = rest.dropFirst()
      } else if let first = rest.first, !first.isWhitespace {
        continue
      }
      return rest.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return text
  }

  /// The whole instruction, after normalization, must be one of these and nothing more.
  /// Optional words sit inside the group so "kürze" matches and "kürze das" does too, without
  /// a trailing space being required.
  private static let bareEditCommandRegex: NSRegularExpression = {
    let pattern =
      "^(?:korrigiere|korrigier das|korrigieren|formuliere(?: das)? (?:neu|um)|schreib(?: das)? um|umschreiben|kürzer|kürze(?: das)?|mach (?:es|das) kürzer|verbessere(?: das)?|correct(?: this| that)?|fix (?:this|that|it)|rephrase(?: this| that)?|shorten(?: this| that)?|make (?:it|this) shorter|proofread(?: this)?)$"
    return try! NSRegularExpression(pattern: pattern)
  }()
}

/// The selection captured for one Dictate Prompt recording.
///
/// A reference, created synchronously when the shortcut is pressed and stored on the recording
/// before capture starts. The copied text arrives asynchronously (the synthetic ⌘C is polled for up
/// to `pollDeadline`), so the job awaits `value()` instead of reading the pasteboard itself. That
/// removes the race a fire-and-forget copy accepts: a recording shorter than the copy no
/// longer loses its selection, it just waits the remaining few hundred milliseconds.
/// Thread-safe rather than main-actor-isolated: it is created from the (nonisolated) shortcut
/// handlers and awaited from the job.
final class DictatePromptSelectionCapture: @unchecked Sendable {
  /// Same budget as the Glossary copy.
  static let pollDeadline: TimeInterval = 0.5
  /// How long to keep watching the pasteboard after ⌘C once the poll has already given up.
  /// Logging only: a copy that arrives in this window is still a compose turn.
  static let lateCopyWatch: TimeInterval = 2.0
  static let pollInterval: Duration = .milliseconds(15)

  /// True when a macOS Service supplied this selection. That text is the selection itself, so
  /// Dictate Prompt must not switch to screenshot-selection mode and ignore it.
  let isFromService: Bool

  /// True when a WhisperShortcut window was frontmost at shortcut press. The synthetic ⌘C
  /// then lands in our window and cannot copy another app's selection.
  let ownAppWasFrontmost: Bool

  private let lock = NSLock()
  private var isResolved = false
  private var text: String?
  private var waiters: [CheckedContinuation<String?, Never>] = []

  /// Focused-field snapshot taken at shortcut press. Independent of the selection slot.
  private var fieldResolved = false
  private var field: FocusedFieldSnapshot?
  /// False when the field was a password field, secure input, or a password manager, and when
  /// the read had not finished before the waiter's timeout.
  private var fieldAllowsWindowImage = true
  private var fieldWaiters: [(id: UUID, continuation: CheckedContinuation<FieldSlot, Never>)] = []

  private struct FieldSlot {
    let snapshot: FocusedFieldSnapshot?
    let allowsWindowImage: Bool
  }

  init(isFromService: Bool = false, ownAppWasFrontmost: Bool = false) {
    self.isFromService = isFromService
    self.ownAppWasFrontmost = ownAppWasFrontmost
  }

  /// Already decided at creation (the App Store clipboard path).
  static func resolved(_ text: String?) -> DictatePromptSelectionCapture {
    let capture = DictatePromptSelectionCapture()
    capture.resolve(text)
    capture.resolveField(nil)
    return capture
  }

  /// Selected text a macOS Service handed over. Resolved immediately: there is no pasteboard poll.
  static func fromService(_ text: String) -> DictatePromptSelectionCapture {
    let capture = DictatePromptSelectionCapture(isFromService: true)
    capture.resolve(text)
    capture.resolveField(nil)
    return capture
  }

  /// First call wins; later calls are ignored so a late poll cannot overwrite the decision.
  func resolve(_ text: String?) {
    let normalized = DictatePromptSelectionDecision.selectionText(from: text)
    lock.lock()
    guard !isResolved else {
      lock.unlock()
      return
    }
    isResolved = true
    self.text = normalized
    let pending = waiters
    waiters = []
    lock.unlock()
    for waiter in pending { waiter.resume(returning: normalized) }
  }

  /// First call wins. `allowsWindowImage` is false for a password field or password manager, so a
  /// missing snapshot there is not a reason to attach a window image.
  func resolveField(_ field: FocusedFieldSnapshot?, allowsWindowImage: Bool = true) {
    lock.lock()
    guard !fieldResolved else {
      lock.unlock()
      return
    }
    fieldResolved = true
    self.field = field
    self.fieldAllowsWindowImage = allowsWindowImage
    let pending = fieldWaiters
    fieldWaiters = []
    lock.unlock()
    let slot = FieldSlot(snapshot: field, allowsWindowImage: allowsWindowImage)
    for waiter in pending {
      waiter.continuation.resume(returning: slot)
    }
  }

  /// The field snapshot, or nil when nothing was readable. Nil if the slot is still unresolved
  /// when `timeout` elapses — it does not hang.
  func fieldValue(timeout: Duration = .milliseconds(400)) async -> FocusedFieldSnapshot? {
    await fieldSlot(timeout: timeout).snapshot
  }

  /// Whether a missing field may fall back to a front-window image. Unresolved after `timeout`
  /// counts as not allowed: an unfinished read might have been a password field.
  func fieldAllowsWindowImage(timeout: Duration = .milliseconds(400)) async -> Bool {
    await fieldSlot(timeout: timeout).allowsWindowImage
  }

  private func fieldSlot(timeout: Duration) async -> FieldSlot {
    let id = UUID()
    return await withCheckedContinuation { continuation in
      lock.lock()
      if fieldResolved {
        let slot = FieldSlot(snapshot: field, allowsWindowImage: fieldAllowsWindowImage)
        lock.unlock()
        continuation.resume(returning: slot)
        return
      }
      fieldWaiters.append((id, continuation))
      lock.unlock()
      Task {
        try? await Task.sleep(for: timeout)
        self.resumeFieldIfPending(id)
      }
    }
  }

  /// Resumes a waiter that is still pending with no field and no window image. A resolve that
  /// already ran removed the waiter, so this does not resume twice. Privacy first: an unfinished
  /// read might have been a password field.
  private func resumeFieldIfPending(_ id: UUID) {
    lock.lock()
    guard let index = fieldWaiters.firstIndex(where: { $0.id == id }) else {
      lock.unlock()
      return
    }
    let waiter = fieldWaiters.remove(at: index)
    lock.unlock()
    waiter.continuation.resume(returning: FieldSlot(snapshot: nil, allowsWindowImage: false))
  }

  /// Suspends until the focused-field read has finished (or `timeout`, so it never hangs).
  func waitForFieldRead(timeout: Duration = .milliseconds(400)) async {
    _ = await fieldSlot(timeout: timeout)
  }

  /// The selected text, or nil for "nothing selected — compose". Suspends only while the copy poll
  /// is still running, which always ends within `pollDeadline`.
  func value() async -> String? {
    await withCheckedContinuation { continuation in
      lock.lock()
      if isResolved {
        let text = self.text
        lock.unlock()
        continuation.resume(returning: text)
      } else {
        waiters.append(continuation)
        lock.unlock()
      }
    }
  }
}

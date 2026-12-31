import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Text already in the focused field when Dictate Prompt's shortcut was pressed.
///
/// Read once, off the main thread, with the same 150 ms Accessibility timeout as
/// `FocusedTextContext`. The text is context for the model and is never logged.
struct FocusedFieldSnapshot: Equatable, Sendable {
  let appName: String?
  /// At most 3000 characters, cut at the start (the end, nearest the caret, is kept).
  let textBeforeCaret: String
  /// At most 1000 characters, cut at the end (the start, nearest the caret, is kept).
  let textAfterCaret: String
  /// Text after the END of the selection, clipped to `afterLimit`. Nil when the Accessibility
  /// range is unreadable, has length 0, or its end is out of range / inside a surrogate pair.
  let textAfterSelection: String?

  init(
    appName: String?, textBeforeCaret: String, textAfterCaret: String,
    textAfterSelection: String? = nil
  ) {
    self.appName = appName
    self.textBeforeCaret = textBeforeCaret
    self.textAfterCaret = textAfterCaret
    self.textAfterSelection = textAfterSelection
  }

  var totalCount: Int { textBeforeCaret.count + textAfterCaret.count }

  /// Characters of surrounding field text for this turn. Compose: `totalCount`. Edit: before
  /// the caret plus after the selection, or nil when the selection end is unknown.
  func contextCount(isComposeTurn: Bool) -> Int? {
    if isComposeTurn { return totalCount }
    guard let textAfterSelection else { return nil }
    return textBeforeCaret.count + textAfterSelection.count
  }

  static let beforeLimit = 3000
  static let afterLimit = 1000

  /// Password managers. Their window is not a fallback image either.
  static let excludedBundleIDs: Set<String> = [
    "com.1password.1password",
    "com.agilebits.onepassword7",
    "com.bitwarden.desktop",
    "com.apple.keychainaccess",
    "com.apple.Passwords",
    "org.keepassxc.keepassxc",
    "com.dashlane.Dashlane",
    "me.proton.pass.electron",
    "com.markmcguill.strongbox.mac",
    "in.sinew.Enpass-Desktop",
    "com.hicknhacksoftware.MacPass",
  ]

  static func isExcluded(bundleID: String?) -> Bool {
    guard let bundleID else { return false }
    return excludedBundleIDs.contains(bundleID)
  }

  /// The frontmost app is a password manager. `SpeechService` has no AppKit import, so the
  /// bundle-id read stays here.
  static var frontmostIsExcluded: Bool {
    isExcluded(bundleID: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
  }

  /// Keeps the `beforeLimit` characters nearest the caret and the `afterLimit` characters
  /// nearest the caret.
  static func clip(before: String, after: String) -> (before: String, after: String) {
    let clippedBefore = before.count > beforeLimit ? String(before.suffix(beforeLimit)) : before
    let clippedAfter = after.count > afterLimit ? String(after.prefix(afterLimit)) : after
    return (clippedBefore, clippedAfter)
  }

  /// Splits `text` at a UTF-16 caret. No location, an out-of-range location, or a location that
  /// falls inside a surrogate pair: the whole text counts as before the caret.
  static func splitAtCaret(text: String, utf16Location: Int?) -> (before: String, after: String) {
    guard let utf16Location, utf16Location >= 0 else { return (text, "") }
    let units = text.utf16
    guard utf16Location <= units.count else { return (text, "") }
    let unitIndex = units.index(units.startIndex, offsetBy: utf16Location)
    guard let index = unitIndex.samePosition(in: text) else { return (text, "") }
    return (String(text[..<index]), String(text[index...]))
  }

  /// Text after the end of a UTF-16 selection. Nil when the range is unreadable, has length 0,
  /// a negative location, or its end is out of range or inside a surrogate pair.
  static func textAfterSelectionEnd(
    text: String, utf16Location: Int?, utf16Length: Int?
  ) -> String? {
    guard let utf16Location, let utf16Length, utf16Location >= 0, utf16Length > 0 else { return nil }
    let units = text.utf16
    guard utf16Location <= units.count, utf16Length <= units.count - utf16Location else { return nil }
    let end = utf16Location + utf16Length
    let unitIndex = units.index(units.startIndex, offsetBy: end)
    guard let index = unitIndex.samePosition(in: text) else { return nil }
    return String(text[index...])
  }

  /// The focused field, or nil when it cannot be read. Never throws. Safe off the main thread.
  static func read() -> FocusedFieldSnapshot? {
    readResult().snapshot
  }

  /// Same read as `read()`, plus why it failed and whether a window image is still allowed.
  /// A password field or password manager is not an image fallback.
  ///
  /// `frontmostPID`: the app that was in front when the shortcut was pressed, captured on the main
  /// actor before any of our UI showed. The read asks that app for its focused element rather than
  /// the system-wide one, so our own card taking key status cannot change the answer. Nil falls
  /// back to the app in front right now.
  static func readResult(frontmostPID: pid_t? = nil) -> ReadResult {
    let frontmost = frontmostPID.flatMap { NSRunningApplication(processIdentifier: $0) }
      ?? NSWorkspace.shared.frontmostApplication
    let bundleID = frontmost?.bundleIdentifier
    if let bundleID, let ownBundleID = Bundle.main.bundleIdentifier, bundleID == ownBundleID {
      return ReadResult(snapshot: nil, bundleID: bundleID, reason: "own app", allowsWindowImage: true)
    }
    if isExcluded(bundleID: bundleID) {
      return ReadResult(snapshot: nil, bundleID: bundleID, reason: "password manager", allowsWindowImage: false)
    }
    if IsSecureEventInputEnabled() {
      return ReadResult(snapshot: nil, bundleID: bundleID, reason: "secure input", allowsWindowImage: false)
    }

    let root: AXUIElement
    if let pid = frontmost?.processIdentifier {
      root = AXUIElementCreateApplication(pid)
    } else {
      root = AXUIElementCreateSystemWide()
    }
    AXUIElementSetMessagingTimeout(root, 0.15)
    guard let element = focusedElement(from: root) else {
      return ReadResult(snapshot: nil, bundleID: bundleID, reason: "no focused element", allowsWindowImage: true)
    }
    // Our own panel answered: whatever the user had focused is unknown, so a window image is not
    // allowed (it could be a password field).
    var elementPID: pid_t = 0
    if AXUIElementGetPid(element, &elementPID) == .success, elementPID == getpid() {
      return ReadResult(snapshot: nil, bundleID: bundleID, reason: "own process answered", allowsWindowImage: false)
    }
    AXUIElementSetMessagingTimeout(element, 0.15)
    if copyAttribute(element, kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole as String {
      return ReadResult(snapshot: nil, bundleID: bundleID, reason: "secure field", allowsWindowImage: false)
    }
    guard let value = copyAttribute(element, kAXValueAttribute), let text = value as? String else {
      return ReadResult(snapshot: nil, bundleID: bundleID, reason: "value not text", allowsWindowImage: true)
    }

    let range = selectedTextRange(of: element)
    let caret: Int? = {
      guard let range, range.location >= 0 else { return nil }
      return range.location
    }()
    let split = splitAtCaret(text: text, utf16Location: caret)
    let clipped = clip(before: split.before, after: split.after)
    let afterSelection: String? = {
      guard let raw = textAfterSelectionEnd(
        text: text, utf16Location: range?.location, utf16Length: range?.length)
      else { return nil }
      return raw.count > afterLimit ? String(raw.prefix(afterLimit)) : raw
    }()
    return ReadResult(
      snapshot: FocusedFieldSnapshot(
        appName: frontmost?.localizedName,
        textBeforeCaret: clipped.before,
        textAfterCaret: clipped.after,
        textAfterSelection: afterSelection),
      bundleID: bundleID,
      reason: "field",
      allowsWindowImage: true)
  }

  struct ReadResult: Sendable {
    let snapshot: FocusedFieldSnapshot?
    let bundleID: String?
    let reason: String
    /// False for a password field, secure input, or a password manager. Those are not an image fallback.
    let allowsWindowImage: Bool
  }

  private static func focusedElement(from systemWide: AXUIElement) -> AXUIElement? {
    guard let value = copyAttribute(systemWide, kAXFocusedUIElementAttribute) else { return nil }
    guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
    // The type id was just checked.
    // swiftlint:disable:next force_cast
    return (value as! AXUIElement)
  }

  private static func selectedTextRange(of element: AXUIElement) -> CFRange? {
    guard let value = copyAttribute(element, kAXSelectedTextRangeAttribute) else { return nil }
    guard CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
    // The type id was just checked.
    // swiftlint:disable:next force_cast
    let axValue = value as! AXValue
    guard AXValueGetType(axValue) == .cfRange else { return nil }
    var range = CFRange()
    guard AXValueGetValue(axValue, .cfRange, &range) else { return nil }
    return range
  }

  private static func copyAttribute(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
    var raw: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &raw) == .success else { return nil }
    return raw
  }
}

/// Whether a Dictate Prompt turn still needs a picture of the front window, and the
/// text block that replaces that picture when the field already has text.
enum PromptScreenContextDecision {
  static let minimumFieldChars = 200

  /// True when the turn is not a template, the setting is on, the model accepts images, and
  /// the field is missing or shorter than `minimumFieldChars`. The field counts as missing
  /// when `contextCount` is nil.
  static func wantsWindowImage(
    isComposeTurn: Bool,
    field: FocusedFieldSnapshot?,
    settingEnabled: Bool,
    modelAcceptsImages: Bool,
    isTemplate: Bool
  ) -> Bool {
    guard !isTemplate, settingEnabled, modelAcceptsImages else { return false }
    if let field, let count = field.contextCount(isComposeTurn: isComposeTurn),
      count >= minimumFieldChars
    {
      return false
    }
    return true
  }

  /// The field as the payload may see it: nil unless the user opted in to sending field text.
  static func effectiveField(_ field: FocusedFieldSnapshot?, fieldTextEnabled: Bool) -> FocusedFieldSnapshot? {
    fieldTextEnabled ? field : nil
  }

  /// Context block for a turn whose field has text. Nil on a template turn (a template
  /// writes a fixed format from what was spoken; the field must not leak into it), with no
  /// field, or when the field is empty. On an edit turn, also nil when the selection end is
  /// unknown or the surrounding count is 0.
  /// Also nil when the user has not opted in to sending field text (`fieldTextEnabled`).
  static func fieldBlock(
    _ field: FocusedFieldSnapshot?, isComposeTurn: Bool, isTemplate: Bool, fieldTextEnabled: Bool
  ) -> String? {
    guard fieldTextEnabled, !isTemplate, let field else { return nil }
    let trimmed = field.appName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let app = trimmed.isEmpty ? "unknown" : trimmed
    if isComposeTurn {
      guard field.totalCount > 0 else { return nil }
      return "TEXT FIELD THE RESULT WILL BE INSERTED INTO (app: \(app)). Context only: match its language, tone and names, and continue or answer it. Do not repeat it. [CURSOR] marks where the result goes:\n\(field.textBeforeCaret)[CURSOR]\(field.textAfterCaret)"
    }
    guard let after = field.textAfterSelection, let count = field.contextCount(isComposeTurn: false),
      count > 0
    else { return nil }
    return "TEXT AROUND THE SELECTION (app: \(app)). Context only. The text to edit is the SELECTED TEXT below; it sits at [SELECTED TEXT]. Use the surrounding text only when the voice instruction refers to it (\"like the bullet above\") and to match its format, names and terms. Never edit it, never return it and never add facts from it that the instruction does not ask for:\n\(field.textBeforeCaret)[SELECTED TEXT]\(after)"
  }
}

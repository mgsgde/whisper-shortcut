import Testing
@testable import WhisperShortcut_AppStore

@Suite("Focused field context")
struct FocusedFieldSnapshotTests {

  @Test("Clip keeps the text nearest the caret")
  func clipCutsAwayFromCaret() {
    let before = "START" + String(repeating: "x", count: FocusedFieldSnapshot.beforeLimit)
    let after = String(repeating: "y", count: FocusedFieldSnapshot.afterLimit) + "END"
    let clipped = FocusedFieldSnapshot.clip(before: before, after: after)
    #expect(clipped.before == String(repeating: "x", count: FocusedFieldSnapshot.beforeLimit))
    #expect(clipped.after == String(repeating: "y", count: FocusedFieldSnapshot.afterLimit))
    let short = FocusedFieldSnapshot.clip(before: "hi", after: "there")
    #expect(short.before == "hi")
    #expect(short.after == "there")
  }

  @Test("UTF-16 caret split stays on character boundaries")
  func caretSplit() {
    let middle = FocusedFieldSnapshot.splitAtCaret(text: "abcdef", utf16Location: 3)
    #expect(middle.before == "abc")
    #expect(middle.after == "def")

    let missing = FocusedFieldSnapshot.splitAtCaret(text: "abcdef", utf16Location: nil)
    #expect(missing.before == "abcdef")
    #expect(missing.after == "")

    let pastEnd = FocusedFieldSnapshot.splitAtCaret(text: "abcdef", utf16Location: 99)
    #expect(pastEnd.before == "abcdef")
    #expect(pastEnd.after == "")

    let negative = FocusedFieldSnapshot.splitAtCaret(text: "abcdef", utf16Location: -1)
    #expect(negative.before == "abcdef")
    #expect(negative.after == "")

    let emoji = "a😀b"
    let afterA = FocusedFieldSnapshot.splitAtCaret(text: emoji, utf16Location: 1)
    #expect(afterA.before == "a")
    #expect(afterA.after == "😀b")
    let afterEmoji = FocusedFieldSnapshot.splitAtCaret(text: emoji, utf16Location: 3)
    #expect(afterEmoji.before == "a😀")
    #expect(afterEmoji.after == "b")
    let midSurrogate = FocusedFieldSnapshot.splitAtCaret(text: emoji, utf16Location: 2)
    #expect(midSurrogate.before == emoji)
    #expect(midSurrogate.after == "")
  }

  @Test("Selection split returns text after the selection end")
  func selectionSplit() {
    #expect(FocusedFieldSnapshot.textAfterSelectionEnd(text: "abcdef", utf16Location: 2, utf16Length: 2) == "ef")
    #expect(FocusedFieldSnapshot.textAfterSelectionEnd(text: "abcdef", utf16Location: nil, utf16Length: 2) == nil)
    #expect(FocusedFieldSnapshot.textAfterSelectionEnd(text: "abcdef", utf16Location: 2, utf16Length: nil) == nil)
    #expect(FocusedFieldSnapshot.textAfterSelectionEnd(text: "abcdef", utf16Location: 2, utf16Length: 0) == nil)
    #expect(FocusedFieldSnapshot.textAfterSelectionEnd(text: "abcdef", utf16Location: 2, utf16Length: 99) == nil)
    #expect(FocusedFieldSnapshot.textAfterSelectionEnd(text: "abcdef", utf16Location: -1, utf16Length: 2) == nil)
    #expect(FocusedFieldSnapshot.textAfterSelectionEnd(text: "abcdef", utf16Location: Int.max, utf16Length: 5) == nil)
    #expect(FocusedFieldSnapshot.textAfterSelectionEnd(text: "abcdef", utf16Location: 1, utf16Length: Int.max) == nil)

    let emoji = "a😀b"
    #expect(FocusedFieldSnapshot.textAfterSelectionEnd(text: emoji, utf16Location: 1, utf16Length: 2) == "b")
    #expect(FocusedFieldSnapshot.textAfterSelectionEnd(text: emoji, utf16Location: 0, utf16Length: 1) == "😀b")
    #expect(FocusedFieldSnapshot.textAfterSelectionEnd(text: emoji, utf16Location: 1, utf16Length: 1) == nil)
  }

  @Test("Password-manager bundle ids are excluded")
  func excludedBundles() {
    for bundleID in FocusedFieldSnapshot.excludedBundleIDs {
      #expect(FocusedFieldSnapshot.isExcluded(bundleID: bundleID))
    }
    let alsoExcluded = [
      "com.dashlane.Dashlane",
      "me.proton.pass.electron",
      "com.markmcguill.strongbox.mac",
      "in.sinew.Enpass-Desktop",
      "com.hicknhacksoftware.MacPass",
    ]
    for bundleID in alsoExcluded {
      #expect(FocusedFieldSnapshot.excludedBundleIDs.contains(bundleID))
    }
    #expect(!FocusedFieldSnapshot.isExcluded(bundleID: "com.apple.Notes"))
    #expect(!FocusedFieldSnapshot.isExcluded(bundleID: nil))
  }

  @Test("A window image is only the fallback for a short or missing field")
  func windowImageBoundaries() {
    #expect(PromptScreenContextDecision.wantsWindowImage(
      isComposeTurn: true, field: nil, settingEnabled: true, modelAcceptsImages: true, isTemplate: false))
    #expect(PromptScreenContextDecision.wantsWindowImage(
      isComposeTurn: true, field: field(199), settingEnabled: true, modelAcceptsImages: true, isTemplate: false))
    #expect(!PromptScreenContextDecision.wantsWindowImage(
      isComposeTurn: true, field: field(200), settingEnabled: true, modelAcceptsImages: true, isTemplate: false))
    #expect(!PromptScreenContextDecision.wantsWindowImage(
      isComposeTurn: true, field: nil, settingEnabled: true, modelAcceptsImages: true, isTemplate: true))
    #expect(PromptScreenContextDecision.wantsWindowImage(
      isComposeTurn: false, field: nil, settingEnabled: true, modelAcceptsImages: true, isTemplate: false))
    #expect(!PromptScreenContextDecision.wantsWindowImage(
      isComposeTurn: true, field: nil, settingEnabled: false, modelAcceptsImages: true, isTemplate: false))
    #expect(!PromptScreenContextDecision.wantsWindowImage(
      isComposeTurn: true, field: nil, settingEnabled: true, modelAcceptsImages: false, isTemplate: false))
  }

  @Test("An edit turn uses context around the selection for the window-image decision")
  func editTurnWindowImageBoundaries() {
    #expect(PromptScreenContextDecision.wantsWindowImage(
      isComposeTurn: false, field: editField(before: 99, afterSelection: 100),
      settingEnabled: true, modelAcceptsImages: true, isTemplate: false))
    #expect(!PromptScreenContextDecision.wantsWindowImage(
      isComposeTurn: false, field: editField(before: 100, afterSelection: 100),
      settingEnabled: true, modelAcceptsImages: true, isTemplate: false))
    #expect(editField(before: 99, afterSelection: 100).contextCount(isComposeTurn: false) == 199)
    #expect(editField(before: 100, afterSelection: 100).contextCount(isComposeTurn: false) == 200)
  }

  @Test("An unknown selection range counts as a missing field")
  func unknownSelectionRange() {
    let unknown = FocusedFieldSnapshot(
      appName: "Notes", textBeforeCaret: String(repeating: "a", count: 300),
      textAfterCaret: "selected-and-after", textAfterSelection: nil)
    #expect(unknown.contextCount(isComposeTurn: false) == nil)
    #expect(unknown.contextCount(isComposeTurn: true) == unknown.totalCount)
    #expect(PromptScreenContextDecision.wantsWindowImage(
      isComposeTurn: false, field: unknown, settingEnabled: true, modelAcceptsImages: true, isTemplate: false))
    #expect(PromptScreenContextDecision.fieldBlock(
      unknown, isComposeTurn: false, isTemplate: false, fieldTextEnabled: true) == nil)
  }

  @Test("The field block is compose-only and marks the caret")
  func fieldBlockText() {
    let notes = FocusedFieldSnapshot(appName: "Notes", textBeforeCaret: "Hello ", textAfterCaret: "world")
    #expect(PromptScreenContextDecision.fieldBlock(notes, isComposeTurn: true, isTemplate: false, fieldTextEnabled: true) ==
      "TEXT FIELD THE RESULT WILL BE INSERTED INTO (app: Notes). Context only: match its language, tone and names, and continue or answer it. Do not repeat it. [CURSOR] marks where the result goes:\nHello [CURSOR]world")
    let unnamed = FocusedFieldSnapshot(appName: nil, textBeforeCaret: "Hi", textAfterCaret: "")
    #expect(PromptScreenContextDecision.fieldBlock(unnamed, isComposeTurn: true, isTemplate: false, fieldTextEnabled: true)?.contains("(app: unknown)") == true)
    #expect(PromptScreenContextDecision.fieldBlock(notes, isComposeTurn: false, isTemplate: false, fieldTextEnabled: true) == nil)
    #expect(PromptScreenContextDecision.fieldBlock(nil, isComposeTurn: true, isTemplate: false, fieldTextEnabled: true) == nil)
    let empty = FocusedFieldSnapshot(appName: "Notes", textBeforeCaret: "", textAfterCaret: "")
    #expect(PromptScreenContextDecision.fieldBlock(empty, isComposeTurn: true, isTemplate: false, fieldTextEnabled: true) == nil)
  }

  @Test("The compose field block stays unchanged")
  func composeBlockUnchanged() {
    let notes = FocusedFieldSnapshot(
      appName: "Notes", textBeforeCaret: "Hello ", textAfterCaret: "world", textAfterSelection: "IGNORED")
    #expect(PromptScreenContextDecision.fieldBlock(notes, isComposeTurn: true, isTemplate: false, fieldTextEnabled: true) ==
      "TEXT FIELD THE RESULT WILL BE INSERTED INTO (app: Notes). Context only: match its language, tone and names, and continue or answer it. Do not repeat it. [CURSOR] marks where the result goes:\nHello [CURSOR]world")
  }

  @Test("The edit field block marks the selection")
  func editBlockText() {
    let notes = FocusedFieldSnapshot(
      appName: "Notes", textBeforeCaret: "Hello ", textAfterCaret: "SEL world", textAfterSelection: " world")
    #expect(PromptScreenContextDecision.fieldBlock(notes, isComposeTurn: false, isTemplate: false, fieldTextEnabled: true) ==
      "TEXT AROUND THE SELECTION (app: Notes). Context only. The text to edit is the SELECTED TEXT below; it sits at [SELECTED TEXT]. Use the surrounding text only when the voice instruction refers to it (\"like the bullet above\") and to match its format, names and terms. Never edit it, never return it and never add facts from it that the instruction does not ask for:\nHello [SELECTED TEXT] world")
    let emptyAround = FocusedFieldSnapshot(
      appName: "Notes", textBeforeCaret: "", textAfterCaret: "SEL", textAfterSelection: "")
    #expect(PromptScreenContextDecision.fieldBlock(
      emptyAround, isComposeTurn: false, isTemplate: false, fieldTextEnabled: true) == nil)
  }

  @Test("A template turn with a long field gets no field block")
  func fieldBlockTemplate() {
    #expect(PromptScreenContextDecision.fieldBlock(field(500), isComposeTurn: true, isTemplate: true, fieldTextEnabled: true) == nil)
    #expect(PromptScreenContextDecision.fieldBlock(
      editField(before: 250, afterSelection: 250), isComposeTurn: false, isTemplate: true, fieldTextEnabled: true) == nil)
    #expect(!PromptScreenContextDecision.wantsWindowImage(
      isComposeTurn: false, field: nil, settingEnabled: true, modelAcceptsImages: true, isTemplate: true))
  }

  @Test("Field text is opt-in")
  func fieldTextOptIn() {
    let f = field(500)
    #expect(PromptScreenContextDecision.fieldBlock(f, isComposeTurn: true, isTemplate: false, fieldTextEnabled: false) == nil)
    let on = PromptScreenContextDecision.fieldBlock(f, isComposeTurn: true, isTemplate: false, fieldTextEnabled: true)
    #expect(on?.contains(f.textBeforeCaret) == true)
    #expect(on?.contains("[CURSOR]") == true)
    #expect(PromptScreenContextDecision.effectiveField(f, fieldTextEnabled: false) == nil)
    #expect(PromptScreenContextDecision.effectiveField(f, fieldTextEnabled: true)?.totalCount == f.totalCount)
  }

  @Test("With field text off, a long field does not suppress the window image")
  func longFieldIgnoredForImage() {
    let long = PromptScreenContextDecision.effectiveField(field(300), fieldTextEnabled: false)
    #expect(PromptScreenContextDecision.wantsWindowImage(
      isComposeTurn: true, field: long, settingEnabled: true, modelAcceptsImages: true, isTemplate: false))
    #expect(!PromptScreenContextDecision.wantsWindowImage(
      isComposeTurn: true, field: long, settingEnabled: false, modelAcceptsImages: true, isTemplate: false))
  }

  @Test("Screen context settings default to off")
  func screenContextDefaultsOff() {
    #expect(SettingsDefaults.promptSendsFocusedFieldText == false)
    #expect(SettingsDefaults.screenshotInPromptMode == false)
  }

  @Test("Screenshot labels stay exact for compose, edit and screenshot-selection")
  func screenshotLabels() {
    #expect(SpeechService.promptScreenshotLabel(screenshotSelectionMode: true, isComposeTurn: false) ==
      "Screenshot of the current screen. The text to edit is the currently selected/highlighted region:")
    #expect(SpeechService.promptScreenshotLabel(screenshotSelectionMode: true, isComposeTurn: true) ==
      "Screenshot of the current screen. The text to edit is the currently selected/highlighted region:")
    #expect(SpeechService.promptScreenshotLabel(screenshotSelectionMode: false, isComposeTurn: true) ==
      "Front window of the app the user is writing in (context only, do not describe it):")
    #expect(SpeechService.promptScreenshotLabel(screenshotSelectionMode: false, isComposeTurn: false) ==
      "Front window of the app the user is writing in. Context only. The text to edit is the SELECTED TEXT below. Use the window only when the voice instruction refers to it (\"like the bullet above\") and to match its format, names and terms. Never describe it, never return other text from it and never add facts from it that the instruction does not ask for:")
  }

  private func field(_ count: Int) -> FocusedFieldSnapshot {
    FocusedFieldSnapshot(appName: "Notes", textBeforeCaret: String(repeating: "a", count: count), textAfterCaret: "")
  }

  private func editField(before: Int, afterSelection: Int) -> FocusedFieldSnapshot {
    FocusedFieldSnapshot(
      appName: "Notes",
      textBeforeCaret: String(repeating: "a", count: before),
      textAfterCaret: "SEL" + String(repeating: "b", count: afterSelection),
      textAfterSelection: String(repeating: "b", count: afterSelection))
  }
}

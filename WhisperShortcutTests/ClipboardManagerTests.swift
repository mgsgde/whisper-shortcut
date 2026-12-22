import Testing
import AppKit
@testable import WhisperShortcut_AppStore

@Suite("Clipboard restore")
struct ClipboardManagerTests {

  @Test("Restore puts the captured snapshot back when nothing else wrote")
  func restoreWhenUnchanged() {
    let pasteboard = NSPasteboard.withUniqueName()
    let manager = ClipboardManager(pasteboard: pasteboard)
    pasteboard.clearContents()
    pasteboard.setString("original", forType: .string)

    manager.captureRestorePointIfNeeded()
    manager.copyToClipboard(text: "dictated")
    #expect(manager.getClipboardText() == "dictated")
    #expect(manager.restorePendingSnapshot())
    #expect(manager.getClipboardText() == "original")
  }

  @Test("Restore is skipped when the pasteboard changed after the write")
  func skipRestoreWhenChanged() {
    let pasteboard = NSPasteboard.withUniqueName()
    let manager = ClipboardManager(pasteboard: pasteboard)
    pasteboard.clearContents()
    pasteboard.setString("original", forType: .string)

    manager.captureRestorePointIfNeeded()
    manager.copyToClipboard(text: "dictated")
    pasteboard.clearContents()
    pasteboard.setString("user copied this", forType: .string)
    #expect(!manager.restorePendingSnapshot())
    #expect(manager.getClipboardText() == "user copied this")
  }

  @Test("Restore after another app's copy (Read Aloud selection) puts the snapshot back")
  func restoreAfterForeignWrite() {
    let pasteboard = NSPasteboard.withUniqueName()
    let manager = ClipboardManager(pasteboard: pasteboard)
    pasteboard.clearContents()
    pasteboard.setString("original", forType: .string)

    manager.captureRestorePointIfNeeded()
    pasteboard.clearContents()  // the synthetic ⌘C, written by the frontmost app
    pasteboard.setString("selected text", forType: .string)
    #expect(manager.getClipboardText() == "selected text")
    #expect(manager.restorePendingSnapshot(afterForeignWriteAt: pasteboard.changeCount))
    #expect(manager.getClipboardText() == "original")
  }

  @Test("Foreign-write restore is skipped when something wrote after the selection was read")
  func skipForeignRestoreWhenChanged() {
    let pasteboard = NSPasteboard.withUniqueName()
    let manager = ClipboardManager(pasteboard: pasteboard)
    pasteboard.clearContents()
    pasteboard.setString("original", forType: .string)

    manager.captureRestorePointIfNeeded()
    pasteboard.clearContents()
    pasteboard.setString("selected text", forType: .string)
    let consumed = pasteboard.changeCount
    pasteboard.clearContents()
    pasteboard.setString("user copied this", forType: .string)
    #expect(!manager.restorePendingSnapshot(afterForeignWriteAt: consumed))
    #expect(manager.getClipboardText() == "user copied this")
  }

  @Test("Restore is dropped when the user copied between the selection copy and the result")
  func skipRestoreWhenUserCopiedDuringProcessing() {
    let pasteboard = NSPasteboard.withUniqueName()
    let manager = ClipboardManager(pasteboard: pasteboard)
    pasteboard.clearContents()
    pasteboard.setString("original", forType: .string)

    manager.captureRestorePointIfNeeded()
    pasteboard.clearContents()  // the synthetic ⌘C
    pasteboard.setString("selected text", forType: .string)
    manager.noteSelectionCopy(atChangeCount: pasteboard.changeCount)
    pasteboard.clearContents()  // the user copies while the model runs
    pasteboard.setString("user copied this", forType: .string)

    manager.copyToClipboard(text: "result")
    #expect(!manager.restorePendingSnapshot())
    #expect(manager.getClipboardText() == "result")
  }

  @Test("Restore still happens when nothing was copied after the selection copy")
  func restoreWhenNoCopyDuringProcessing() {
    let pasteboard = NSPasteboard.withUniqueName()
    let manager = ClipboardManager(pasteboard: pasteboard)
    pasteboard.clearContents()
    pasteboard.setString("original", forType: .string)

    manager.captureRestorePointIfNeeded()
    pasteboard.clearContents()
    pasteboard.setString("selected text", forType: .string)
    manager.noteSelectionCopy(atChangeCount: pasteboard.changeCount)

    manager.copyToClipboard(text: "result")
    #expect(manager.restorePendingSnapshot())
    #expect(manager.getClipboardText() == "original")
  }

  @Test("A selection-copy baseline from a dropped job does not leak into the next one")
  func baselineClearedWithRestorePoint() {
    let pasteboard = NSPasteboard.withUniqueName()
    let manager = ClipboardManager(pasteboard: pasteboard)
    pasteboard.clearContents()
    pasteboard.setString("original", forType: .string)

    manager.captureRestorePointIfNeeded()
    manager.noteSelectionCopy(atChangeCount: pasteboard.changeCount)
    manager.discardRestorePoint()
    pasteboard.clearContents()
    pasteboard.setString("user copied this", forType: .string)

    manager.captureRestorePointIfNeeded()
    manager.copyToClipboard(text: "result")
    #expect(manager.restorePendingSnapshot())
    #expect(manager.getClipboardText() == "user copied this")
  }

  @Test("A pending restore point is kept for the next paste while our write is still there")
  func pendingPointKeptWhileUnchanged() {
    let pasteboard = NSPasteboard.withUniqueName()
    let manager = ClipboardManager(pasteboard: pasteboard)
    pasteboard.clearContents()
    pasteboard.setString("original", forType: .string)
    manager.captureRestorePointIfNeeded()
    manager.copyToClipboard(text: "dictated")

    manager.discardRestorePointIfPasteboardChanged()
    #expect(!manager.captureRestorePointIfNeeded())
    manager.copyToClipboard(text: "pasted again")
    #expect(manager.restorePendingSnapshot())
    #expect(manager.getClipboardText() == "original")
  }

  @Test("A pending restore point is dropped when the user copied since our write")
  func pendingPointDroppedAfterUserCopy() {
    let pasteboard = NSPasteboard.withUniqueName()
    let manager = ClipboardManager(pasteboard: pasteboard)
    pasteboard.clearContents()
    pasteboard.setString("original", forType: .string)
    manager.captureRestorePointIfNeeded()
    manager.copyToClipboard(text: "dictated")
    pasteboard.clearContents()
    pasteboard.setString("user copied this", forType: .string)

    manager.discardRestorePointIfPasteboardChanged()
    #expect(manager.captureRestorePointIfNeeded())
    manager.copyToClipboard(text: "pasted again")
    #expect(manager.restorePendingSnapshot())
    #expect(manager.getClipboardText() == "user copied this")
  }

  @Test("A point whose holder has not written yet is not dropped")
  func unwrittenPointKept() {
    let pasteboard = NSPasteboard.withUniqueName()
    let manager = ClipboardManager(pasteboard: pasteboard)
    manager.copyToClipboard(text: "earlier result")
    pasteboard.clearContents()
    pasteboard.setString("original", forType: .string)
    manager.captureRestorePointIfNeeded()
    pasteboard.clearContents()  // the synthetic ⌘C
    pasteboard.setString("selected text", forType: .string)

    manager.discardRestorePointIfPasteboardChanged()
    #expect(!manager.captureRestorePointIfNeeded())
  }

  @Test("Taking the pending restore point returns it once, then nothing")
  func takePendingRestoreReturnsThenNil() {
    let pasteboard = NSPasteboard.withUniqueName()
    let manager = ClipboardManager(pasteboard: pasteboard)
    pasteboard.clearContents()
    pasteboard.setString("original", forType: .string)
    #expect(manager.takePendingRestore() == nil)

    manager.captureRestorePointIfNeeded()
    manager.noteSelectionCopy(atChangeCount: pasteboard.changeCount)
    pasteboard.clearContents()
    pasteboard.setString("dictated", forType: .string)

    guard let taken = manager.takePendingRestore() else {
      Issue.record("pending restore point was nil")
      return
    }
    #expect(manager.takePendingRestore() == nil)
    #expect(!manager.restorePendingSnapshot())

    // The point is the clipboard from before the dictation, and its selection-copy baseline
    // left with it, so the next job is not poisoned by the dropped one.
    manager.copyToClipboard(text: "live piece")
    #expect(manager.restore(taken))
    #expect(manager.getClipboardText() == "original")

    pasteboard.clearContents()
    pasteboard.setString("user copied this", forType: .string)
    manager.captureRestorePointIfNeeded()
    manager.copyToClipboard(text: "result")
    #expect(manager.restorePendingSnapshot())
    #expect(manager.getClipboardText() == "user copied this")
  }
}

/// The App Store clipboard path tells the user's copies from the app's own writes by this value.
@Suite("Clipboard own-write tracking")
struct ClipboardOwnWriteTests {

  @Test("The app's own result copy is recognised; a later user copy is not")
  func ownWriteRecognised() {
    let pasteboard = NSPasteboard.withUniqueName()
    let manager = ClipboardManager(pasteboard: pasteboard)
    #expect(manager.lastOwnWriteChangeCount == nil)

    manager.copyToClipboard(text: "result")
    let own = pasteboard.changeCount
    #expect(manager.lastOwnWriteChangeCount == own)
    #expect(!DictatePromptSelectionDecision.clipboardIsFreshSelection(
      currentChangeCount: pasteboard.changeCount, lastConsumedChangeCount: own - 1,
      lastOwnWriteChangeCount: manager.lastOwnWriteChangeCount))

    pasteboard.clearContents()
    pasteboard.setString("user copied this", forType: .string)
    #expect(DictatePromptSelectionDecision.clipboardIsFreshSelection(
      currentChangeCount: pasteboard.changeCount, lastConsumedChangeCount: own,
      lastOwnWriteChangeCount: manager.lastOwnWriteChangeCount))
  }

  @Test("Dropping a restore point does not forget the app's own write")
  func discardKeepsOwnWrite() {
    let pasteboard = NSPasteboard.withUniqueName()
    let manager = ClipboardManager(pasteboard: pasteboard)
    manager.copyToClipboard(text: "result")
    manager.discardRestorePoint()
    #expect(manager.lastOwnWriteChangeCount == pasteboard.changeCount)
  }
}

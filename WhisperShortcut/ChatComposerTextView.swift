import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - Inline composer for Gemini Chat
//
// This file implements a Claude-style inline composer built on AppKit's
// NSTextView + NSTextAttachment. Screenshots, pasted blocks and file
// attachments live **inside** the text buffer as atomic attachment glyphs,
// so Backspace/Delete next to the caret removes them natively — matching the
// "delete the token before the cursor" behavior we want.

// MARK: - Attachment model

enum ComposerAttachmentKind {
  case screenshot(Data)
  case pastedBlock(id: UUID, content: String, kind: ChatViewModel.PastedBlock.Kind)
  case file(data: Data, mimeType: String, filename: String)
}

/// Custom NSTextAttachment that carries a typed payload and draws a chip/thumbnail cell.
final class ComposerTextAttachment: NSTextAttachment {
  let kind: ComposerAttachmentKind

  init(kind: ComposerAttachmentKind) {
    self.kind = kind
    super.init(data: nil, ofType: nil)
    self.attachmentCell = ComposerAttachmentCell(kind: kind)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }
}

/// Draws the attachment as a rounded chip. Screenshots get a small thumbnail preview.
final class ComposerAttachmentCell: NSTextAttachmentCell {
  let kind: ComposerAttachmentKind
  private let thumbnail: NSImage?
  private let label: String

  init(kind: ComposerAttachmentKind) {
    self.kind = kind
    switch kind {
    case .screenshot(let data):
      self.thumbnail = NSImage(data: data)
      self.label = String(localized: "Screenshot")
    case .pastedBlock(_, let content, let bkind):
      self.thumbnail = nil
      let lines = content.components(separatedBy: .newlines).filter { !$0.isEmpty }.count
      switch bkind {
      case .largePaste: self.label = String(localized: "Pasted · \(lines) lines")
      case .shortcutSelection: self.label = String(localized: "Selection · \(lines) lines")
      // The quote is one short line, so show it instead of a line count — the whole point is
      // that the user can see which moment they are asking about before they hit send.
      case .meetingQuote:
        let oneLine = content.replacingOccurrences(of: "\n", with: " ")
        let quoted = oneLine.count > 48 ? String(oneLine.prefix(48)) + "…" : oneLine
        self.label = String(localized: "Quote · \(quoted)")
      }
    case .file(_, let mime, let filename):
      self.thumbnail = nil
      if mime == "application/pdf" {
        self.label = String(localized: "PDF · \(filename)")
      } else if mime.hasPrefix("image/") {
        self.label = String(localized: "Image · \(filename)")
      } else {
        self.label = String(localized: "File · \(filename)")
      }
    }
    super.init(textCell: "")
  }
  required init(coder: NSCoder) { fatalError("init(coder:) not supported") }

  private static let labelFont = NSFont.systemFont(ofSize: 11, weight: .medium)
  private static let horizontalPadding: CGFloat = 8
  private static let chipHeight: CGFloat = 22
  private static let thumbnailWidth: CGFloat = 22
  private static let maxChipWidth: CGFloat = 240

  override func cellSize() -> NSSize {
    let labelSize = (label as NSString).size(withAttributes: [.font: Self.labelFont])
    var width = labelSize.width + Self.horizontalPadding * 2
    if thumbnail != nil { width += Self.thumbnailWidth + 4 }
    width = min(Self.maxChipWidth, width)
    return NSSize(width: width, height: Self.chipHeight)
  }

  override func cellBaselineOffset() -> NSPoint { NSPoint(x: 0, y: -4) }

  override func draw(withFrame cellFrame: NSRect, in controlView: NSView?) {
    let rect = cellFrame.insetBy(dx: 0.5, dy: 1)
    let path = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
    NSColor(calibratedWhite: 1.0, alpha: 0.08).setFill()
    path.fill()
    NSColor.separatorColor.withAlphaComponent(0.6).setStroke()
    path.lineWidth = 1
    path.stroke()

    var textX = rect.minX + Self.horizontalPadding
    if let img = thumbnail {
      let thumbRect = NSRect(
        x: rect.minX + 4,
        y: rect.minY + 3,
        width: Self.thumbnailWidth,
        height: rect.height - 6
      )
      NSGraphicsContext.current?.saveGraphicsState()
      let clip = NSBezierPath(roundedRect: thumbRect, xRadius: 3, yRadius: 3)
      clip.addClip()
      img.draw(in: thumbRect, from: .zero, operation: .sourceOver, fraction: 1.0)
      NSGraphicsContext.current?.restoreGraphicsState()
      textX = thumbRect.maxX + 4
    }

    let paragraph = NSMutableParagraphStyle()
    paragraph.lineBreakMode = .byTruncatingTail

    let attrs: [NSAttributedString.Key: Any] = [
      .font: Self.labelFont,
      .foregroundColor: ChatTheme.primaryNSText,
      .paragraphStyle: paragraph,
    ]
    let textSize = (label as NSString).size(withAttributes: attrs)
    let availableWidth = rect.maxX - textX - Self.horizontalPadding
    let textRect = NSRect(
      x: textX,
      y: rect.midY - textSize.height / 2,
      width: max(0, availableWidth),
      height: textSize.height
    )
    (label as NSString).draw(in: textRect, withAttributes: attrs)
  }
}

// MARK: - NSTextView subclass (placeholder, paste intercept, key handling)

final class ChatComposerNSTextView: NSTextView {
  var onSubmit: (() -> Void)?
  var onCancel: (() -> Void)?
  var onTabComplete: (() -> Bool)?
  /// Called for ↑/↓ with the direction (-1 up, +1 down). Returns true when the suggestion overlay
  /// consumed the key (so caret movement is suppressed); false → normal text navigation.
  var onMoveSelection: ((Int) -> Bool)?
  var onLargePaste: ((String) -> Bool)?
  /// Returns true if the data was accepted (attached). Returning false lets the
  /// paste fall through to subsequent handlers (e.g. the plain-text path).
  var onImagePaste: ((Data) -> Bool)?
  /// Returns true if at least one URL produced an attachment. Returning false
  /// lets the paste fall through (e.g. the file path is inserted as text).
  var onFilePaste: (([URL]) -> Bool)?
  var onAttachmentClicked: ((ComposerTextAttachment) -> Void)?
  var placeholder: String = String(localized: "Message Gemini…")

  override var acceptsFirstResponder: Bool { true }

  /// Force-enable the Paste menu item so ⌘V is dispatched to `paste(_:)`
  /// whenever the pasteboard has something we know how to handle — even when
  /// it only contains image data (which the default NSTextView would reject
  /// because `importsGraphics = false`). When the pasteboard is empty, fall
  /// back to the default behavior so Paste isn't lit for no reason.
  override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
    if menuItem.action == #selector(NSText.paste(_:)) {
      let pb = NSPasteboard.general
      let hasUsable =
        pb.string(forType: .string) != nil
          || pb.data(forType: .png) != nil
          || pb.data(forType: .tiff) != nil
          || pb.canReadObject(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true
          ])
      return hasUsable
    }
    return super.validateMenuItem(menuItem)
  }

  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    guard (textStorage?.length ?? 0) == 0 else { return }
    let origin = textContainerOrigin
    let rect = NSRect(
      x: origin.x + 4,
      y: origin.y + 2,
      width: bounds.width - origin.x - 16,
      height: 24
    )
    let attrs: [NSAttributedString.Key: Any] = [
      .font: ChatTheme.bodyNSFont(size: ChatTheme.bodyFontSize),
      .foregroundColor: ChatTheme.secondaryNSText.withAlphaComponent(0.5),
    ]
    (placeholder as NSString).draw(in: rect, withAttributes: attrs)
  }

  override func keyDown(with event: NSEvent) {
    if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "." {
      onCancel?()
      return
    }
    super.keyDown(with: event)
  }

  override func insertNewline(_ sender: Any?) {
    if let e = NSApp.currentEvent, e.modifierFlags.contains(.shift) {
      super.insertNewline(sender)
      return
    }
    onSubmit?()
  }

  override func insertTab(_ sender: Any?) {
    if onTabComplete?() == true { return }
    super.insertTab(sender)
  }

  override func moveUp(_ sender: Any?) {
    if onMoveSelection?(-1) == true { return }
    super.moveUp(sender)
  }

  override func moveDown(_ sender: Any?) {
    if onMoveSelection?(1) == true { return }
    super.moveDown(sender)
  }

  override func paste(_ sender: Any?) {
    let pb = NSPasteboard.general

    // 1) File URLs first — they also surface as .string (the file path), so
    //    checking string before URL would lose the attachment intent.
    let fileURLs = (pb.readObjects(forClasses: [NSURL.self], options: [
      .urlReadingFileURLsOnly: true
    ]) as? [URL]) ?? []
    if !fileURLs.isEmpty {
      if onFilePaste?(fileURLs) == true { return }
      // File URLs were present but rejected (cap hit, all unsupported, or
      // unreadable). Skip the raw-image fallback — Finder typically also
      // puts the file's icon thumbnail on the pasteboard, which would
      // otherwise be attached as a "screenshot" and surprise the user.
    } else {
      // 2) Raw image data (native ⌘⇧⌃4 — no URL on the pasteboard, just bytes).
      if let png = pb.data(forType: .png) {
        if onImagePaste?(png) == true { return }
      }
      if let tiff = pb.data(forType: .tiff),
         let bitmap = NSBitmapImageRep(data: tiff),
         let png = bitmap.representation(using: .png, properties: [:]) {
        if onImagePaste?(png) == true { return }
      }
    }

    // 3) Plain text (existing behavior).
    if let rawStr = pb.string(forType: .string) {
      // Repair UTF-8-as-Latin-1 mojibake from upstream apps (e.g. pasted terminal output where
      // "ä"/"—" arrive as "Ã¤"/"â€”") before it reaches the composer and the model.
      let str = TextProcessingUtility.repairMojibakeIfNeeded(rawStr)
      let lineCount = str.components(separatedBy: .newlines).filter { !$0.isEmpty }.count
      if lineCount >= ChatViewModel.pasteThresholdLines
          || str.count >= ChatViewModel.pasteThresholdChars {
        if onLargePaste?(str) == true { return }
      }
      // Always insert as plain text with standard typing attributes so
      // pasted text never inherits foreign fonts, colors, or link styling.
      let attrs: [NSAttributedString.Key: Any] = [
        .font: ChatTheme.bodyNSFont(size: ChatTheme.bodyFontSize),
        .foregroundColor: ChatTheme.primaryNSText,
      ]
      let plain = NSAttributedString(string: str, attributes: attrs)
      insertText(plain, replacementRange: selectedRange())
      return
    }
    super.paste(sender)
  }

  override func mouseDown(with event: NSEvent) {
    let point = convert(event.locationInWindow, from: nil)
    guard let lm = layoutManager, let tc = textContainer else {
      super.mouseDown(with: event); return
    }
    let adjusted = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
    // glyphIndex returns the *nearest* glyph even for clicks in empty space, so
    // verify the point actually falls inside that glyph's rect before treating
    // it as a chip click — otherwise clicking blank input area next to a chip
    // would wrongly open the attachment.
    var partial: CGFloat = 0
    let glyphIndex = lm.glyphIndex(for: adjusted, in: tc, fractionOfDistanceThroughGlyph: &partial)
    let glyphRect = lm.boundingRect(forGlyphRange: NSRange(location: glyphIndex, length: 1), in: tc)
    if glyphRect.contains(adjusted) {
      let charIndex = lm.characterIndexForGlyph(at: glyphIndex)
      if charIndex < (textStorage?.length ?? 0),
         let a = textStorage?.attribute(.attachment, at: charIndex, effectiveRange: nil) as? ComposerTextAttachment {
        onAttachmentClicked?(a)
        return
      }
    }
    super.mouseDown(with: event)
  }
}

// MARK: - Controller

@MainActor
final class GeminiComposerController: ObservableObject {
  static let maxScreenshots = 10
  // Must match `ChatView.maxFileAttachments` (10): the attach panel budgets against that
  // value and funnels approved files through `insertFile`, so a lower cap here silently
  // dropped files 6–10.
  static let maxFileAttachments = 10

  weak var textView: ChatComposerNSTextView?

  @Published var plainText: String = ""
  @Published var isEmpty: Bool = true
  @Published var measuredHeight: CGFloat = 40

  // MARK: Queries

  var screenshotCount: Int {
    countAttachments { if case .screenshot = $0 { return true }; return false }
  }

  var fileAttachmentCount: Int {
    countAttachments { if case .file = $0 { return true }; return false }
  }

  private func countAttachments(where predicate: (ComposerAttachmentKind) -> Bool) -> Int {
    guard let storage = textView?.textStorage else { return 0 }
    var count = 0
    storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length), options: []) { val, _, _ in
      if let a = val as? ComposerTextAttachment, predicate(a.kind) { count += 1 }
    }
    return count
  }

  // MARK: Insertions

  /// Returns false when the screenshot cap is already reached.
  @discardableResult
  func insertScreenshot(_ data: Data) -> Bool {
    guard screenshotCount < Self.maxScreenshots else { return false }
    insertAttachment(ComposerTextAttachment(kind: .screenshot(data)))
    return true
  }

  func insertPastedBlock(text: String, kind: ChatViewModel.PastedBlock.Kind) {
    insertAttachment(ComposerTextAttachment(kind: .pastedBlock(id: UUID(), content: text, kind: kind)))
  }

  /// Returns false when the file-attachment cap is already reached.
  @discardableResult
  func insertFile(data: Data, mimeType: String, filename: String) -> Bool {
    guard fileAttachmentCount < Self.maxFileAttachments else { return false }
    insertAttachment(ComposerTextAttachment(kind: .file(data: data, mimeType: mimeType, filename: filename)))
    return true
  }

  private func insertAttachment(_ attach: ComposerTextAttachment) {
    guard let tv = textView, let storage = tv.textStorage else { return }
    let baseAttrs: [NSAttributedString.Key: Any] = [
      .font: ChatTheme.bodyNSFont(size: ChatTheme.bodyFontSize),
      .foregroundColor: ChatTheme.primaryNSText,
    ]
    let attrStr = NSMutableAttributedString(attachment: attach)
    attrStr.addAttributes(baseAttrs, range: NSRange(location: 0, length: attrStr.length))
    // Trailing space for visual breathing room and so subsequent typing
    // does not inherit the .attachment attribute from the glyph before it.
    let space = NSAttributedString(string: " ", attributes: baseAttrs)
    let insertion = tv.selectedRange().location
    let clamped = min(max(0, insertion), storage.length)
    let combined = NSMutableAttributedString(attributedString: attrStr)
    combined.append(space)
    // Route through shouldChangeText so the undo manager records the edit (R211).
    guard tv.shouldChangeText(in: NSRange(location: clamped, length: 0), replacementString: combined.string) else { return }
    storage.replaceCharacters(in: NSRange(location: clamped, length: 0), with: combined)
    let cursorAfter = clamped + attrStr.length + space.length
    tv.setSelectedRange(NSRange(location: cursorAfter, length: 0))
    // Reset typing attributes so newly typed text is plain (no inherited .attachment).
    var typing = baseAttrs
    typing.removeValue(forKey: .attachment as NSAttributedString.Key)
    tv.typingAttributes = typing
    tv.didChangeText()
    tv.needsDisplay = true
    refreshState()
  }

  /// Removes the trailing word (including any preceding whitespace) from the
  /// document, preserving attachments. Used to strip a slash-command token
  /// when dispatching a command without wiping the rest of the composer.
  func removeTrailingWord() {
    guard let tv = textView, let storage = tv.textStorage else { return }
    let nsStr = storage.string as NSString
    let len = nsStr.length
    var end = len
    while end > 0 {
      let ch = nsStr.character(at: end - 1)
      if let s = Unicode.Scalar(ch), CharacterSet.whitespacesAndNewlines.contains(s) {
        end -= 1
      } else { break }
    }
    var start = end
    while start > 0 {
      let ch = nsStr.character(at: start - 1)
      if ch == 0xFFFC { break }
      if let s = Unicode.Scalar(ch), CharacterSet.whitespacesAndNewlines.contains(s) { break }
      start -= 1
    }
    if start < len {
      let range = NSRange(location: start, length: len - start)
      guard tv.shouldChangeText(in: range, replacementString: "") else { return }
      storage.deleteCharacters(in: range)
      tv.setSelectedRange(NSRange(location: start, length: 0))
      tv.didChangeText()
      tv.needsDisplay = true
      refreshState()
    }
  }

  /// Removes the exact `suffix` substring from the end of the document, if
  /// present (after trimming trailing whitespace). Used to strip a full slash
  /// command line such as `/model 3.1 flash lite` without touching attachments
  /// or earlier text. No-op if the suffix is not actually at the end.
  func removeTrailingPlainText(suffix: String) {
    guard let tv = textView, let storage = tv.textStorage else { return }
    guard !suffix.isEmpty else { return }
    let nsStr = storage.string as NSString
    let len = nsStr.length

    // Trim trailing whitespace from the document end.
    var end = len
    while end > 0 {
      let ch = nsStr.character(at: end - 1)
      if let s = Unicode.Scalar(ch), CharacterSet.whitespacesAndNewlines.contains(s) {
        end -= 1
      } else { break }
    }

    let suffixNS = suffix as NSString
    let suffixLen = suffixNS.length
    guard suffixLen <= end else { return }
    let start = end - suffixLen
    let candidate = nsStr.substring(with: NSRange(location: start, length: suffixLen))
    guard candidate == suffix else { return }

    // Optional boundary check: char before start must be start-of-string,
    // whitespace, or attachment marker — avoids matching inside a word.
    if start > 0 {
      let prev = nsStr.character(at: start - 1)
      let isWhitespace = Unicode.Scalar(prev).map { CharacterSet.whitespacesAndNewlines.contains($0) } ?? false
      if !isWhitespace && prev != 0xFFFC { return }
    }

    let removeRange = NSRange(location: start, length: len - start)
    guard tv.shouldChangeText(in: removeRange, replacementString: "") else { return }
    storage.deleteCharacters(in: removeRange)
    tv.setSelectedRange(NSRange(location: start, length: 0))
    tv.didChangeText()
    tv.needsDisplay = true
    refreshState()
  }

  func clearAll() {
    guard let tv = textView, let storage = tv.textStorage else { return }
    let full = NSRange(location: 0, length: storage.length)
    if full.length > 0, tv.shouldChangeText(in: full, replacementString: "") {
      storage.deleteCharacters(in: full)
    } else {
      storage.setAttributedString(NSAttributedString())
    }
    tv.didChangeText()
    // A sent message must not be undoable back into the composer.
    tv.undoManager?.removeAllActions()
    tv.needsDisplay = true
    refreshState()
  }

  /// Replaces whatever is in the field with plain text. Returns false when the text view is not
  /// mounted yet, so the caller can try again once the window has appeared.
  @discardableResult
  func replaceWithPlainText(_ text: String) -> Bool {
    guard let tv = textView else { return false }
    clearAll()
    tv.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
    refreshState()
    return true
  }

  func focus() {
    guard let tv = textView else { return }
    tv.window?.makeFirstResponder(tv)
  }

  func refreshState() {
    guard let tv = textView, let storage = tv.textStorage else {
      self.plainText = ""; self.isEmpty = true; return
    }
    // Plain text: concatenate non-attachment runs. A range counts as an
    // attachment only when it is the single attachment-marker character;
    // otherwise treat it as plain text (defends against attribute leaks).
    var pt = ""
    let nsStr = storage.string as NSString
    storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length), options: []) { val, range, _ in
      let isRealAttachment = val is ComposerTextAttachment
        && range.length == 1
        && nsStr.character(at: range.location) == 0xFFFC
      if !isRealAttachment {
        pt += nsStr.substring(with: range)
      }
    }
    self.plainText = pt
    self.isEmpty = storage.length == 0

    if let lm = tv.layoutManager, let tc = tv.textContainer {
      lm.ensureLayout(for: tc)
      let used = lm.usedRect(for: tc)
      let h = max(24, used.height) + tv.textContainerInset.height * 2 + 4
      self.measuredHeight = h
    }
  }

  // MARK: Serialization

  struct ComposedOutput {
    let typedText: String
    let finalContent: String
    let attachedParts: [AttachedImagePart]
  }

  /// Walks the document in order and produces the XML-wrapped `finalContent`
  /// plus ordered `attachedParts`. Document order (not a fixed stack order)
  /// determines how pasted sections interleave with `<typed_by_user>` blocks.
  func serialize() -> ComposedOutput {
    guard let storage = textView?.textStorage else {
      return ComposedOutput(typedText: "", finalContent: "", attachedParts: [])
    }

    enum Segment {
      case text(String)
      case pasted(String, ChatViewModel.PastedBlock.Kind)
      case screenshot(Data)
      case file(Data, String, String)
    }
    var segments: [Segment] = []
    var cursor = 0
    let full = NSRange(location: 0, length: storage.length)
    let nsStr = storage.string as NSString
    storage.enumerateAttribute(.attachment, in: full, options: []) { val, range, _ in
      let isRealAttachment = val is ComposerTextAttachment
        && range.length == 1
        && nsStr.character(at: range.location) == 0xFFFC
      if !isRealAttachment {
        // Treat as plain text run.
        if range.length > 0 {
          let s = nsStr.substring(with: range)
          if !s.isEmpty { segments.append(.text(s)) }
        }
        cursor = range.location + range.length
        return
      }
      if range.location > cursor {
        let textRange = NSRange(location: cursor, length: range.location - cursor)
        let s = nsStr.substring(with: textRange)
        if !s.isEmpty { segments.append(.text(s)) }
      }
      if let a = val as? ComposerTextAttachment {
        switch a.kind {
        case .screenshot(let d): segments.append(.screenshot(d))
        case .pastedBlock(_, let content, let kind): segments.append(.pasted(content, kind))
        case .file(let d, let m, let n): segments.append(.file(d, m, n))
        }
      }
      cursor = range.location + range.length
    }
    if cursor < storage.length {
      let s = (storage.string as NSString).substring(with: NSRange(location: cursor, length: storage.length - cursor))
      if !s.isEmpty { segments.append(.text(s)) }
    }

    var typedText = ""
    for seg in segments { if case .text(let s) = seg { typedText += s } }
    let typedTrimmed = typedText.trimmingCharacters(in: .whitespacesAndNewlines)

    let totalScreenshots = segments.reduce(0) { acc, s in
      if case .screenshot = s { return acc + 1 }
      return acc
    }
    var screenshotCounter = 0
    var parts: [String] = []
    var attached: [AttachedImagePart] = []

    for seg in segments {
      switch seg {
      case .text(let s):
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty {
          parts.append("<typed_by_user>\n\(t)\n</typed_by_user>")
        }
      case .pasted(let content, let kind):
        switch kind {
        case .largePaste:
          parts.append("<pasted_content>\n\(content)\n</pasted_content>")
        case .shortcutSelection:
          parts.append("<pasted_selection>\n\(content)\n</pasted_selection>")
        case .meetingQuote:
          parts.append("<quoted_from_meeting>\n\(content)\n</quoted_from_meeting>")
        }
      case .screenshot(let d):
        screenshotCounter += 1
        let filename = totalScreenshots == 1 ? "screenshot.png" : "screenshot \(screenshotCounter).png"
        attached.append(AttachedImagePart(data: d, mimeType: "image/png", filename: filename))
      case .file(let d, let m, let n):
        attached.append(AttachedImagePart(data: d, mimeType: m, filename: n))
      }
    }

    let finalContent = parts.joined(separator: "\n\n")
    return ComposedOutput(typedText: typedTrimmed, finalContent: finalContent, attachedParts: attached)
  }
}

// MARK: - Finder paste

/// Decides what a pasted file URL becomes. Images are not routed through `insertScreenshot`,
/// which would label every one `image/png` / `screenshot.png`. The allow-list is
/// `ChatViewModel.attachableContentTypes` — the same types the attach panel offers.
/// HEIC and TIFF are not in that list (the APIs do not accept them), so they are converted
/// through `NSImage` to JPEG, or PNG when the image has an alpha channel.
enum ComposerFilePaste {
  enum Rejection: Equatable {
    case tooLarge
    case unreadable
    case unsupportedType
  }

  enum Decision: Equatable {
    case attach(data: Data, mimeType: String, filename: String)
    case reject(filename: String, reason: Rejection)
  }

  static func decisions(for urls: [URL], maxBytes: Int) -> [Decision] {
    urls.map { decision(for: $0, maxBytes: maxBytes) }
  }

  static func decision(for url: URL, maxBytes: Int) -> Decision {
    let filename = url.lastPathComponent
    let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
    if size > maxBytes {
      return .reject(filename: filename, reason: .tooLarge)
    }
    guard let data = try? Data(contentsOf: url) else {
      return .reject(filename: filename, reason: .unreadable)
    }
    if data.count > maxBytes {
      return .reject(filename: filename, reason: .tooLarge)
    }
    let fileType = UTType(filenameExtension: url.pathExtension)
    if let fileType, fileType.conforms(to: .heic) || fileType.conforms(to: .tiff) {
      guard let converted = convertToSupportedImage(data, originalFilename: filename) else {
        return .reject(filename: filename, reason: .unreadable)
      }
      if converted.data.count > maxBytes {
        return .reject(filename: filename, reason: .tooLarge)
      }
      return .attach(data: converted.data, mimeType: converted.mimeType, filename: converted.filename)
    }
    guard let type = fileType,
          ChatViewModel.attachableContentTypes.contains(where: { type.conforms(to: $0) }),
          let mime = type.preferredMIMEType
    else {
      return .reject(filename: filename, reason: .unsupportedType)
    }
    return .attach(data: data, mimeType: mime, filename: filename)
  }

  /// Re-encodes an image the chat APIs do not accept (HEIC, TIFF) as JPEG, or PNG when it has
  /// alpha. Returns nil when the data cannot be decoded.
  static func convertToSupportedImage(
    _ data: Data, originalFilename: String
  ) -> (data: Data, mimeType: String, filename: String)? {
    guard let image = NSImage(data: data),
          let tiff = image.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff)
    else { return nil }
    let usePNG = rep.hasAlpha
    let fileType: NSBitmapImageRep.FileType = usePNG ? .png : .jpeg
    let properties: [NSBitmapImageRep.PropertyKey: Any] = usePNG ? [:] : [.compressionFactor: 0.9]
    guard let out = rep.representation(using: fileType, properties: properties) else { return nil }
    let base = (originalFilename as NSString).deletingPathExtension
    let ext = usePNG ? "png" : "jpg"
    return (out, usePNG ? "image/png" : "image/jpeg", "\(base).\(ext)")
  }
}

// MARK: - NSViewRepresentable

struct ChatComposerTextView: NSViewRepresentable {
  @ObservedObject var controller: GeminiComposerController
  /// Shown while the composer is empty; reflects the currently selected model.
  var placeholder: String = String(localized: "Message Gemini…")
  /// Prose typeface from Settings. Carried as an input so a change re-runs `updateNSView`.
  var fontDesign: ChatFontDesign = ChatTheme.bodyFontDesign
  var onSubmit: () -> Void
  var onCancel: () -> Void
  /// Return true if tab was consumed for slash-command completion.
  var onTabComplete: () -> Bool
  /// ↑/↓ navigation through the slash-command overlay. Arg: -1 up / +1 down. Return true if consumed.
  var onMoveSelection: (Int) -> Bool
  var onClickScreenshot: (Data) -> Void
  /// Called when a dropped file is skipped because it exceeds `AppConstants.maxFileSizeBytes`.
  var onAttachmentRejected: ((String) -> Void)? = nil

  func makeCoordinator() -> Coordinator { Coordinator(self) }

  func makeNSView(context: Context) -> NSScrollView {
    let scroll = NSScrollView()
    scroll.drawsBackground = false
    scroll.borderType = .noBorder
    scroll.hasVerticalScroller = true
    scroll.hasHorizontalScroller = false
    scroll.autohidesScrollers = true

    let container = NSTextContainer(containerSize: NSSize(width: 100, height: CGFloat.greatestFiniteMagnitude))
    container.widthTracksTextView = true
    let layout = NSLayoutManager()
    let storage = NSTextStorage()
    storage.addLayoutManager(layout)
    layout.addTextContainer(container)

    let tv = ChatComposerNSTextView(frame: .zero, textContainer: container)
    tv.isEditable = true
    tv.isRichText = true
    tv.allowsUndo = true
    tv.drawsBackground = false
    tv.backgroundColor = .clear
    tv.font = ChatTheme.bodyNSFont(size: ChatTheme.bodyFontSize)
    tv.textColor = ChatTheme.primaryNSText
    tv.insertionPointColor = ChatTheme.primaryNSText
    tv.typingAttributes = [
      .font: ChatTheme.bodyNSFont(size: ChatTheme.bodyFontSize),
      .foregroundColor: ChatTheme.primaryNSText,
    ]
    tv.textContainerInset = NSSize(width: 8, height: 10)
    tv.isAutomaticQuoteSubstitutionEnabled = false
    tv.isAutomaticDashSubstitutionEnabled = false
    tv.isAutomaticTextReplacementEnabled = false
    tv.isAutomaticSpellingCorrectionEnabled = false
    tv.isAutomaticLinkDetectionEnabled = false
    tv.importsGraphics = false
    tv.allowsImageEditing = false
    tv.minSize = NSSize(width: 0, height: 0)
    tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    tv.isVerticallyResizable = true
    tv.isHorizontallyResizable = false
    tv.autoresizingMask = [.width]
    tv.delegate = context.coordinator

    tv.placeholder = placeholder
    tv.onSubmit = { DispatchQueue.main.async { self.onSubmit() } }
    tv.onCancel = { DispatchQueue.main.async { self.onCancel() } }
    tv.onTabComplete = { self.onTabComplete() }
    tv.onMoveSelection = { self.onMoveSelection($0) }
    tv.onLargePaste = { [weak controller] str in
      guard let c = controller else { return false }
      c.insertPastedBlock(text: str, kind: .largePaste)
      return true
    }
    tv.onImagePaste = { [weak controller] data in
      guard let c = controller else { return false }
      return c.insertScreenshot(data)
    }
    tv.onFilePaste = { [weak controller] urls in
      guard let c = controller else { return false }
      let decisions = ComposerFilePaste.decisions(for: urls, maxBytes: AppConstants.maxFileSizeBytes)
      var handled = false
      var tooLarge: [String] = []
      var unreadable: [String] = []
      var unsupported: [String] = []
      var hitCap = false
      for decision in decisions {
        switch decision {
        case .attach(let data, let mime, let filename):
          // File URLs keep their real type and name. Raw bitmap pastes (no URL) still go
          // through onImagePaste → insertScreenshot, which is always a PNG screenshot.
          if c.insertFile(data: data, mimeType: mime, filename: filename) {
            handled = true
          } else {
            hitCap = true
          }
        case .reject(let filename, .tooLarge):
          tooLarge.append(filename)
        case .reject(let filename, .unreadable):
          unreadable.append(filename)
        case .reject(let filename, .unsupportedType):
          unsupported.append(filename)
        }
      }
      var messages: [String] = []
      if !tooLarge.isEmpty {
        messages.append(ChatViewModel.attachmentTooLargeMessage(filenames: tooLarge))
      }
      if !unreadable.isEmpty {
        messages.append(String(localized: "Could not read: \(unreadable.joined(separator: ", "))"))
      }
      if !unsupported.isEmpty {
        messages.append(ChatViewModel.attachmentUnsupportedMessage(filenames: unsupported))
      }
      if hitCap {
        messages.append(
          String(localized: "Maximum number of file attachments reached (\(GeminiComposerController.maxFileAttachments))."))
      }
      if !messages.isEmpty {
        let message = messages.joined(separator: "\n")
        DispatchQueue.main.async {
          context.coordinator.parent.onAttachmentRejected?(message)
        }
      }
      return handled || !messages.isEmpty
    }
    tv.onAttachmentClicked = { attachment in
      switch attachment.kind {
      case .screenshot(let data):
        self.onClickScreenshot(data)
      case .file(let data, let mime, _) where mime.hasPrefix("image/"):
        self.onClickScreenshot(data)
      default:
        break
      }
    }

    scroll.documentView = tv
    controller.textView = tv
    context.coordinator.parent = self

    DispatchQueue.main.async {
      controller.refreshState()
      tv.window?.makeFirstResponder(tv)
    }
    return scroll
  }

  func updateNSView(_ nsView: NSScrollView, context: Context) {
    context.coordinator.parent = self
    if let tv = nsView.documentView as? ChatComposerNSTextView {
      if tv.placeholder != placeholder {
        tv.placeholder = placeholder
        tv.needsDisplay = true
      }
      // The prose typeface is a user setting and this text view is built once, so a change has to
      // be applied here — otherwise the composer would keep the old font until the next relaunch.
      let bodyFont = ChatTheme.bodyNSFont(size: ChatTheme.bodyFontSize)
      if tv.font?.fontName != bodyFont.fontName {
        tv.font = bodyFont
        tv.typingAttributes[.font] = bodyFont
        // Already-typed text carries its own font attribute; without this the composer would show
        // the old typeface next to newly typed characters.
        if let storage = tv.textStorage, storage.length > 0 {
          storage.addAttribute(.font, value: bodyFont, range: NSRange(location: 0, length: storage.length))
        }
        tv.needsDisplay = true
      }
    }
  }

  final class Coordinator: NSObject, NSTextViewDelegate {
    var parent: ChatComposerTextView
    init(_ parent: ChatComposerTextView) { self.parent = parent }

    func textDidChange(_ notification: Notification) {
      let ctrl = parent.controller
      Task { @MainActor in ctrl.refreshState() }
    }
  }
}

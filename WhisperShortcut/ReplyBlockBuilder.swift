import AppKit
import Foundation
import SwiftUI

// Turns a model reply's markdown into render blocks. Split out of `ChatView.swift` because it is
// parsing, not view code — and because keeping it inside a private view made the one decision it
// exists to own untestable, which is how the two copies it replaced drifted apart in the first
// place. `ModelReplyView` consumes `buildBlocks` and does nothing else with markdown.

// MARK: - Paragraphs with citations at end

/// One paragraph with its character range and grounding chunk indices (for citations at end of paragraph).
struct ParagraphWithCitations {
  let text: String
  let chunkIndices: [Int]
}

enum ParagraphCitationBuilder {
  /// Splits content by "\n\n" and assigns to each paragraph all chunk indices from supports whose
  /// segment overlaps that paragraph. Citations are then rendered at the end of each paragraph.
  ///
  /// `offsets` translates paragraph positions back into the original content when `content` has
  /// already had fenced code blocks swapped for placeholders — supports index the original, so
  /// without the translation every citation after the first code block would land a paragraph off.
  static func buildParagraphs(
    content: String, supports: [GroundingSupport], sourcesCount: Int,
    offsets: OffsetMap = .identity
  ) -> [ParagraphWithCitations] {
    let parts = content.components(separatedBy: "\n\n")
    var paragraphs: [ParagraphWithCitations] = []
    var startOffset = 0
    for part in parts {
      let endOffset = startOffset + part.count
      let indices = chunkIndicesForRange(
        start: offsets.original(startOffset), end: offsets.original(endOffset),
        supports: supports, sourcesCount: sourcesCount)
      paragraphs.append(ParagraphWithCitations(text: part, chunkIndices: indices))
      startOffset = endOffset + 2
    }
    return paragraphs
  }

  private static func chunkIndicesForRange(start: Int, end: Int, supports: [GroundingSupport], sourcesCount: Int) -> [Int] {
    var set: Set<Int> = []
    for s in supports {
      guard s.startIndex < end, s.endIndex > start else { continue }
      for idx in s.groundingChunkIndices where idx >= 0 && idx < sourcesCount {
        set.insert(idx)
      }
    }
    return set.sorted()
  }
}
// MARK: - Inline citation markers

/// Pulls the citation markers a provider writes INTO the reply text out of one paragraph.
///
/// - Grok's Responses API appends `[[N]](url)` after the claim it supports; occasionally it leaks
///   its internal `[web:N]` / `[x:N]` search-result tokens instead.
/// - OpenAI's web search appends a parenthesized domain link, `([nytimes.com](url?utm_source=openai))`.
/// - Gemini sometimes writes literal `[cite: …]` markers: numbers, ids, or a URL.
///
/// None of these reads well inline, and a clickable inline link would hit the SwiftUI selection
/// hang (see `ModelReplyView`). So markers are stripped from the prose and the URLs they carry
/// become the paragraph's source chips. `[web:N]` carries no URL and its N is Grok's private search
/// index — it does NOT match the order of the `url_citation` annotations — so those are dropped
/// rather than guessed.
enum InlineCitationExtractor {
  /// A URL allowing one level of balanced parentheses inside it (Wikipedia).
  private static let url = #"(?:[^()\s]|\([^()\s]*\))+"#
  /// `[[3]](https://…)`.
  private static let grokMarker = try! NSRegularExpression(
    pattern: #"[ \t]*\[\[\d+\]\]\((\#(url))\)"#)
  /// `([a.com](u1))`, or several in one pair of parentheses: `([a.com](u1), [b.com](u2))`.
  private static let parenLinkGroup = try! NSRegularExpression(
    pattern: #"[ \t]*\(\s*\[[^\]\n]+\]\(\#(url)\)(?:\s*[,;]\s*\[[^\]\n]+\]\(\#(url)\))*\s*\)"#)
  private static let markdownLink = try! NSRegularExpression(
    pattern: #"\[[^\]\n]+\]\((\#(url))\)"#)
  /// `[web:3]`, `[x:12]`, `[post:1]` — Grok's internal search-result tokens.
  private static let tokenMarker = try! NSRegularExpression(
    pattern: #"[ \t]*\[(?:web|x|post|news):\d+\]"#)
  /// `[cite: 1, 3]`, `[cite: https://…]` — but not the label of a `[cite: …](url)` link.
  private static let citeMarker = try! NSRegularExpression(
    pattern: #"[ \t]*\[cite:[ \t]*([^\[\]\n]*)\](?!\()"#)
  /// A marker cut off by the stream (`… [[2]](https://exa`, `… ([nyt`), hidden until it completes.
  private static let partialMarker = try! NSRegularExpression(
    pattern: #"[ \t]*(?:\[(?:\[\d*\]?\]?(?:\([^()\s]*)?|(?:web|x|post|news)(?::\d*)?|cite:[^\[\]\n]*)|\(\[[^\]\n]*(?:\]\([^()\s]*)?)$"#)

  /// UTF-16 ranges of closed inline code spans (a backtick run closed by a run of the same
  /// length). An unclosed run is not a span.
  static func inlineCodeSpans(in text: String) -> [NSRange] {
    let ns = text as NSString
    var spans: [NSRange] = []
    var i = 0
    while i < ns.length {
      guard ns.character(at: i) == 0x60 else { i += 1; continue }
      var open = i
      while open < ns.length, ns.character(at: open) == 0x60 { open += 1 }
      let runLength = open - i
      var j = open
      var closed: Int?
      while j < ns.length {
        guard ns.character(at: j) == 0x60 else { j += 1; continue }
        var end = j
        while end < ns.length, ns.character(at: end) == 0x60 { end += 1 }
        if end - j == runLength { closed = end; break }
        j = end
      }
      if let closed {
        spans.append(NSRange(location: i, length: closed - i))
        i = closed
      } else {
        i = open
      }
    }
    return spans
  }

  /// A whole reply without `[web:N]` and `[cite: …]` markers, for copying. Code fences and
  /// inline code spans stay as written.
  static func strippingMarkers(fromReply reply: String) -> String {
    let ns = reply as NSString
    let fences = CodeBlockExtractor.scanFences(in: reply).map(\.range)
    var protected = fences
    var proseStart = 0
    for fence in fences + [NSRange(location: ns.length, length: 0)] {
      let prose = ns.substring(with: NSRange(location: proseStart, length: fence.location - proseStart))
      protected += inlineCodeSpans(in: prose).map {
        NSRange(location: $0.location + proseStart, length: $0.length)
      }
      proseStart = NSMaxRange(fence)
    }
    let whole = NSRange(location: 0, length: ns.length)
    let removals = (tokenMarker.matches(in: reply, range: whole) + citeMarker.matches(in: reply, range: whole))
      .map(\.range)
      .filter { removal in !protected.contains { NSIntersectionRange($0, removal).length > 0 } }
    let text = NSMutableString(string: reply)
    for range in removals.sorted(by: { $0.location > $1.location }) {
      text.deleteCharacters(in: range)
    }
    return text as String
  }

  /// The paragraph with every marker removed, plus the cited sources in first-cited order.
  /// A URL that is also in the reply's footer list reuses that entry's title.
  static func extract(
    from paragraph: String, knownSources: [GroundingSource]
  ) -> (text: String, sources: [GroundingSource]) {
    guard paragraph.contains("[") else { return (paragraph, []) }
    let ns = paragraph as NSString
    let whole = NSRange(location: 0, length: ns.length)
    var cited: [(location: Int, url: String)] = []
    var removals: [NSRange] = []

    for match in grokMarker.matches(in: paragraph, range: whole) {
      cited.append((match.range.location, ns.substring(with: match.range(at: 1))))
      removals.append(match.range)
    }
    // A parenthesized link is only a citation when the provider says so — its URL is one of the
    // reply's annotated sources, or carries OpenAI's attribution tag (sources arrive only when the
    // stream ends, so mid-stream the tag is all there is). A model's own "(see [docs](url))" stays.
    let known = Set(knownSources.map(\.uri))
    for match in parenLinkGroup.matches(in: paragraph, range: whole) {
      let group = ns.substring(with: match.range) as NSString
      let urls = markdownLink.matches(in: group as String, range: NSRange(location: 0, length: group.length))
        .map { group.substring(with: $0.range(at: 1)) }
      guard !urls.isEmpty,
            urls.allSatisfy({ known.contains($0) || $0.contains("utm_source=openai") }) else { continue }
      cited.append(contentsOf: urls.map { (match.range.location, $0) })
      removals.append(match.range)
    }
    for match in tokenMarker.matches(in: paragraph, range: whole) {
      removals.append(match.range)
    }
    for match in citeMarker.matches(in: paragraph, range: whole) {
      let content = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces)
      if content.hasPrefix("https://") || content.hasPrefix("http://"), !content.contains(" ") {
        cited.append((match.range.location, content))
      }
      removals.append(match.range)
    }

    // Markers inside an inline code span are literal text the model is showing (`[web:1]`), not
    // citations (R217).
    let codeSpans = inlineCodeSpans(in: paragraph)
    if !codeSpans.isEmpty {
      removals.removeAll { removal in
        codeSpans.contains { NSIntersectionRange($0, removal).length > 0 }
      }
      cited.removeAll { entry in codeSpans.contains { NSLocationInRange(entry.location, $0) } }
    }

    var text = paragraph
    for range in removals.sorted(by: { $0.location > $1.location }) {
      text = (text as NSString).replacingCharacters(in: range, with: "")
    }
    // A trailing partial marker is only a cut-off citation outside an (unclosed) code span.
    if text.filter({ $0 == "`" }).count % 2 == 0 {
      text = partialMarker.stringByReplacingMatches(
        in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: "")
    }

    var seen: Set<String> = []
    // Enumerated tie-break: `sorted` is not stable, and a group's URLs share one location.
    let ordered = cited.enumerated().sorted {
      ($0.element.location, $0.offset) < ($1.element.location, $1.offset)
    }.map(\.element)
    let sources = ordered.compactMap { entry -> GroundingSource? in
      guard seen.insert(entry.url).inserted else { return nil }
      return knownSources.first { $0.uri == entry.url }
        ?? GroundingSource(uri: entry.url, title: GroundingSource.displayTitle(for: entry.url))
    }
    return (text, sources)
  }
}

// MARK: - Markdown Table / Block types (shared via MarkdownParsing.swift)

/// One list entry. `ordinal` is the number as written (nil for `-`/`*` bullets); `level` is the
/// nesting depth, 0...3.
struct ReplyListItem {
  let content: AttributedString
  let ordinal: Int?
  let level: Int

  /// "\(ordinal). " for numbered items, "◦ " for nested bullets, "• " otherwise.
  var marker: String {
    if let ordinal { return "\(ordinal). " }
    return level >= 1 ? "◦ " : "• "
  }
}

/// Marks the marker run of a list item with its nesting level so the AppKit prose renderer can
/// apply a per-level indent.
enum ListLevelHint: AttributedStringKey {
  typealias Value = Int
  static let name = "chat.listLevelHint"
}

enum ReplyContentBlock {
  case text(AttributedString)
  case bulletList([ReplyListItem]) // each item is one list entry (bullet or numbered, with nesting)
  case table(ParsedTable)
  case separator
  case codeBlock(String, String?) // code content, optional language
  case image(NSImage) // inline image (e.g. from Gemini image generation)
  case sources([GroundingSource]) // the sources one paragraph cites, rendered as a chip row under it
}

// MARK: - Code Block Extraction

/// Translates an offset in placeholder-substituted text back to the original content.
///
/// Grounding supports index into the raw model output, so any transform that changes the text's
/// length before paragraph splitting would silently misattribute citations. Carrying the shift
/// alongside the substitution is what lets the grounded and ungrounded paths run the *same*
/// extraction — previously only the ungrounded one could, so fenced code in a grounded reply
/// rendered as literal ``` text.
struct OffsetMap {
  /// One substitution: where the placeholder ends in processed space, and how many characters were
  /// removed at that point. Sorted by `processedEnd`.
  private let shifts: [(processedEnd: Int, delta: Int)]

  static let identity = OffsetMap(shifts: [])

  init(shifts: [(processedEnd: Int, delta: Int)]) { self.shifts = shifts }

  /// The original-content offset for `processed`. Offsets that land inside a placeholder map to the
  /// start of the text it replaced, which is all a paragraph-granular citation needs.
  func original(_ processed: Int) -> Int {
    var result = processed
    for shift in shifts {
      guard shift.processedEnd <= processed else { break }
      result += shift.delta
    }
    return result
  }
}

/// Extracts fenced code blocks from raw markdown BEFORE splitting by \n\n,
/// replacing them with placeholder tokens so they survive paragraph splitting.
struct CodeBlockExtractor {
  struct ExtractedCodeBlock {
    let code: String
    let language: String?
  }

  private static let placeholderPrefix = "⟦CODEBLOCK_"
  private static let placeholderSuffix = "⟧"

  /// Extracts all fenced code blocks, returning the placeholder-substituted text, the extracted
  /// blocks, and the map back to original offsets (see `OffsetMap`).
  static func extract(from content: String) -> (
    processed: String, blocks: [ExtractedCodeBlock], offsets: OffsetMap
  ) {
    var blocks: [ExtractedCodeBlock] = []
    var result = content
    let nsContent = content as NSString
    let fences = scanFences(in: content)
    // Process matches in reverse order so replacement indices stay valid
    var placeholderLengths: [Int] = []
    var originalRanges: [(start: Int, length: Int)] = []
    for fence in fences.reversed() {
      let index = blocks.count
      blocks.insert(ExtractedCodeBlock(code: fence.code, language: fence.language), at: 0)
      let placeholder = "\n\n\(placeholderPrefix)\(index)\(placeholderSuffix)\n\n"
      // Character (not UTF-16) units, to match the paragraph offsets in ParagraphCitationBuilder.
      placeholderLengths.insert(placeholder.count, at: 0)
      originalRanges.insert(
        (start: nsContent.substring(to: fence.range.location).count,
         length: nsContent.substring(with: fence.range).count),
        at: 0)
      result = (result as NSString).replacingCharacters(in: fence.range, with: placeholder)
    }

    var shifts: [(processedEnd: Int, delta: Int)] = []
    var running = 0
    for (i, range) in originalRanges.enumerated() {
      let placeholderLength = placeholderLengths[i]
      let processedStart = range.start - running
      let delta = range.length - placeholderLength
      running += delta
      shifts.append((processedEnd: processedStart + placeholderLength, delta: running))
    }
    return (result, blocks, OffsetMap(shifts: shifts))
  }

  /// One fenced block found by `scanFences`: the UTF-16 range it occupies in the source (opening
  /// fence line through the end of the closing fence line, or the end of the text when unclosed).
  struct FenceMatch {
    let range: NSRange
    let code: String
    let language: String?
  }

  /// Line-based CommonMark-style fence scanner (R212). Opening fence: optional indentation, then
  /// 3+ backticks or tildes and an optional info string (first word = language; a backtick fence's
  /// info string may not contain a backtick). Closing fence: same character, at least as long,
  /// only whitespace after. Unclosed fences run to the end of the text (streaming, truncation).
  /// CRLF is tolerated; indentation of the opening fence is stripped from the code lines.
  static func scanFences(in content: String) -> [FenceMatch] {
    let ns = content as NSString
    let total = ns.length
    // Line table: (start, contentEnd excluding "\n"/"\r\n", next line start).
    var lines: [(start: Int, end: Int, next: Int)] = []
    var pos = 0
    while pos < total {
      var nl = ns.range(of: "\n", range: NSRange(location: pos, length: total - pos)).location
      if nl == NSNotFound { nl = total }
      var end = nl
      if end > pos, ns.character(at: end - 1) == 0x0D { end -= 1 }
      lines.append((pos, end, min(nl + 1, total)))
      pos = nl + 1
    }

    func fenceHead(_ line: String) -> (indent: Int, char: Character, length: Int, info: String)? {
      var indent = 0
      var idx = line.startIndex
      while idx < line.endIndex, line[idx] == " " || line[idx] == "\t" {
        indent += 1
        idx = line.index(after: idx)
      }
      guard idx < line.endIndex, line[idx] == "`" || line[idx] == "~" else { return nil }
      let ch = line[idx]
      var len = 0
      while idx < line.endIndex, line[idx] == ch {
        len += 1
        idx = line.index(after: idx)
      }
      guard len >= 3 else { return nil }
      let info = String(line[idx...]).trimmingCharacters(in: .whitespaces)
      if ch == "`", info.contains("`") { return nil }
      return (indent, ch, len, info)
    }

    var result: [FenceMatch] = []
    var i = 0
    while i < lines.count {
      let line = ns.substring(with: NSRange(location: lines[i].start, length: lines[i].end - lines[i].start))
      guard let head = fenceHead(line) else { i += 1; continue }
      let language = head.info.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init)
      var codeLines: [String] = []
      var j = i + 1
      var closedAt: Int?
      while j < lines.count {
        let text = ns.substring(with: NSRange(location: lines[j].start, length: lines[j].end - lines[j].start))
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.count >= head.length, trimmed.allSatisfy({ $0 == head.char }) {
          closedAt = j
          break
        }
        // Strip up to the opening fence's indentation from the code line.
        var drop = 0
        var k = text.startIndex
        while drop < head.indent, k < text.endIndex, text[k] == " " || text[k] == "\t" {
          drop += 1
          k = text.index(after: k)
        }
        codeLines.append(String(text[k...]))
        j += 1
      }
      let endOffset: Int
      if let c = closedAt {
        // Include a trailing "\r" of the closing line so no stray CR is left behind.
        endOffset = min(lines[c].end + (lines[c].next - lines[c].end > 1 ? 1 : 0), total)
      } else {
        endOffset = total
      }
      result.append(FenceMatch(
        range: NSRange(location: lines[i].start, length: endOffset - lines[i].start),
        code: codeLines.joined(separator: "\n"),
        language: (language?.isEmpty ?? true) ? nil : language))
      i = (closedAt ?? lines.count) + 1
    }
    return result
  }

  /// Checks if a trimmed paragraph is a code block placeholder and returns the index.
  static func placeholderIndex(_ trimmed: String) -> Int? {
    guard trimmed.hasPrefix(placeholderPrefix), trimmed.hasSuffix(placeholderSuffix) else { return nil }
    let inner = trimmed.dropFirst(placeholderPrefix.count).dropLast(placeholderSuffix.count)
    return Int(inner)
  }
}
/// Carries the intended AppKit font metrics (size + weight) for prose runs whose SwiftUI `.font`
/// would otherwise be lost when we render the prose in an `NSTextView` (SwiftUI `Font` does not
/// bridge to `NSFont`). Stamped on headings and the heading rule line; everything else falls back
/// to the 16-pt body font. A plain Hashable struct so it survives in the segment NSCache.
struct ProseFontMetrics: Hashable, Sendable {
  let size: CGFloat
  let weight: CGFloat
}

enum ProseFontHint: AttributedStringKey {
  typealias Value = ProseFontMetrics
  static let name = "chat.proseFontHint"
}
// MARK: - Reply block building

/// Markdown → `[ReplyContentBlock]`, for both grounded and ungrounded replies.
enum ReplyBlockBuilder {
  /// Turns one trimmed paragraph into render blocks.
  ///
  /// **The single classifier for both the grounded and ungrounded paths.** It used to be written
  /// twice — once with citation threading, once without — and the copies drifted every time either
  /// gained a feature: the grounded copy rendered raw base64 for generated images until that was
  /// noticed, and it never learned about fenced code blocks at all, so a reply that came back with
  /// search sources showed ``` fences as literal text.
  static func classify(
    _ trimmed: String,
    codeBlocks: [CodeBlockExtractor.ExtractedCodeBlock],
    options: AttributedString.MarkdownParsingOptions
  ) -> [ReplyContentBlock] {
    if let idx = CodeBlockExtractor.placeholderIndex(trimmed), idx < codeBlocks.count {
      let cb = codeBlocks[idx]
      if cb.language == "markdown" && Self.looksLikeStructuredAnswer(cb.code) {
        // A whole structured answer fenced as ```markdown — render it as the answer it is.
        return buildBlocks(content: cb.code, sources: [], groundingSupports: [])
      }
      return [.codeBlock(cb.code, cb.language)]
    }

    if let pieces = Self.splitImageMarkerPieces(trimmed) {
      // Generated image(s) interleaved with the model's narration.
      var blocks: [ReplyContentBlock] = []
      for piece in pieces {
        switch piece {
        case .image(let image):
          blocks.append(.image(image))
        case .text(let text):
          guard !GeminiAPIClient.isGeneratedImagePlaceholder(text) else { continue }
          blocks.append(.text(buildSingleParagraphAttributed(text, options: options)))
        }
      }
      return blocks
    }

    if MarkdownParsing.isSeparatorParagraph(trimmed) {
      return [.separator]
    }

    if MarkdownParsing.looksLikeMarkdownTable(trimmed),
       let parsed = MarkdownParsing.parseMarkdownTable(trimmed) {
      return [.table(parsed)]
    }

    if let bulletItems = parseBulletItems(trimmed) {
      DebugLogger.log("BLOCKS: bulletList with \(bulletItems.count) items")
      return [.bulletList(bulletItems)]
    }

    if let (headingPart, bulletPart) = splitHeadingAndBullets(trimmed) {
      DebugLogger.log("BLOCKS: split heading+bullets")
      var blocks: [ReplyContentBlock] = [
        .text(buildSingleParagraphAttributed(headingPart, options: options))
      ]
      if let items = parseBulletItems(bulletPart) {
        blocks.append(.bulletList(items))
      } else {
        DebugLogger.log("BLOCKS: bullet part failed parse \(DebugLogger.redacted(bulletPart))")
        blocks.append(.text(buildSingleParagraphAttributed(bulletPart, options: options)))
      }
      return blocks
    }

    // A model may glue several `**…:**` sections into one \n\n-paragraph with no separators. Split
    // them here (after citation offsets are already resolved, so alignment is unaffected); the
    // paragraph's source chips then follow the last part.
    DebugLogger.log("BLOCKS: text block \(DebugLogger.redacted(trimmed))")
    let subParts = MarkdownParsing.splitInlineSectionHeadings(trimmed)
      .components(separatedBy: "\n\n")
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
    return subParts.map {
      ReplyContentBlock.text(buildSingleParagraphAttributed($0, options: options))
    }
  }

  static func buildBlocks(
    content: String,
    sources: [GroundingSource],
    groundingSupports: [GroundingSupport]
  ) -> [ReplyContentBlock] {
    let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
    // Fenced code blocks must come out before ANY paragraph split — a fence can contain blank
    // lines. `offsets` carries the resulting length shift so grounded citations still line up.
    let (processed, codeBlocks, offsets) = CodeBlockExtractor.extract(from: content)

    // Paragraph *production* is the one place the two paths genuinely differ, and it is the
    // citation offsets that force it: the grounded path must not run
    // `normalizeMarkdownParagraphBreaks`, which inserts blank lines and would move every support
    // range. Classification below is shared.
    let paragraphs: [ParagraphWithCitations]
    if groundingSupports.isEmpty || sources.isEmpty {
      paragraphs = MarkdownParsing.normalizeMarkdownParagraphBreaks(processed)
        .components(separatedBy: "\n\n")
        .map { ParagraphWithCitations(text: $0, chunkIndices: []) }
    } else {
      paragraphs = ParagraphCitationBuilder.buildParagraphs(
        content: processed, supports: groundingSupports, sourcesCount: sources.count,
        offsets: offsets)
    }

    var blocks: [ReplyContentBlock] = []
    for para in paragraphs {
      let trimmed = para.text.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmed.isEmpty { continue }
      if Self.shouldSkipGeneratedImagePlaceholder(trimmed, in: content) { continue }
      // Sources render as a chip row under the paragraph they support — grounding supports
      // (Gemini) and in-text markers (Grok) alike — never as inline text. Code is left verbatim.
      var cited = para.chunkIndices.filter { $0 < sources.count }.map { sources[$0] }
      var prose = trimmed
      if CodeBlockExtractor.placeholderIndex(trimmed) == nil {
        let extracted = InlineCitationExtractor.extract(from: trimmed, knownSources: sources)
        prose = extracted.text.trimmingCharacters(in: .whitespacesAndNewlines)
        for source in extracted.sources where !cited.contains(source) { cited.append(source) }
      }
      if !prose.isEmpty {
        blocks.append(contentsOf: classify(prose, codeBlocks: codeBlocks, options: options))
      }
      if !cited.isEmpty { blocks.append(.sources(cited)) }
    }
    // Strip markers in the fallback too: a message whose only marker failed to decode would
    // otherwise dump the raw multi-MB base64 into the UI as text.
    return blocks.isEmpty
      ? [.text(AttributedString(GeminiAPIClient.stripImageMarkers(content)))]
      : blocks
  }

  /// Splits a paragraph that has non-bullet text followed by bullet lines.
  /// Returns (textPart, bulletPart) if found; nil otherwise.
  private static func splitHeadingAndBullets(_ trimmed: String) -> (String, String)? {
    let lines = trimmed.components(separatedBy: "\n")
    guard lines.count >= 2 else { return nil }
    // Find the first bullet line
    guard let bulletStart = lines.firstIndex(where: { MarkdownParsing.parseBullet($0.trimmingCharacters(in: .whitespaces)) != nil }) else { return nil }
    guard bulletStart > 0 else { return nil }
    let headingPart = lines[0..<bulletStart].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    let bulletPart = lines[bulletStart...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !headingPart.isEmpty, !bulletPart.isEmpty else { return nil }
    return (headingPart, bulletPart)
  }

  private static func looksLikeStructuredAnswer(_ code: String) -> Bool {
    let lines = code.components(separatedBy: "\n")
    let headingCount = lines.filter { $0.hasPrefix("#") }.count
    return headingCount >= 2
  }

  /// Hides the internal `[generated image]` placeholder in the UI when the message still
  /// carries a renderable ⟦GEMINI_IMG:…⟧ marker (model echo from API history, or its own paragraph).
  private static func shouldSkipGeneratedImagePlaceholder(_ trimmed: String, in content: String) -> Bool {
    GeminiAPIClient.isGeneratedImagePlaceholder(trimmed)
      && GeminiAPIClient.containsImageMarker(in: content)
  }

  /// One ordered piece of a paragraph that mixes ⟦GEMINI_IMG:…⟧ markers with prose.
  private enum ImageMarkerPiece {
    case image(NSImage)
    case text(String)
  }

  /// Decoded marker images keyed by marker hash. While the post-image narration streams,
  /// every token invalidates the segment cache and re-parses the paragraph — without this,
  /// each re-parse base64-decodes the multi-MB marker and re-inits an NSImage on the main
  /// thread, per token.
  private static let markerImageCache = NSCache<NSString, NSImage>()

  /// Order-preserving split of a paragraph containing ⟦GEMINI_IMG:…⟧ markers. Streaming can
  /// glue the model's narration directly onto a marker (`…⟧Ich habe…`), so markers must be
  /// recognized anywhere in a paragraph — not only when they make up the whole paragraph.
  /// Returns nil when the paragraph has no marker (caller falls through to normal handling).
  /// A marker whose base64 fails to decode is dropped (logged) rather than dumped as raw text.
  private static func splitImageMarkerPieces(_ trimmed: String) -> [ImageMarkerPiece]? {
    guard GeminiAPIClient.containsImageMarker(in: trimmed) else { return nil }
    var pieces: [ImageMarkerPiece] = []
    GeminiAPIClient.walkImageMarkers(
      trimmed,
      onText: { segment in
        let before = segment.trimmingCharacters(in: .whitespacesAndNewlines)
        if !before.isEmpty, !GeminiAPIClient.isGeneratedImagePlaceholder(before) {
          pieces.append(.text(before))
        }
      },
      onMarker: { markerSegment in
        let key = "\(markerSegment.count)_\(markerSegment.hashValue)" as NSString
        if let cached = markerImageCache.object(forKey: key) {
          pieces.append(.image(cached))
        } else if let data = GeminiAPIClient.decodeImageMarkerData(String(markerSegment)),
                  let image = NSImage(data: data) {
          markerImageCache.setObject(image, forKey: key)
          pieces.append(.image(image))
        } else {
          DebugLogger.logWarning("BLOCKS: image marker failed base64 decode (\(markerSegment.count) chars)")
        }
      },
      onUnterminatedMarker: { trailing in
        // Unterminated marker (e.g. truncated stream) — drop it instead of dumping base64.
        DebugLogger.logWarning("BLOCKS: dropped unterminated image marker (\(trailing.count) chars)")
      }
    )
    return pieces
  }

  /// Parses a paragraph block that consists entirely of bullet/numbered-list lines.
  /// Returns individual attributed strings for each bullet item, or nil if not a bullet block.
  private static func parseBulletItems(_ trimmed: String) -> [ReplyListItem]? {
    // Group indented continuation lines under the previous bullet so multi-line list items
    // (a common pattern in numbered lists like `1. **Heading:**\n   continuation`) are
    // rendered as a single bullet instead of being rejected by an all-or-nothing check.
    let rawLines = trimmed.components(separatedBy: .newlines)
    var groups: [(parsed: MarkdownParsing.ParsedListLine, text: String)] = []
    for line in rawLines {
      let trimmedLine = line.trimmingCharacters(in: .whitespaces)
      if trimmedLine.isEmpty { continue }
      if let parsed = MarkdownParsing.parseListLine(line) {
        groups.append((parsed, parsed.content))
      } else if let first = line.first, first.isWhitespace {
        if groups.isEmpty { return nil }
        groups[groups.count - 1].text += " " + trimmedLine
      } else {
        return nil
      }
    }
    guard !groups.isEmpty else { return nil }
    let levels = MarkdownParsing.listLevels(forIndents: groups.map { $0.parsed.indent })
    let opts = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
    return groups.enumerated().map { index, group in
      let rawContent = group.text.trimmingCharacters(in: .whitespaces)
      let content = MarkdownParsing.renderLatexToUnicode(rawContent)
      var contentAttr = MarkdownParsing.inlineAttributedString(content, options: opts)
      contentAttr.font = ChatTheme.bodyFont(size: ChatTheme.bodyFontSize, weight: .regular)
      return ReplyListItem(content: contentAttr, ordinal: group.parsed.ordinal, level: levels[index])
    }
  }

  private static func buildSingleParagraphAttributed(
    _ trimmed: String,
    options: AttributedString.MarkdownParsingOptions
  ) -> AttributedString {
    if MarkdownParsing.isSeparatorParagraph(trimmed) {
      var lineAttr = AttributedString(MarkdownParsing.separatorLineContent)
      lineAttr.foregroundColor = ChatTheme.primaryText.opacity(0.4)
      return lineAttr
    }
    if let (level, title) = MarkdownParsing.parseATXHeading(trimmed) {
      let parts = trimmed.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
      let bodyPart = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines) : ""
      var headingAttr = MarkdownParsing.inlineAttributedString(title, options: options)
      headingAttr.font = MarkdownParsing.fontForHeadingLevel(level, baseSize: ChatTheme.bodyFontSize)
      let headingMetrics = MarkdownParsing.nsHeadingMetrics(level, baseSize: ChatTheme.bodyFontSize)
      headingAttr[ProseFontHint.self] = ProseFontMetrics(size: headingMetrics.size, weight: headingMetrics.weight.rawValue)
      if !bodyPart.isEmpty {
        headingAttr.append(AttributedString("\n\n"))
        // Same per-line path as a paragraph without a leading heading, so a later
        // `### B` in the body gets heading metrics instead of showing literally.
        headingAttr.append(buildLineByLineAttributed(bodyPart, options: options))
      }
      return headingAttr
    }
    // Bullet lists are now handled at the block level, not here.
    return buildLineByLineAttributed(trimmed, options: options)
  }

  /// `.full` markdown turns a single newline into a space and concatenates block
  /// elements, so "Hi\nthere" renders as "Hi there" and a heading between two lines
  /// is glued on ("plan:Step oneDo the thing."). Parse each line as inline markdown
  /// and keep the newline; an ATX heading on its own line still gets heading metrics,
  /// and a leading `> ` quote marker is dropped (inline parsing would show it literally).
  private static func buildLineByLineAttributed(
    _ text: String,
    options: AttributedString.MarkdownParsingOptions
  ) -> AttributedString {
    let latexProcessed = MarkdownParsing.renderLatexToUnicode(text)
    var attr = AttributedString()
    let lines = latexProcessed.components(separatedBy: "\n")
    for (index, line) in lines.enumerated() {
      if index > 0 {
        var breakAttr = AttributedString("\n")
        breakAttr.font = ChatTheme.bodyFont(size: ChatTheme.bodyFontSize)
        attr.append(breakAttr)
      }
      let trimmedLine = line.trimmingCharacters(in: .whitespaces)
      if let (level, title) = MarkdownParsing.parseATXHeading(trimmedLine) {
        var headingAttr = (try? AttributedString(markdown: title, options: options)) ?? AttributedString(title)
        headingAttr.font = MarkdownParsing.fontForHeadingLevel(level, baseSize: ChatTheme.bodyFontSize)
        let headingMetrics = MarkdownParsing.nsHeadingMetrics(level, baseSize: ChatTheme.bodyFontSize)
        headingAttr[ProseFontHint.self] = ProseFontMetrics(size: headingMetrics.size, weight: headingMetrics.weight.rawValue)
        attr.append(headingAttr)
      } else {
        var content = line
        if trimmedLine.hasPrefix(">") {
          content = String(trimmedLine.drop(while: { $0 == ">" || $0 == " " }))
        }
        var lineAttr = (try? AttributedString(markdown: content, options: options)) ?? AttributedString(content)
        lineAttr.font = ChatTheme.bodyFont(size: ChatTheme.bodyFontSize)
        attr.append(lineAttr)
      }
    }
    return attr
  }
}

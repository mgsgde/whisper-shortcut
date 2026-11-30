import Foundation

/// Accumulates one Gemini streaming round's model turn so it can be echoed back verbatim.
///
/// Gemini 3 rejects the next request (HTTP 400) when a function-call part is rebuilt from name and
/// args alone: parallel calls carry an `id`, and a `thoughtSignature` may sit on its own text part.
/// Chunks are fed in arrival order. Thought summaries (`"thought": true`) are dropped. Everything
/// else is kept, with two folds: consecutive plain text is merged, and a function call Gemini
/// resends later replaces the earlier copy instead of being appended again.
struct GeminiModelTurnAccumulator {
  private(set) var echoParts: [[String: Any]] = []

  /// Function-call parts in echo order. Replacements stay where the first copy was.
  var functionCallParts: [[String: Any]] {
    echoParts.filter(Self.isFunctionCall)
  }

  /// Index of a plain-text part that a following text fragment may still append to.
  /// A text part that carries a signature closes the run; the next text starts a new part.
  private var openTextIndex: Int?

  mutating func feed(parts: [[String: Any]]) {
    let previousCallIndices = functionCallEchoIndices()
    var ordinal = 0
    var sawCall = false
    var allWithoutID = true
    for part in parts {
      if Self.isThoughtSummary(part) { continue }
      if Self.isFunctionCall(part) {
        sawCall = true
        openTextIndex = nil
        feedFunctionCall(part, ordinal: ordinal, previousCallIndices: previousCallIndices, allWithoutID: &allWithoutID)
        ordinal += 1
        continue
      }
      if Self.isPlainText(part) {
        feedText(part)
        continue
      }
      openTextIndex = nil
      echoParts.append(part)
    }
    // An id-less chunk is a snapshot of the call list (the pre-id behaviour): a shorter snapshot
    // drops calls that were not resent. Chunks that carry ids update matching calls in place and
    // leave the others, because a later chunk may resend only one of them.
    if sawCall && allWithoutID && ordinal < previousCallIndices.count {
      let dropped = previousCallIndices[ordinal...]
      for idx in dropped.reversed() {
        echoParts.remove(at: idx)
      }
      if let open = openTextIndex {
        let removedBefore = dropped.filter { $0 < open }.count
        openTextIndex = open - removedBefore
      }
    }
  }

  /// Kind and flags only, never text or arguments.
  /// `text(sig)`, `functionCall:gmail_search(id,sig)`, `toolCall`.
  static func logSummary(of parts: [[String: Any]]) -> String {
    parts.map(partLabel).joined(separator: ", ")
  }

  static func isFunctionCall(_ part: [String: Any]) -> Bool {
    part["functionCall"] != nil || part["function_call"] != nil
  }

  /// `id` Gemini puts on the functionCall object, or on the part itself.
  static func functionCallID(in part: [String: Any]) -> String? {
    if let id = nonEmptyString(part["id"]) { return id }
    let call = (part["functionCall"] as? [String: Any]) ?? (part["function_call"] as? [String: Any])
    return nonEmptyString(call?["id"])
  }

  static func signature(of part: [String: Any]) -> String? {
    nonEmptyString(part["thoughtSignature"]) ?? nonEmptyString(part["thought_signature"])
  }

  // MARK: - Feeding

  private mutating func feedFunctionCall(
    _ part: [String: Any],
    ordinal: Int,
    previousCallIndices: [Int],
    allWithoutID: inout Bool
  ) {
    if let id = Self.functionCallID(in: part) {
      allWithoutID = false
      if let idx = echoParts.firstIndex(where: { Self.isFunctionCall($0) && Self.functionCallID(in: $0) == id }) {
        echoParts[idx] = Self.mergingCall(old: echoParts[idx], new: part)
        return
      }
      echoParts.append(part)
      return
    }
    if ordinal < previousCallIndices.count {
      let idx = previousCallIndices[ordinal]
      echoParts[idx] = Self.mergingCall(old: echoParts[idx], new: part)
      return
    }
    echoParts.append(part)
  }

  private mutating func feedText(_ part: [String: Any]) {
    // A signature that arrives on its own empty text part belongs to that part. Moving it onto
    // a function call is what attached a foreign signature to a parallel call.
    if Self.isSignatureOnlyText(part) {
      openTextIndex = nil
      echoParts.append(part)
      return
    }
    let text = part["text"] as? String ?? ""
    if text.isEmpty { return }
    if let idx = openTextIndex {
      var merged = echoParts[idx]
      merged["text"] = (merged["text"] as? String ?? "") + text
      if let sig = Self.signature(of: part) {
        merged.removeValue(forKey: "thoughtSignature")
        merged.removeValue(forKey: "thought_signature")
        merged[Self.signatureKey(in: part)] = sig
      }
      echoParts[idx] = merged
      if Self.signature(of: part) != nil { openTextIndex = nil }
      return
    }
    var stored: [String: Any] = ["text": text]
    if let sig = Self.signature(of: part) {
      stored[Self.signatureKey(in: part)] = sig
    }
    echoParts.append(stored)
    openTextIndex = Self.signature(of: part) == nil ? echoParts.count - 1 : nil
  }

  private func functionCallEchoIndices() -> [Int] {
    echoParts.indices.filter { Self.isFunctionCall(echoParts[$0]) }
  }

  // MARK: - Part shapes

  /// The new call wins, except a signature or id only the earlier copy had is kept.
  private static func mergingCall(old: [String: Any], new: [String: Any]) -> [String: Any] {
    var merged = new
    if signature(of: merged) == nil {
      if let sig = nonEmptyString(old["thoughtSignature"]) {
        merged["thoughtSignature"] = sig
      } else if let sig = nonEmptyString(old["thought_signature"]) {
        merged["thought_signature"] = sig
      }
    }
    if nonEmptyString(merged["id"]) == nil, let id = nonEmptyString(old["id"]) {
      merged["id"] = id
    }
    let newKey = merged["functionCall"] != nil ? "functionCall" : "function_call"
    if var call = merged[newKey] as? [String: Any], nonEmptyString(call["id"]) == nil {
      let oldCall = (old["functionCall"] as? [String: Any]) ?? (old["function_call"] as? [String: Any])
      if let id = nonEmptyString(oldCall?["id"]) {
        call["id"] = id
        merged[newKey] = call
      }
    }
    return merged
  }

  private static func isThoughtSummary(_ part: [String: Any]) -> Bool {
    part["thought"] as? Bool == true
  }

  private static func isPlainText(_ part: [String: Any]) -> Bool {
    guard !part.isEmpty else { return false }
    let allowed: Set<String> = ["text", "thoughtSignature", "thought_signature"]
    guard part.keys.allSatisfy({ allowed.contains($0) }) else { return false }
    return part["text"] != nil || signature(of: part) != nil
  }

  private static func isSignatureOnlyText(_ part: [String: Any]) -> Bool {
    guard isPlainText(part), signature(of: part) != nil else { return false }
    let text = part["text"] as? String ?? ""
    return text.isEmpty
  }

  private static func signatureKey(in part: [String: Any]) -> String {
    nonEmptyString(part["thought_signature"]) != nil && nonEmptyString(part["thoughtSignature"]) == nil
      ? "thought_signature" : "thoughtSignature"
  }

  private static func nonEmptyString(_ value: Any?) -> String? {
    guard let string = value as? String, !string.isEmpty else { return nil }
    return string
  }

  private static func partLabel(_ part: [String: Any]) -> String {
    if isFunctionCall(part) {
      let call = (part["functionCall"] as? [String: Any]) ?? (part["function_call"] as? [String: Any]) ?? [:]
      let name = call["name"] as? String ?? ""
      let head = name.isEmpty ? "functionCall" : "functionCall:\(name)"
      return head + callFlags(part)
    }
    let kind: String
    if part["text"] != nil || signature(of: part) != nil {
      kind = "text"
    } else if part["toolCall"] != nil || part["tool_call"] != nil {
      kind = "toolCall"
    } else if part["toolResponse"] != nil || part["tool_response"] != nil {
      kind = "toolResponse"
    } else if part["executableCode"] != nil || part["executable_code"] != nil {
      kind = "executableCode"
    } else if part["codeExecutionResult"] != nil || part["code_execution_result"] != nil {
      kind = "codeExecutionResult"
    } else if part["functionResponse"] != nil || part["function_response"] != nil {
      kind = "functionResponse"
    } else {
      kind = part.keys.sorted().first {
        $0 != "thoughtSignature" && $0 != "thought_signature" && $0 != "thought"
      } ?? "part"
    }
    if kind == "text" {
      return signature(of: part) != nil ? "text(sig)" : "text"
    }
    return signature(of: part) != nil ? "\(kind)(sig)" : kind
  }

  private static func callFlags(_ part: [String: Any]) -> String {
    var items: [String] = []
    if functionCallID(in: part) != nil { items.append("id") }
    if signature(of: part) != nil { items.append("sig") }
    return items.isEmpty ? "" : "(\(items.joined(separator: ",")))"
  }
}

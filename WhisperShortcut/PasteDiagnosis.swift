import AppKit
import Foundation

/// The last dictation paste, kept in memory for problem reports. No dictated text.
enum LastPasteOutcome {
  enum Kind: String {
    case pasted
    case clipboardFallback = "clipboard-fallback"
  }

  struct Record: Equatable {
    var targetBundleId: String?
    var kind: Kind
    var at: Date
  }

  private static let lock = NSLock()
  private static var latest: Record?

  static func note(targetBundleId: String?, kind: Kind, at: Date = Date()) {
    let record = Record(targetBundleId: targetBundleId, kind: kind, at: at)
    lock.lock()
    latest = record
    lock.unlock()
  }

  static func current() -> Record? {
    lock.lock()
    defer { lock.unlock() }
    return latest
  }
}

/// Facts about paste delivery for a problem report. No user text.
enum PasteDiagnosis {
  static let untrustedHint =
    "macOS lists the app but does not grant it: remove the entry with − in Privacy & Security → Accessibility and add it again."

  static func section(bundle: Bundle = .main, trusted: Bool? = nil) -> String {
    let id = bundle.bundleIdentifier ?? "unknown"
    let version = bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? AppConstants.appVersion
    let build = bundle.infoDictionary?["CFBundleVersion"] as? String ?? AppConstants.appBuildNumber
    let isTrusted = trusted ?? AXIsProcessTrusted()
    var lines = [
      "## Paste",
      "accessibility_trusted: \(isTrusted)",
      "bundle_path: \(bundle.bundlePath)",
      "bundle_id: \(id)",
      "version: \(version) (\(build))",
    ]
    if let record = LastPasteOutcome.current() {
      lines.append("last_outcome: \(record.kind.rawValue)")
      lines.append("last_target_bundle_id: \(record.targetBundleId ?? "unknown")")
      lines.append("last_at: \(timestamp(record.at))")
    } else {
      lines.append("last_outcome: none")
    }
    if !isTrusted {
      lines.append(untrustedHint)
    }
    return lines.joined(separator: "\n")
  }

  private static func timestamp(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.string(from: date)
  }
}

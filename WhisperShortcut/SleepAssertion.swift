import Foundation

/// Keeps the Mac from idle-sleeping while audio is being recorded. The display may still sleep.
///
/// Meeting and dictation each hold their own token, so ending one does not release the other.
/// `begin` and `end` are idempotent: a second begin does not stack, and end with nothing held
/// does nothing.
enum SleepAssertion {
  enum Key: String {
    case meeting
    case dictation
  }

  private static let lock = NSLock()
  private static var tokens: [Key: NSObjectProtocol] = [:]

  static func begin(_ key: Key) {
    lock.lock()
    defer { lock.unlock() }
    guard tokens[key] == nil else { return }
    let token = ProcessInfo.processInfo.beginActivity(
      options: [.idleSystemSleepDisabled, .userInitiated],
      reason: "WhisperShortcut recording")
    tokens[key] = token
    DebugLogger.log("SLEEP: begin \(key.rawValue)")
  }

  static func end(_ key: Key) {
    lock.lock()
    let token = tokens.removeValue(forKey: key)
    lock.unlock()
    guard let token else { return }
    ProcessInfo.processInfo.endActivity(token)
    DebugLogger.log("SLEEP: end \(key.rawValue)")
  }
}

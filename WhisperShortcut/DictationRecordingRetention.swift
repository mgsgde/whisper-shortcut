import AppKit
import Foundation

/// Which finished recordings must stay on disk after their job ended.
///
/// One slot for the status menu ("Transcribe Cancelled Recording"), plus every recording whose error
/// popup still shows Retry: a newer failure or cancel takes the slot, but may not delete the audio
/// behind a button the user can still press.
struct RetainedRecordings {
  private(set) var latest: URL?
  /// Open popups per recording; the same one can fail again from the menu while its first popup is up.
  private var retryPopups: [URL: Int] = [:]

  var all: Set<URL> { Set(retryPopups.keys).union([latest].compactMap { $0 }) }

  func contains(_ url: URL) -> Bool { url == latest || retryPopups[url] != nil }

  /// Gives `url` the slot. Returns the recording it replaced when nothing refers to that any more.
  mutating func retain(_ url: URL) -> URL? {
    let previous = latest
    latest = url
    guard let previous, !contains(previous) else { return nil }
    return previous
  }

  /// Empties the slot when the pipeline takes `url` over again.
  mutating func release(_ url: URL) {
    if latest == url { latest = nil }
  }

  mutating func retryPopupOpened(for url: URL) { retryPopups[url, default: 0] += 1 }

  /// Returns true when nothing refers to `url` any more.
  mutating func retryPopupClosed(for url: URL) -> Bool {
    let open = (retryPopups[url] ?? 0) - 1
    retryPopups[url] = open > 0 ? open : nil
    return !contains(url)
  }
}

/// Deletes dictation recordings no process can reach any more (crash, force quit).
enum LeftoverDictationRecordings {
  /// The names `AudioRecorder` and `ChunkedDictateRecorder` give their files, with the start time in
  /// it. Meeting audio is `live_meeting_…`; anything else in the folder is not ours to delete.
  static func startTime(ofFileNamed name: String) -> TimeInterval? {
    guard let match = name.wholeMatch(of: /recording_(\d{9,}(?:\.\d+)?)(?:_chunk\d+|_merged)?\.wav/) else {
      return nil
    }
    return TimeInterval(match.1)
  }

  /// Returns how many files were deleted.
  static func remove(in directory: URL, startedBefore cutoff: Date) -> Int {
    let fm = FileManager.default
    let files = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
    return files.filter { file in
      guard let start = startTime(ofFileNamed: file.lastPathComponent),
        start < cutoff.timeIntervalSince1970
      else { return false }
      return (try? fm.removeItem(at: file)) != nil
    }.count
  }

  /// Only in this build's own sandbox container, which release and Dev do not share, and only while
  /// no other instance with the same bundle id (a sidecar, the App Store build) uses that container.
  static func removeFromOwnContainer(startedBefore cutoff: Date) {
    guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
      let bundleID = Bundle.main.bundleIdentifier,
      let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
      documents.path.contains("/Library/Containers/\(bundleID)/"),
      !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        .contains(where: { $0.processIdentifier != getpid() })
    else { return }
    let removed = remove(in: documents, startedBefore: cutoff)
    if removed > 0 { DebugLogger.log("AUDIO: Removed \(removed) leftover dictation recording(s)") }
  }
}

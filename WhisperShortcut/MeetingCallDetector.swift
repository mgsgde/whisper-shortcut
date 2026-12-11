//
//  MeetingCallDetector.swift
//  WhisperShortcut
//
//  When Zoom, Teams, Webex, FaceTime, Slack, Discord or a browser holds the microphone, offer to
//  start Live Meeting. The decision is a pure state machine (`MeetingCallDetectorCore`); CoreAudio
//  process objects (macOS 14.2+, no extra permission) only supply who is on the input.
//

import CoreAudio
import Foundation

/// Call apps we offer to transcribe. Anything else (WhatsApp, a dictation app, this app) is ignored.
enum MeetingCallApps {
  /// Prefix of a bundle id, and the name the hint shows. Longest matching prefix wins, so
  /// `com.google.Chrome.helper` is Chrome and `com.microsoft.teams2` is Teams.
  static let knownApps: [(prefix: String, displayName: String)] = [
    ("us.zoom.xos", "Zoom"),
    ("com.microsoft.teams2", "Teams"),
    ("com.microsoft.teams", "Teams"),
    ("com.cisco.webexmeetingsapp", "Webex"),
    ("com.webex.meetingmanager", "Webex"),
    ("Cisco-Systems.Spark", "Webex"),
    ("com.apple.FaceTime", "FaceTime"),
    ("com.apple.avconferenced", "FaceTime"),
    ("com.tinyspeck.slackmacgap", "Slack"),
    ("com.hnc.Discord", "Discord"),
    ("com.google.Chrome", "Browser"),
    ("company.thebrowser.Browser", "Browser"),
    ("com.apple.Safari", "Browser"),
    ("com.apple.WebKit.GPU", "Browser"),
    ("com.apple.WebKit", "Browser"),
    ("com.microsoft.edgemac", "Browser"),
    ("com.brave.Browser", "Browser"),
    ("org.mozilla.firefox", "Browser"),
    ("com.vivaldi.Vivaldi", "Browser"),
    ("com.operasoftware.Opera", "Browser"),
  ]

  /// Case-insensitive prefix match. Helpers (`com.google.Chrome.helper`) match their parent.
  static func displayName(forBundleID id: String) -> String? {
    let lowered = id.lowercased()
    let matches = knownApps.filter { lowered.hasPrefix($0.prefix.lowercased()) }
    return matches.max(by: { $0.prefix.count < $1.prefix.count })?.displayName
  }
}

/// One prompt per call: eight seconds of microphone use, then silence until the app has been off
/// the mic for a minute (mute, unmute and device switches inside that minute stay one call).
struct MeetingCallDetectorCore {
  static let sustainSeconds: TimeInterval = 8
  static let releaseSeconds: TimeInterval = 60

  private struct Entry {
    var firstSeen: Date
    var lastSeen: Date
    var prompted: Bool
  }

  private var entries: [String: Entry] = [:]

  /// Display name to prompt for, or nil. At most one name: the one that has been on the mic longest.
  /// `suppressed` (a meeting is already running, or the app is busy) marks every app currently on
  /// the mic as prompted, so stopping a meeting mid-call does not offer again for that call.
  mutating func update(now: Date, micBundleIDs: [String], suppressed: Bool) -> String? {
    let active = Set(micBundleIDs.compactMap { MeetingCallApps.displayName(forBundleID: $0) })

    for name in active {
      if var entry = entries[name], now.timeIntervalSince(entry.lastSeen) < Self.releaseSeconds {
        entry.lastSeen = now
        entries[name] = entry
      } else {
        // First sighting, or the previous call already ended (off the mic for a minute).
        entries[name] = Entry(firstSeen: now, lastSeen: now, prompted: false)
      }
    }

    for name in entries.keys where !active.contains(name) {
      if let entry = entries[name], now.timeIntervalSince(entry.lastSeen) >= Self.releaseSeconds {
        entries.removeValue(forKey: name)
      }
    }

    if suppressed {
      for name in active {
        entries[name]?.prompted = true
      }
      return nil
    }

    let ready = active.compactMap { name -> (name: String, firstSeen: Date)? in
      guard let entry = entries[name], !entry.prompted else { return nil }
      guard now.timeIntervalSince(entry.firstSeen) >= Self.sustainSeconds else { return nil }
      return (name, entry.firstSeen)
    }
    guard let chosen = ready.min(by: { lhs, rhs in
      if lhs.firstSeen != rhs.firstSeen { return lhs.firstSeen < rhs.firstSeen }
      return lhs.name < rhs.name
    }) else { return nil }

    entries[chosen.name]?.prompted = true
    return chosen.name
  }
}

/// Polls CoreAudio every two seconds and reports a call app that has held the microphone.
@MainActor
final class MeetingCallMonitor {
  private let isSuppressed: () -> Bool
  private let onDetect: @MainActor (String) -> Void
  private var timer: Timer?
  private var core = MeetingCallDetectorCore()
  /// Bundle ids already logged, so a call does not produce a line every tick.
  private var loggedBundleIDs: Set<String> = []

  init(isSuppressed: @escaping () -> Bool, onDetect: @escaping @MainActor (String) -> Void) {
    self.isSuppressed = isSuppressed
    self.onDetect = onDetect
  }

  /// Idempotent. The timer is on the main run loop, including while a menu is tracking.
  func start() {
    guard timer == nil else { return }
    let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.tick() }
    }
    RunLoop.main.add(timer, forMode: .common)
    self.timer = timer
  }

  func stop() {
    timer?.invalidate()
    timer = nil
  }

  deinit {
    timer?.invalidate()
  }

  private func tick() {
    guard MeetingPreferences.meetingCallDetectionEnabled else {
      core = MeetingCallDetectorCore()
      return
    }
    let ids = Self.micBundleIDs()
    for id in ids where loggedBundleIDs.insert(id).inserted {
      let name = MeetingCallApps.displayName(forBundleID: id) ?? "ignored"
      DebugLogger.log("MEETING-CALL: mic in use by \(id) -> \(name)")
    }
    if let name = core.update(now: Date(), micBundleIDs: ids, suppressed: isSuppressed()) {
      onDetect(name)
    }
  }

  /// Bundle ids of other processes running input on the default device. Empty when that device
  /// is idle: reading the process list only matters while something is actually capturing.
  private static func micBundleIDs() -> [String] {
    guard defaultInputIsRunningSomewhere() else { return [] }
    guard let processes = readProcessObjectList() else { return [] }
    let ownPID = ProcessInfo.processInfo.processIdentifier
    var ids: [String] = []
    for process in processes {
      guard let pid = readPID(process), pid != ownPID else { continue }
      guard isRunningInput(process) else { continue }
      guard let bundleID = readBundleID(process), !bundleID.isEmpty else { continue }
      ids.append(bundleID)
    }
    return ids
  }

  private static func defaultInputIsRunningSomewhere() -> Bool {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDefaultInputDevice,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
    var deviceID = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    let status = AudioObjectGetPropertyData(
      AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID)
    guard status == noErr, deviceID != kAudioObjectUnknown else { return false }
    guard let running = readUInt32(deviceID, selector: kAudioDevicePropertyDeviceIsRunningSomewhere) else {
      return false
    }
    return running != 0
  }

  /// Same read as `SystemAudioCapture.readProcessObjectList`. Kept here so that file stays put.
  private static func readProcessObjectList() -> [AudioObjectID]? {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyProcessObjectList,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard
      AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size)
        == noErr, size > 0
    else {
      return nil
    }
    let count = Int(size) / MemoryLayout<AudioObjectID>.size
    var ids = [AudioObjectID](repeating: AudioObjectID(kAudioObjectUnknown), count: count)
    var mutableSize = size
    let status = ids.withUnsafeMutableBufferPointer { buffer -> OSStatus in
      guard let base = buffer.baseAddress else { return kAudio_ParamError }
      return AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &mutableSize, base)
    }
    guard status == noErr else { return nil }
    return ids
  }

  private static func readPID(_ processID: AudioObjectID) -> pid_t? {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioProcessPropertyPID,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
    guard AudioObjectHasProperty(processID, &address) else { return nil }
    var value: pid_t = 0
    var size = UInt32(MemoryLayout<pid_t>.size)
    let status = AudioObjectGetPropertyData(processID, &address, 0, nil, &size, &value)
    guard status == noErr else { return nil }
    return value
  }

  private static func isRunningInput(_ processID: AudioObjectID) -> Bool {
    guard let value = readUInt32(processID, selector: kAudioProcessPropertyIsRunningInput) else {
      return false
    }
    return value != 0
  }

  private static func readBundleID(_ processID: AudioObjectID) -> String? {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioProcessPropertyBundleID,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
    guard AudioObjectHasProperty(processID, &address) else { return nil }
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    let status = AudioObjectGetPropertyData(processID, &address, 0, nil, &size, &value)
    guard status == noErr, let value else { return nil }
    return value.takeRetainedValue() as String
  }

  private static func readUInt32(
    _ objectID: AudioObjectID, selector: AudioObjectPropertySelector
  ) -> UInt32? {
    var address = AudioObjectPropertyAddress(
      mSelector: selector,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
    guard AudioObjectHasProperty(objectID, &address) else { return nil }
    var value: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    let status = AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &value)
    guard status == noErr else { return nil }
    return value
  }
}

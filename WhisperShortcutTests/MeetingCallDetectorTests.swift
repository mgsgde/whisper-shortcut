import Testing
import Foundation
@testable import WhisperShortcut_AppStore

@Suite("Meeting call detector")
struct MeetingCallDetectorTests {

  private let zoom = "us.zoom.xos"
  private let chrome = "com.google.Chrome"
  private let whatsApp = "net.whatsapp.WhatsApp"

  private func date(_ seconds: TimeInterval) -> Date {
    Date(timeIntervalSince1970: 1_700_000_000 + seconds)
  }

  @Test("Known call apps map to a hint name; everything else is ignored")
  func displayName() {
    #expect(MeetingCallApps.displayName(forBundleID: zoom) == "Zoom")
    #expect(MeetingCallApps.displayName(forBundleID: "US.ZOOM.XOS") == "Zoom")
    #expect(MeetingCallApps.displayName(forBundleID: "com.google.Chrome.helper") == "Browser")
    #expect(MeetingCallApps.displayName(forBundleID: whatsApp) == nil)
    #expect(MeetingCallApps.displayName(forBundleID: "com.magnusgoedde.whispershortcut") == nil)
    #expect(MeetingCallApps.displayName(forBundleID: "com.magnusgoedde.whispershortcut.dev") == nil)
    if let own = Bundle.main.bundleIdentifier {
      #expect(MeetingCallApps.displayName(forBundleID: own) == nil)
    }
    #expect(!MeetingCallApps.knownApps.isEmpty)
    for app in MeetingCallApps.knownApps {
      #expect(MeetingCallApps.displayName(forBundleID: app.prefix) == app.displayName)
    }
  }

  @Test("Call detection is on unless the user turns it off")
  func enabledByDefault() {
    #expect(SettingsDefaults.meetingCallDetectionEnabled)
    #expect(SettingsData().meetingCallDetectionEnabled)
  }

  @Test("A call is offered once, after eight seconds on the microphone")
  func promptsOnceAfterSustain() {
    var core = MeetingCallDetectorCore()
    #expect(core.update(now: date(0), micBundleIDs: [zoom], suppressed: false) == nil)
    #expect(core.update(now: date(7), micBundleIDs: [zoom], suppressed: false) == nil)
    #expect(core.update(now: date(8), micBundleIDs: [zoom], suppressed: false) == "Zoom")
    #expect(core.update(now: date(20), micBundleIDs: [zoom], suppressed: false) == nil)
  }

  @Test("An app that is not a call never prompts")
  func whatsAppNeverPrompts() {
    var core = MeetingCallDetectorCore()
    #expect(core.update(now: date(0), micBundleIDs: [whatsApp], suppressed: false) == nil)
    #expect(core.update(now: date(30), micBundleIDs: [whatsApp], suppressed: false) == nil)
  }

  @Test("A mute under a minute stays one call; a minute off the mic starts another")
  func releaseWindow() {
    var core = MeetingCallDetectorCore()
    #expect(core.update(now: date(0), micBundleIDs: [zoom], suppressed: false) == nil)
    #expect(core.update(now: date(8), micBundleIDs: [zoom], suppressed: false) == "Zoom")

    // 30s off the mic, then back: still the same call, no second prompt.
    #expect(core.update(now: date(38), micBundleIDs: [], suppressed: false) == nil)
    #expect(core.update(now: date(38), micBundleIDs: [zoom], suppressed: false) == nil)

    // 61s off the mic from the last time Zoom was seen (t=38), then 8s back: a new call.
    #expect(core.update(now: date(99), micBundleIDs: [], suppressed: false) == nil)
    #expect(core.update(now: date(99), micBundleIDs: [zoom], suppressed: false) == nil)
    #expect(core.update(now: date(107), micBundleIDs: [zoom], suppressed: false) == "Zoom")
  }

  @Test("While a meeting is running the call is not offered, including after it stops")
  func suppressedCallIsNotOfferedLater() {
    var core = MeetingCallDetectorCore()
    #expect(core.update(now: date(0), micBundleIDs: [zoom], suppressed: true) == nil)
    #expect(core.update(now: date(10), micBundleIDs: [zoom], suppressed: true) == nil)
    #expect(core.update(now: date(10), micBundleIDs: [zoom], suppressed: false) == nil)
    #expect(core.update(now: date(40), micBundleIDs: [zoom], suppressed: false) == nil)
  }

  @Test("Two calls: the one that has been on the mic longer is offered first")
  func longestRunningWins() {
    var core = MeetingCallDetectorCore()
    let t0 = date(0)
    #expect(core.update(now: t0, micBundleIDs: [chrome], suppressed: false) == nil)
    #expect(core.update(now: t0.addingTimeInterval(3), micBundleIDs: [chrome, zoom], suppressed: false) == nil)
    #expect(core.update(now: t0.addingTimeInterval(8), micBundleIDs: [chrome, zoom], suppressed: false) == "Browser")
    #expect(core.update(now: t0.addingTimeInterval(11), micBundleIDs: [chrome, zoom], suppressed: false) == "Zoom")
  }
}

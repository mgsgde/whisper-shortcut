import Cocoa
import SwiftUI

class SettingsWindowController: NSWindowController {

  // MARK: - Constants
  private enum Constants {
    // Responsive sizing based on Apple's HIG
    static let preferredWidth: CGFloat = 1100
    static let preferredHeight: CGFloat = 800

    // Size constraints following macOS patterns
    static let minWidth: CGFloat = 800
    static let minHeight: CGFloat = 600
    static let maxWidth: CGFloat = 1200
    static let maxHeight: CGFloat = 1000

    // Responsive percentages (more flexible than fixed)
    static let widthPercentage: CGFloat = 0.75  // 75% of screen width
    static let heightPercentage: CGFloat = 0.85  // 85% of screen height

    static var windowTitle: String { String(localized: "Settings", comment: "Settings window and menu item") }
    // v2: frames saved under "SettingsWindow" were stuck at the 800×632 minimum because the
    // hosting controller shrank the window to SwiftUI's fitting size; drop them once.
    static let frameAutosaveName = "SettingsWindow.v2"
  }

  /// Center only on first open. Recenter-on-every-show fights the autosaved frame
  /// and makes the window jump after the user positioned it.
  private var needsDefaultFrame: Bool = false
  private var resignActiveObserver: NSObjectProtocol?

  init() {
    // Create SwiftUI hosting window
    let settingsView = SettingsView()
    let hostingController = NSHostingController(rootView: settingsView)
    // Like the chat window: without this the hosting controller resizes the window to the
    // SwiftUI minimum, which then gets autosaved and every later open starts at 800×632.
    hostingController.sizingOptions = []

    // Calculate optimal window size using best practices
    let windowSize = Self.calculateOptimalWindowSize()

    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: windowSize.width, height: windowSize.height),
      styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered,
      defer: false
    )

    // Configure window following macOS best practices
    Self.configureWindow(window)
    window.contentViewController = hostingController
    window.setContentSize(windowSize)

    super.init(window: window)
    shouldCascadeWindows = false
    needsDefaultFrame = !Self.hasStoredFrame()
    window.delegate = self
    resignActiveObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.didResignActiveNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      self?.closeIfFocusLost(reason: "appResignedActive")
    }
  }

  deinit {
    if let resignActiveObserver {
      NotificationCenter.default.removeObserver(resignActiveObserver)
    }
  }

  required init?(coder: NSCoder) {
    super.init(coder: coder)
  }

  // MARK: - Best Practice Methods

  private static func calculateOptimalWindowSize() -> NSSize {
    guard let screen = NSScreen.main else {
      return NSSize(width: Constants.preferredWidth, height: Constants.preferredHeight)
    }

    // Get the screen's usable area (accounting for Dock, menu bar, etc.)
    let usableFrame = screen.visibleFrame

    // Calculate responsive size with fallbacks
    let responsiveWidth = min(
      max(usableFrame.width * Constants.widthPercentage, Constants.minWidth),
      Constants.maxWidth
    )

    let responsiveHeight = min(
      max(usableFrame.height * Constants.heightPercentage, Constants.minHeight),
      Constants.maxHeight
    )

    // Ensure window doesn't exceed screen bounds
    let finalWidth = min(responsiveWidth, usableFrame.width - 40)  // 20px margin on each side
    let finalHeight = min(responsiveHeight, usableFrame.height - 40)

    return NSSize(width: finalWidth, height: finalHeight)
  }

  private static func configureWindow(_ window: NSWindow) {
    // Set window properties following macOS best practices
    window.title = Constants.windowTitle
    window.center()
    window.level = .floating
    window.isMovableByWindowBackground = false

    // Same as chat window: show in current space (including fullscreen) so opening from fullscreen does not switch spaces.
    window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .participatesInCycle]

    // Set size constraints with reasonable limits
    window.contentMinSize = NSSize(width: Constants.minWidth, height: Constants.minHeight)
    window.contentMaxSize = NSSize(width: Constants.maxWidth, height: Constants.maxHeight)

    // Enable window restoration (remembers position/size)
    window.setFrameAutosaveName(Constants.frameAutosaveName)
  }

  private static func hasStoredFrame() -> Bool {
    UserDefaults.standard.string(forKey: "NSWindow Frame \(Constants.frameAutosaveName)") != nil
  }

  func showWindow() {
    NSApp.activate(ignoringOtherApps: true)
    if needsDefaultFrame {
      window?.center()
      needsDefaultFrame = false
    }
    window?.makeKeyAndOrderFront(nil)
    // Third firing point for an armed review prompt, besides `menuWillOpen` and the chat
    // window. The App Store sheet needs a window to anchor to, and a dictation-only user may
    // open neither the menu nor chat — settings is the one window they do reach. The one-time
    // usage statistics notice goes first; one modal per focus event.
    Task { @MainActor in
      if UsageStatisticsNotice.shared.showIfDue() { return }
      ReviewPrompter.shared.showPendingPromptIfNeeded()
    }
  }
}

// MARK: - NSWindowDelegate
extension SettingsWindowController: NSWindowDelegate {
  func windowDidResignKey(_ notification: Notification) {
    closeIfFocusLost(reason: "resignKey")
  }

  /// Closes when the app or this window loses focus, unless a guard is active or the setting is off.
  private func closeIfFocusLost(reason: String) {
    if window?.isVisible != true { return }
    if NSApp.modalWindow != nil {
      DebugLogger.log("SETTINGS-WINDOW: skip: modal")
      return
    }
    // Don't close while an attached sheet (e.g. Send My Settings) is up — presenting a SwiftUI
    // .sheet resigns the parent's key status, and closing the parent here would take the sheet
    // with it or orphan it behind the window. Same guard as ChatWindowController.
    if window?.attachedSheet != nil {
      DebugLogger.log("SETTINGS-WINDOW: skip: sheet")
      return
    }
    let closeOnFocusLoss: Bool
    if UserDefaults.standard.object(forKey: UserDefaultsKeys.settingsCloseOnFocusLoss) != nil {
      closeOnFocusLoss = UserDefaults.standard.bool(forKey: UserDefaultsKeys.settingsCloseOnFocusLoss)
    } else {
      closeOnFocusLoss = SettingsDefaults.settingsCloseOnFocusLoss
    }
    if !closeOnFocusLoss { return }
    DebugLogger.log("SETTINGS-WINDOW: closing on focus loss (\(reason))")
    window?.close()
  }

  func windowWillClose(_ notification: Notification) {
    // For LSUIElement apps, no need to change activation policy
    // The app remains a menu bar app automatically
  }

  // Handle window resize events for better responsiveness
  func windowDidResize(_ notification: Notification) {
    // Could add additional logic here for dynamic content adjustment
  }

  // Ensure window stays within screen bounds
  func windowWillMove(_ notification: Notification) {
    // Could add logic to prevent window from moving off-screen
  }
}

//
//  MeetingCallHintWindow.swift
//  WhisperShortcut
//
//  The "call detected, transcribe it?" hint. Same look and spot as the recording pill (black
//  capsule, bottom center of the screen under the mouse), never takes focus, and goes away on
//  its own: a forgotten meeting start costs the whole transcript, a missed hint costs nothing.
//  Detection lives in `MeetingCallDetector`; this file only draws and times the hint.
//

import AppKit
import SwiftUI

@MainActor
enum MeetingCallHint {
  /// How long the hint stays when nobody touches it.
  static let displayDuration: TimeInterval = 15
  private static let bottomMargin: CGFloat = 24

  private static var panel: NSPanel?
  private static var hideWork: DispatchWorkItem?

  static var isVisible: Bool { panel != nil }

  /// Shows the hint for `appName` ("Zoom", "Teams", "Browser" …). `onStart` runs when the user
  /// clicks "Transcribe"; the hint closes first. A second call replaces the first.
  static func show(appName: String, onStart: @escaping () -> Void) {
    dismiss()
    let view = MeetingCallHintView(
      appName: appName,
      onStart: {
        dismiss()
        onStart()
      },
      onDismiss: { dismiss() })
    let hosting = NSHostingView(rootView: view)
    let size = hosting.fittingSize
    hosting.setFrameSize(size)

    let panel = HintPanel(
      contentRect: NSRect(origin: .zero, size: size),
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false)
    panel.contentView = hosting
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.level = .statusBar
    panel.hidesOnDeactivate = false
    panel.isReleasedWhenClosed = false
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

    let mouse = NSEvent.mouseLocation
    let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main
    if let visible = screen?.visibleFrame {
      panel.setFrameOrigin(NSPoint(x: visible.midX - size.width / 2, y: visible.minY + bottomMargin))
    }
    panel.alphaValue = 0
    panel.orderFrontRegardless()
    NSAnimationContext.runAnimationGroup { $0.duration = 0.18; panel.animator().alphaValue = 1 }
    Self.panel = panel

    let work = DispatchWorkItem { dismiss() }
    hideWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + displayDuration, execute: work)
    DebugLogger.log("MEETING-CALL: hint shown for \(appName)")
  }

  static func dismiss() {
    hideWork?.cancel()
    hideWork = nil
    guard let panel else { return }
    self.panel = nil
    NSAnimationContext.runAnimationGroup({ $0.duration = 0.15; panel.animator().alphaValue = 0 }) {
      panel.orderOut(nil)
    }
  }
}

/// Never key, never main: clicking the hint must not pull focus out of the call.
private final class HintPanel: NSPanel {
  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }
}

private struct MeetingCallHintView: View {
  let appName: String
  let onStart: () -> Void
  let onDismiss: () -> Void
  @State private var hoverStart = false
  @State private var hoverClose = false

  var body: some View {
    HStack(spacing: 10) {
      Circle()
        .fill(Color(red: 1.0, green: 0.27, blue: 0.23))
        .frame(width: 7, height: 7)
      Text("\(appName) call")
        .font(.system(size: 12, weight: .medium))
        .foregroundColor(.white.opacity(0.85))
        .lineLimit(1)
        .fixedSize()
      Button(action: onStart) {
        Text("Transcribe")
          .font(.system(size: 12, weight: .semibold))
          .foregroundColor(.white)
          .padding(.horizontal, 10)
          .padding(.vertical, 4)
          .background(Capsule().fill(Color.white.opacity(hoverStart ? 0.32 : 0.22)))
          .contentShape(Capsule())
      }
      .buttonStyle(.plain)
      .onHover { hoverStart = $0 }
      .help("Start Live Meeting transcription")
      Button(action: onDismiss) {
        Image(systemName: "xmark")
          .font(.system(size: 9, weight: .bold))
          .foregroundColor(.white.opacity(hoverClose ? 0.9 : 0.55))
          .frame(width: 18, height: 18)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .onHover { hoverClose = $0 }
      .help("Not for this call")
      .accessibilityLabel(Text("Dismiss"))
    }
    .padding(.leading, 12)
    .padding(.trailing, 6)
    .frame(height: 32)
    .background(Capsule().fill(Color.black.opacity(0.92)))
    .accessibilityElement(children: .contain)
    .accessibilityLabel(Text("\(appName) call detected"))
  }
}

import AVFoundation
import SwiftUI

/// Settings ▸ Dictate ▸ Microphone: which input Dictate, Dictate Prompt and Live Meeting record
/// from. "System default" follows macOS (Sound settings, Control Center) and is the default.
///
/// Always shown, also on a Mac with a single microphone. It used to hide there, and people who
/// came looking before plugging in their headset or SpeechMike concluded the app could not
/// choose a microphone at all (Martin's pilot, 2026-12-09). With one device a line says that
/// others appear here once connected. The menu bar has the same choice under "Microphone".
/// Includes its own trailing divider.
struct MicrophoneSection: View {
  @AppStorage(UserDefaultsKeys.selectedMicrophoneUID) private var selectedUID = ""
  /// Name of the chosen device when it was chosen, so a disconnected choice is still named
  /// ("SpeechMike III, not connected") instead of a raw CoreAudio UID.
  @AppStorage(UserDefaultsKeys.selectedMicrophoneName) private var selectedName = ""
  @State private var devices: [AudioInputDeviceCatalog.InputDevice] = []
  @State private var defaultDeviceName: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      content
      SpacedSectionDivider()
    }
    .onAppear { refresh(after: 0) }
    .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)) { _ in
      refresh(after: 0.3)
    }
    .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification)) { _ in
      refresh(after: 0.3)
    }
  }

  private var content: some View {
    VStack(alignment: .leading, spacing: SettingsConstants.internalSectionSpacing) {
      SectionHeader(
        title: "Microphone",
        systemImage: "mic",
        subtitle: "Which microphone Dictate and Live Meeting record from. System default follows the input chosen in macOS.",
        section: .dictationMicrophone
      )

      Picker("Microphone", selection: selection) {
        Text(systemDefaultLabel).tag("")
        Divider()
        ForEach(devices) { device in
          Text(verbatim: device.name).tag(device.uid)
        }
        if isChoiceMissing {
          Text("\(missingName) (not connected)").tag(selectedUID)
        }
      }
      .pickerStyle(.menu)
      .labelsHidden()
      .fixedSize()

      if devices.count < 2 && !isChoiceMissing {
        Text("Plug in a headset or dictation microphone and it appears here.")
          .font(.callout)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }

      if isChoiceMissing {
        SettingsCallout(
          symbol: "mic.slash",
          title: "\(missingName) is not connected",
          detail: "Recordings use the system default until it is plugged in again."
        ) {
          Button("Use System Default") { selection.wrappedValue = "" }
            .controlSize(.small)
        }
      }
    }
  }

  private var isChoiceMissing: Bool {
    !selectedUID.isEmpty && !devices.contains { $0.uid == selectedUID }
  }

  private var missingName: String {
    selectedName.isEmpty ? String(localized: "Selected microphone") : selectedName
  }

  /// "System default (MacBook Pro Microphone)": says what default means right now.
  private var systemDefaultLabel: String {
    guard let defaultDeviceName else { return String(localized: "System default") }
    return String(localized: "System default (\(defaultDeviceName))")
  }

  private var selection: Binding<String> {
    Binding(
      get: { selectedUID },
      set: { newValue in
        // Re-picking the "(not connected)" row matches no device and changes nothing.
        guard newValue.isEmpty || devices.contains(where: { $0.uid == newValue }) else { return }
        MicrophoneSelection.choose(devices.first { $0.uid == newValue })
      })
  }

  /// CoreAudio publishes the new device list a moment after AVCaptureDevice announces a
  /// plug-in, so notification-driven refreshes wait briefly before reading it.
  private func refresh(after delay: TimeInterval) {
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
      devices = AudioInputDeviceCatalog.availableDevices()
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
      defaultDeviceName = AudioInputDeviceCatalog.defaultInputDeviceName()
    }
  }
}

//
//  RecordingIndicatorWindow.swift
//  WhisperShortcut
//
//  A small floating pill at the bottom-center of the screen (Wispr-Flow style) that
//  accompanies the Dictate / Dictate Prompt lifecycle:
//    recording  → live audio-level bars with ✕ (discard) and ✓ (stop & process);
//                 Dictate Prompt grows the pill into a card: what the run acts on, quick
//                 actions, a text field, and the same controls as its footer
//    processing → spinner with ✕ (cancel)
//  and Read Aloud playback:
//    speaking   → ✕ (stop), ⏪ 10 s, ⏸/▶ (pause / resume), ⏩ 10 s, scrubber with elapsed / total,
//                 speed button (cycles 0.75×…2×) — ⏸ becomes a spinner while the next chunk is
//                 loading. While Read Aloud plays the pill takes key focus (non-activating):
//                 Space pause/resume, ←/→ 5 s, Esc stop; any other key is passed on to the app,
//                 and a click elsewhere hands focus back.
//  On success the pill hides immediately — the pasted/copied text itself is the
//  feedback, and lingering UI would cover whatever the user is working on.
//
//  Main-thread only (like PopupNotificationWindow). Visibility is driven by
//  MenuBarController's AppState transitions.
//

import AppKit
import ApplicationServices
import SwiftUI

// MARK: - Model

enum RecordingIndicatorPhase: Equatable {
  case recording
  case processing
  /// Read Aloud audio is playing (or paused). Transport controls live on the pill.
  case speaking
}

/// Who owns keyboard focus on the recording pill. Decided once, by
/// `RecordingIndicatorModel.keyOwner`; every focus claim and release asks it.
enum PillKeyOwner: Equatable {
  /// The Dictate Prompt quick-action card.
  case card
  /// The Read Aloud speaking pill (transport keys).
  case speakingPill
  case none
}

/// What ↩ does in the quick-action card right now. Decided once, by
/// `RecordingIndicatorModel.returnAction`; the key handler performs it, the field's submit falls
/// back to it, and the footer words it.
enum QuickActionReturn: Equatable {
  /// The template picker is open: ↩ takes the highlighted template and keeps recording.
  case chooseTemplate(Int)
  /// A template is bound and no picker is open (or nothing is typed or highlighted): ↩ stops and
  /// uses what was spoken.
  case stopAndProcess
  /// The field holds an instruction: ↩ runs it instead of the speech.
  case runTyped
  /// The highlighted entry runs.
  case runAction(Int)
  /// The card is not up; ↩ belongs to whoever is underneath.
  case notHandled
}

/// Dictate Prompt: screen context that went to the model with this request, beyond the voice and
/// the selection the user already knows about. The processing pill shows one symbol per member.
struct PromptContextSent: OptionSet, Equatable {
  let rawValue: Int
  /// The text of the field around the cursor ("Text um den Cursor").
  static let fieldText = PromptContextSent(rawValue: 1 << 0)
  /// An image of the front window ("Fensterbild").
  static let windowImage = PromptContextSent(rawValue: 1 << 1)

  /// Symbol and spoken/hover description for each member, in display order.
  var symbols: [(name: String, label: String)] {
    var result: [(name: String, label: String)] = []
    if contains(.fieldText) {
      result.append(("text.cursor", String(localized: "The text around the cursor was sent as context")))
    }
    if contains(.windowImage) {
      result.append(("macwindow", String(localized: "An image of the front window was sent as context")))
    }
    return result
  }
}

final class RecordingIndicatorModel: ObservableObject {
  static let barCount = 10

  @Published var phase: RecordingIndicatorPhase = .recording
  /// The status word next to the spinner / level bars. Names the mode ("Prompting", "Thinking")
  /// so Dictate and Dictate Prompt no longer both read "Listening"/"Transcribing".
  @Published var statusLabel = String(localized: "Listening")
  /// True from the shortcut press until the microphone is actually recording. The bars stay
  /// at rest and dim so the pill can appear before the first sample exists.
  @Published var isPending = false
  /// `.recording` only: the CoreAudio name of the input device this recording actually uses
  /// (the chosen mic when connected, else the macOS default). Shown dim in the pill so a wrong
  /// headset is visible the moment recording starts. nil hides the suffix.
  @Published var inputDeviceName: String?
  /// `.recording` only: nobody has spoken for a while (`RecordingSpeechWatch`). The status word
  /// becomes "Still recording" in orange, so a forgotten recording is noticed.
  @Published var showsStillRecording = false
  @Published var levels: [CGFloat] = Array(repeating: 0, count: RecordingIndicatorModel.barCount)
  /// `.speaking` only: whether playback is paused.
  @Published var isPaused = false
  /// `.speaking` only: the player ran out of audio and is waiting for the next synthesized chunk.
  @Published var isBuffering = false
  /// `.processing` only: how far on-device Read Aloud synthesis is (0…1) while it holds audio
  /// back to pre-buffer. nil shows the indeterminate spinner.
  @Published var processingProgress: Double?
  /// `.processing` only: screen context the running Dictate Prompt request carries.
  @Published var promptContext: PromptContextSent = []
  /// `.speaking` only: the rate currently applied to playback.
  @Published var speed: ReadAloudSpeed = SettingsDefaults.readAloudSpeed
  /// `.speaking` only: playhead, total length and received audio, in seconds of source audio.
  /// `duration` is an estimate until synthesis finishes; `received` bounds where a seek can land.
  @Published var position: TimeInterval = 0
  @Published var duration: TimeInterval = 0
  @Published var received: TimeInterval = 0
  /// `.speaking` only: the user is dragging the scrubber; progress updates leave the knob alone.
  @Published var scrubPosition: TimeInterval?
  /// Dictate Prompt: frequent instructions shown above the pill. Empty when the list is hidden.
  @Published var quickActions: [QuickAction] = []
  /// The highlighted entry; nil means the text field, so ↩ on an empty field uses the speech.
  /// Opens on the first entry when the last run picked one, else on the field.
  @Published var quickActionIndex: Int?
  @Published var quickActionsVisible = false
  /// Dictate Prompt: what the run will act on, shown in the card's header.
  @Published var quickActionContext: QuickActionContext = .reading
  /// Dictate Prompt: what the user typed into the field under the list. Non-empty text
  /// replaces the spoken instruction.
  @Published var typedPrompt = ""
  /// Dictate Prompt: name of the dictation template bound to the app the user is dictating into,
  /// nil when none is. Shown in the header while nothing is selected; Tab switches it on and off.
  @Published var templateName: String?
  /// Whether stopping applies `templateName`'s template. Starts on; Tab toggles it.
  @Published var templateEnabled = true
  /// The generic template shortcut with several templates: their names, in order (1–9).
  /// Empty when a template's own shortcut started the recording, or there is only one.
  @Published var templateChoices: [String] = []
  /// The highlighted choice; stopping applies it. Starts on the last-used template.
  @Published var templateChoiceIndex = 0
  /// Open until a digit, ↩ or a click picks a template, or Tab switches to Normal.
  @Published var templatePickerOpen = false

  /// The names the card lists right now. A selection closes the picker: selected text is never
  /// sent to a template, so there is nothing to choose.
  var visibleTemplateChoices: [String] {
    guard templatePickerOpen, templateChoices.count > 1 else { return [] }
    if case .selection = quickActionContext { return [] }
    return templateChoices
  }

  /// The one place that answers "what does ↩ do". Plain values in, so it is unit-testable.
  /// Order matters: the card being up, then a bound template (which hides the field, so it wins
  /// over anything typed or highlighted), then typed text, then the highlighted entry, else stop.
  /// An out-of-range `selectedIndex` counts as no highlight.
  static func returnAction(
    isVisible: Bool, templateBound: Bool, pickerChoiceCount: Int, pickerIndex: Int,
    typedPrompt: String, selectedIndex: Int?, actionCount: Int
  ) -> QuickActionReturn {
    guard isVisible else { return .notHandled }
    if templateBound {
      return pickerChoiceCount > 0 ? .chooseTemplate(pickerIndex) : .stopAndProcess
    }
    if !typedPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .runTyped }
    if let selectedIndex, (0..<actionCount).contains(selectedIndex) { return .runAction(selectedIndex) }
    return .stopAndProcess
  }

  /// The one place that answers "who gets keys". The card wins over the speaking pill: while it is
  /// up, the card owns focus and the speaking pill must neither claim nor release it.
  static func keyOwner(phase: RecordingIndicatorPhase, quickActionsVisible: Bool) -> PillKeyOwner {
    if quickActionsVisible { return .card }
    return phase == .speaking ? .speakingPill : .none
  }

  var keyOwner: PillKeyOwner { Self.keyOwner(phase: phase, quickActionsVisible: quickActionsVisible) }

  /// ↩ in the card, from the current state.
  var returnAction: QuickActionReturn {
    Self.returnAction(
      isVisible: quickActionsVisible, templateBound: templateName != nil,
      pickerChoiceCount: visibleTemplateChoices.count, pickerIndex: templateChoiceIndex,
      typedPrompt: typedPrompt, selectedIndex: quickActionIndex, actionCount: quickActions.count)
  }

  func pushLevel(_ normalized: CGFloat) {
    var next = levels
    next.removeFirst()
    next.append(normalized)
    levels = next
  }

  func resetLevels() {
    levels = Array(repeating: 0, count: Self.barCount)
  }
}

// MARK: - SwiftUI Views

private struct LevelBarsView: View {
  let levels: [CGFloat]
  let isPending: Bool

  private enum Metrics {
    static let barWidth: CGFloat = 3
    static let barSpacing: CGFloat = 2.5
    static let minHeight: CGFloat = 3
    static let maxHeight: CGFloat = 18
  }

  var body: some View {
    HStack(spacing: Metrics.barSpacing) {
      ForEach(levels.indices, id: \.self) { index in
        Capsule()
          .fill(Color.white)
          .frame(
            width: Metrics.barWidth,
            height: isPending
              ? Metrics.minHeight
              : Metrics.minHeight + levels[index] * (Metrics.maxHeight - Metrics.minHeight)
          )
      }
    }
    .frame(height: Metrics.maxHeight)
    .opacity(isPending ? 0.35 : 1)
    .animation(.easeOut(duration: 0.1), value: levels)
    .animation(.easeOut(duration: 0.12), value: isPending)
  }
}

private struct SpinnerView: View {
  var color: Color = .white.opacity(0.9)
  var size: CGFloat = 14
  @State private var isRotating = false

  var body: some View {
    Circle()
      .trim(from: 0.18, to: 1)
      .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round))
      .frame(width: size, height: size)
      .rotationEffect(.degrees(isRotating ? 360 : 0))
      .animation(.linear(duration: 0.9).repeatForever(autoreverses: false), value: isRotating)
      .onAppear { isRotating = true }
  }
}

/// Determinate counterpart of `SpinnerView`, same footprint: a faint track and a filled arc.
/// Shown while on-device Read Aloud pre-buffers, so a long wait reads as progress, not a hang.
private struct ProgressRingView: View {
  let fraction: Double
  var size: CGFloat = 14

  var body: some View {
    ZStack {
      Circle()
        .stroke(Color.white.opacity(0.22), lineWidth: 2)
      Circle()
        .trim(from: 0, to: max(0.04, min(1, fraction)))
        .stroke(Color.white.opacity(0.9), style: StrokeStyle(lineWidth: 2, lineCap: .round))
        .rotationEffect(.degrees(-90))
        .animation(.easeOut(duration: 0.35), value: fraction)
    }
    .frame(width: size, height: size)
    .accessibilityElement()
    .accessibilityValue(Text("\(Int((fraction * 100).rounded())) %"))
  }
}

/// Six dim dots at the pill's leading edge: the signifier that the pill can be dragged
/// (the whole pill moves, see `handleDrag`; the grip only says so). Open hand on hover.
private struct DragGripView: View {
  /// Width the grip adds to the pill: the dots plus the HStack gap before the ✕, minus the
  /// trimmed leading inset.
  static let extraWidth: CGFloat = 6 + 8 - 2

  var body: some View {
    VStack(spacing: 2) {
      ForEach(0..<3, id: \.self) { _ in
        HStack(spacing: 2) {
          Circle().frame(width: 2, height: 2)
          Circle().frame(width: 2, height: 2)
        }
      }
    }
    .foregroundColor(.white.opacity(0.4))
    .frame(width: 6, height: 24)
    .padding(.leading, -2)
    .contentShape(Rectangle())
    .help("Drag to move")
    .accessibilityHidden(true)
    .onHover { inside in
      if inside { NSCursor.openHand.push() } else { NSCursor.pop() }
    }
  }
}

private struct PillCircleButton: View {
  let symbolName: String
  let foreground: Color
  let background: Color
  let accessibilityLabel: LocalizedStringKey
  var isBusy: Bool = false
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      ZStack {
        Circle().fill(background)
        if isBusy {
          SpinnerView(color: .black, size: 12)
        } else {
          Image(systemName: symbolName)
            .font(.system(size: 10, weight: .bold))
            .foregroundColor(foreground)
        }
      }
      .frame(width: 24, height: 24)
      .contentShape(Circle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel(accessibilityLabel)
    .pointerCursorOnHover()
  }
}

/// Small text pill showing the current rate; a click steps to the next speed.
private struct SpeedButton: View {
  let speed: ReadAloudSpeed
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      Text(speed.displayName)
        .font(.system(size: 10, weight: .bold).monospacedDigit())
        .foregroundColor(.white)
        .frame(width: 40, height: 22)
        .background(Capsule().fill(Color(white: 0.28)))
        .contentShape(Capsule())
    }
    .buttonStyle(.plain)
    .help("Playback speed — click to change")
    .accessibilityLabel("Playback speed \(speed.displayName); click to change")
    .pointerCursorOnHover()
  }
}

/// Thin track with a knob; dragging previews the target and seeks on release. The track is drawn
/// in three tones: played, received-but-not-played, and not yet synthesized. Drags stop at the
/// end of the received audio — there is nothing to seek into beyond it.
private struct ScrubberView: View {
  @ObservedObject var model: RecordingIndicatorModel
  let onSeek: (TimeInterval) -> Void

  private enum Metrics {
    static let trackHeight: CGFloat = 3
    static let knobSize: CGFloat = 10
    static let hitHeight: CGFloat = 24
  }

  var body: some View {
    GeometryReader { geometry in
      let width = geometry.size.width
      let shown = model.scrubPosition ?? model.position
      let fraction = model.duration > 0 ? min(1, max(0, shown / model.duration)) : 0
      let receivedFraction = model.duration > 0 ? min(1, max(0, model.received / model.duration)) : 0
      let knobX = fraction * width
      ZStack(alignment: .leading) {
        Capsule().fill(Color.white.opacity(0.25)).frame(height: Metrics.trackHeight)
        Capsule().fill(Color.white.opacity(0.45))
          .frame(width: receivedFraction * width, height: Metrics.trackHeight)
        Capsule().fill(Color.white).frame(width: knobX, height: Metrics.trackHeight)
        Circle()
          .fill(Color.white)
          .frame(width: Metrics.knobSize, height: Metrics.knobSize)
          .offset(x: knobX - Metrics.knobSize / 2)
      }
      .frame(height: Metrics.hitHeight)
      .contentShape(Rectangle())
      .gesture(
        DragGesture(minimumDistance: 0)
          .onChanged { value in
            guard model.duration > 0 else { return }
            let fraction = min(1, max(0, value.location.x / width))
            model.scrubPosition = min(fraction * model.duration, model.received)
          }
          .onEnded { _ in
            guard let target = model.scrubPosition else { return }
            model.scrubPosition = nil
            model.position = target
            onSeek(target)
          }
      )
    }
    .frame(height: Metrics.hitHeight)
    .accessibilityLabel("Playback position")
    .accessibilityValue(RecordingIndicatorView.timeLabel(model.scrubPosition ?? model.position))
  }
}

/// What a Dictate Prompt run will act on, shown in the card's header so a missed selection is
/// visible before the run, not after (usage review 2026-10-12: invented text pasted because the
/// selection never arrived and nothing on screen said so).
enum QuickActionContext: Equatable {
  /// The synthetic ⌘C is still being polled (at most `DictatePromptSelectionCapture.pollDeadline`).
  case reading
  /// Text the run will edit. `fromClipboard` is the App Store local-model path, where the user
  /// copies first instead of selecting.
  case selection(text: String, fromClipboard: Bool)
  /// Nothing came through: the run writes new text.
  case nothingSelected
  /// Nothing came through because a WhisperShortcut window was in front at press time.
  case nothingSelectedOwnWindow
  /// Screenshot-selection mode: the model reads the selection off the screen.
  case screenshot

  var isNothingSelected: Bool { self == .nothingSelected || self == .nothingSelectedOwnWindow }
}

private enum QuickActionCardMetrics {
  /// Wide enough to type a real instruction into the field.
  static let width: CGFloat = 360
  static let rowHeight: CGFloat = 28
  static let headerHeight: CGFloat = 28
  static let footerHeight: CGFloat = 40
  static let padding: CGFloat = 4
  static let dividerHeight: CGFloat = 1
  static let dividerSpacing: CGFloat = 4
  static let cornerRadius: CGFloat = 16

  /// Quick action rows the card shows; the store caps its list at the same number.
  static let visibleActions = QuickActionStore.cardEntries

  static let typeFieldPlaceholder: LocalizedStringKey = "Type an instruction, or just speak"

  /// Header, `count` rows (quick actions or templates), the text field unless a template
  /// recording hides it, and the recording controls as the footer.
  static func height(count: Int, field: Bool = true) -> CGFloat {
    let divider = dividerHeight + dividerSpacing * 2
    let rows = count + (field ? 1 : 0)
    return padding * 2 + headerHeight + divider + CGFloat(rows) * rowHeight
      + (rows > 0 ? divider : 0) + footerHeight
  }

  /// The card for `count` quick actions: at most `visibleActions` rows.
  static func height(quickActionCount count: Int) -> CGFloat {
    height(count: min(count, visibleActions))
  }
}

/// Dictate Prompt while recording: one card instead of a list floating over the pill. Top to
/// bottom: what the run acts on, the quick actions (⌃1–9), a text field that has keyboard focus
/// from the start, and the recording controls.
///
/// The list holds the user's own quick prompts in their fixed order (⌃n always runs the same one),
/// or, when they have none, the instructions last run from the card, in fixed slots. Three rows
/// show at once; longer lists scroll inside them, with a "9 prompts · ⌃1–⌃9 · ↑↓" line underneath. When the
/// last run picked an entry, the card opens with it highlighted (scrolled into view), so ↩ runs it
/// again; otherwise the field is selected and ↩ on it means the same as ✓ — stop and use what was
/// spoken. ↑/↓ cycle through the entries and the field. Only ⌃digit picks an entry: a bare digit is just text, so a keystroke
/// meant for the app underneath cannot fire an action.
///
/// A dictation template bound to the app underneath shows in the header instead of the "nothing
/// selected" warning: the user is dictating into a field on purpose, and the header says what
/// stopping will do with it and that Tab switches the template off. With a selection there is no
/// template and no Tab hint — a template is never applied to selected text.
///
/// A template recording shows neither quick actions nor the field: a typed or picked instruction
/// would replace the template. Started by the generic template shortcut with several templates,
/// it lists them numbered instead; there is no field, so a bare digit picks one.
private struct QuickActionCardView: View {
  let actions: [QuickAction]
  let selectedIndex: Int?
  let context: QuickActionContext
  let templateName: String?
  let templateEnabled: Bool
  let onToggleTemplate: () -> Void
  /// Empty unless the template picker is open.
  let templateChoices: [String]
  let templateChoiceIndex: Int
  let onChooseTemplate: (Int) -> Void
  let levels: [CGFloat]
  let isPending: Bool
  @Binding var typedText: String
  let onSelect: (Int) -> Void
  let onSubmitTyped: () -> Void
  let onDismiss: () -> Void
  let onCancel: () -> Void
  let onConfirm: () -> Void

  @FocusState private var fieldFocused: Bool

  // Trimmed like `submitTyped`: a lone space is not an instruction, so it must not disable ↑/↓/↩.
  private var isTyping: Bool { !typedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

  private var showsPicker: Bool { !templateChoices.isEmpty }
  private var showsField: Bool { templateName == nil }

  var body: some View {
    VStack(spacing: 0) {
      header
      divider
      if showsPicker {
        ForEach(templateChoices.indices, id: \.self) { index in
          templateChoiceRow(index)
        }
      } else if !actions.isEmpty {
        actionList
      }
      if showsField { fieldRow }
      if showsPicker || showsField || !actions.isEmpty { divider }
      footer
    }
    .padding(QuickActionCardMetrics.padding)
    .background(
      RoundedRectangle(cornerRadius: QuickActionCardMetrics.cornerRadius, style: .continuous)
        .fill(Color.black.opacity(0.92))
    )
    .overlay(
      RoundedRectangle(cornerRadius: QuickActionCardMetrics.cornerRadius, style: .continuous)
        .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
    )
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Dictate Prompt")
  }

  private var divider: some View {
    Rectangle()
      .fill(Color.white.opacity(0.1))
      .frame(height: QuickActionCardMetrics.dividerHeight)
      .padding(.vertical, QuickActionCardMetrics.dividerSpacing)
      .padding(.horizontal, 8)
  }

  // MARK: Header

  /// A template recording shows the template header whatever it will format: the selection, or
  /// what is said. Only while the selection is still being read does the reading header show.
  private var showsTemplateHeader: Bool { templateName != nil && context != .reading }

  /// The header, or — when a template is bound — the header as a button that does what Tab does.
  @ViewBuilder private var header: some View {
    if showsPicker {
      pickerHeader
    } else if showsTemplateHeader, let templateName {
      Button(action: onToggleTemplate) {
        templateHeader(name: templateName)
      }
      .buttonStyle(.plain)
      .help(templateEnabled
        ? String(localized: "Tab or click: run this recording without the template")
        : String(localized: "Tab or click: apply \u{201C}\(templateName)\u{201D}"))
      .accessibilityLabel(templateEnabled
        ? String(localized: "Template \u{201C}\(templateName)\u{201D} is on")
        : String(localized: "No template"))
      .accessibilityHint("Tab")
      .pointerCursorOnHover()
    } else {
      contextHeader
    }
  }

  /// "Praxisnotiz · Tab: Normal" / "Normal · Tab: Praxisnotiz". Tab only changes this recording.
  private func templateHeader(name: String) -> some View {
    HStack(spacing: 8) {
      Image(systemName: templateEnabled ? "doc.text.fill" : "text.bubble")
        .font(.system(size: 11, weight: .semibold))
        .foregroundColor(.white.opacity(templateEnabled ? 0.9 : 0.6))
        .frame(width: 16, alignment: .center)
      Text(templateEnabled ? name : String(localized: "Normal"))
        .font(.system(size: 11, weight: .semibold))
        .foregroundColor(.white.opacity(templateEnabled ? 1 : 0.75))
        .lineLimit(1)
        .truncationMode(.tail)
        .layoutPriority(1)
      Text("\u{00B7}")
        .font(.system(size: 11, weight: .semibold))
        .foregroundColor(.white.opacity(0.35))
      Text(templateEnabled
        ? String(localized: "Tab: Normal")
        : String(localized: "Tab: \(name)"))
        .font(.system(size: 11, weight: .medium))
        .foregroundColor(.white.opacity(0.5))
        .lineLimit(1)
        .truncationMode(.tail)
      Spacer(minLength: 0)
    }
    .padding(.horizontal, 8)
    .frame(height: QuickActionCardMetrics.headerHeight)
    .background(
      RoundedRectangle(cornerRadius: 7, style: .continuous)
        .fill(templateEnabled ? Color.accentColor.opacity(0.28) : Color.clear)
    )
    .contentShape(Rectangle())
  }

  /// "Choose a template · Tab: Normal". Tab works here too and closes the list.
  private var pickerHeader: some View {
    HStack(spacing: 8) {
      Image(systemName: "doc.text.fill")
        .font(.system(size: 11, weight: .semibold))
        .foregroundColor(.white.opacity(0.9))
        .frame(width: 16, alignment: .center)
      Text("Choose a template")
        .font(.system(size: 11, weight: .semibold))
        .foregroundColor(.white)
        .lineLimit(1)
      Text("\u{00B7}")
        .font(.system(size: 11, weight: .semibold))
        .foregroundColor(.white.opacity(0.35))
      Text("Tab: Normal")
        .font(.system(size: 11, weight: .medium))
        .foregroundColor(.white.opacity(0.5))
        .lineLimit(1)
      Spacer(minLength: 0)
    }
    .padding(.horizontal, 8)
    .frame(height: QuickActionCardMetrics.headerHeight)
    .accessibilityElement(children: .combine)
  }

  private var contextHeader: some View {
    HStack(spacing: 8) {
      headerIcon
        .frame(width: 16, alignment: .center)
      headerText
      Spacer(minLength: 0)
      if case .selection(let text, _) = context {
        Text("\(text.count.formatted()) chars")
          .font(.system(size: 10, weight: .medium).monospacedDigit())
          .foregroundColor(.white.opacity(0.45))
          .fixedSize()
      }
    }
    .padding(.horizontal, 8)
    .frame(height: QuickActionCardMetrics.headerHeight)
    .accessibilityElement(children: .combine)
  }

  @ViewBuilder private var headerIcon: some View {
    switch context {
    case .reading:
      SpinnerView(color: .white.opacity(0.6), size: 10)
    case .selection(_, let fromClipboard):
      Image(systemName: fromClipboard ? "doc.on.clipboard" : "text.quote")
        .font(.system(size: 11, weight: .semibold))
        .foregroundColor(.white.opacity(0.6))
    case .nothingSelected, .nothingSelectedOwnWindow:
      Image(systemName: "exclamationmark.triangle.fill")
        .font(.system(size: 11, weight: .semibold))
        .foregroundColor(Self.warning)
    case .screenshot:
      Image(systemName: "camera.viewfinder")
        .font(.system(size: 11, weight: .semibold))
        .foregroundColor(.white.opacity(0.6))
    }
  }

  @ViewBuilder private var headerText: some View {
    switch context {
    case .reading:
      Text("Reading selection…")
        .font(.system(size: 11, weight: .medium))
        .foregroundColor(.white.opacity(0.55))
    case .selection(let text, let fromClipboard):
      Text(fromClipboard
        ? "Clipboard: \u{201C}\(Self.preview(text))\u{201D}"
        : "Selection: \u{201C}\(Self.preview(text))\u{201D}")
        .font(.system(size: 11, weight: .medium))
        .foregroundColor(.white.opacity(0.75))
        .lineLimit(1)
        .truncationMode(.tail)
    case .nothingSelected:
      Text("Nothing selected \u{2014} writes new text")
        .font(.system(size: 11, weight: .semibold))
        .foregroundColor(Self.warning)
    case .nothingSelectedOwnWindow:
      Text("Nothing selected \u{2014} a WhisperShortcut window was in front")
        .font(.system(size: 11, weight: .semibold))
        .foregroundColor(Self.warning)
        .lineLimit(1)
        .truncationMode(.tail)
    case .screenshot:
      Text("Reads the selection from a screenshot")
        .font(.system(size: 11, weight: .medium))
        .foregroundColor(.white.opacity(0.55))
    }
  }

  private static let warning = Color(red: 1.0, green: 0.78, blue: 0.35)

  /// First stretch of the selection on one line; the view truncates the rest.
  private static func preview(_ text: String) -> String {
    String(text.prefix(200)).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
  }

  // MARK: Rows

  /// At most `visibleActions` rows, all in view: the store never lists more, so nothing scrolls.
  private var actionList: some View {
    VStack(spacing: 0) {
      ForEach(Array(actions.prefix(QuickActionCardMetrics.visibleActions).enumerated()), id: \.element.id) {
        index, action in
        actionRow(index: index, action: action)
      }
    }
  }

  /// Editing actions mean little without text to edit; they stay clickable but step back.
  private func isMuted(_ action: QuickAction) -> Bool {
    isTyping || (context.isNothingSelected && action.isEdit)
  }

  private func actionRow(index: Int, action: QuickAction) -> some View {
    let highlighted = !isTyping && index == selectedIndex
    let muted = isMuted(action) && !highlighted
    return Button {
      onSelect(index)
    } label: {
      HStack(spacing: 8) {
        Image(systemName: action.kind.symbolName)
          .font(.system(size: 11, weight: .semibold))
          .foregroundColor(.white.opacity(muted ? 0.35 : 0.7))
          .frame(width: 16, alignment: .center)
        Text(action.text)
          .font(.system(size: 12, weight: .medium))
          .foregroundColor(.white.opacity(muted ? 0.45 : 1))
          .lineLimit(1)
          .truncationMode(.tail)
        Spacer(minLength: 0)
        if index < 9 {
          Text("\u{2303}\(index + 1)")
            .font(.system(size: 10, weight: .medium).monospacedDigit())
            .foregroundColor(.white.opacity(highlighted ? 0.8 : 0.35))
            .fixedSize()
        }
      }
      .padding(.horizontal, 8)
      .frame(height: QuickActionCardMetrics.rowHeight)
      .background(
        RoundedRectangle(cornerRadius: 7, style: .continuous)
          .fill(highlighted ? Color.white.opacity(0.16) : Color.clear)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(action.text)
    .accessibilityLabel("Quick action \(index + 1): \(action.text)")
    .accessibilityHint("Control-\(index + 1)")
    .pointerCursorOnHover()
  }

  /// A bare digit, not ⌃digit like the quick actions: the picker has no field to type into, and
  /// one key per choice is what a dictation microphone's buttons can send.
  private func templateChoiceRow(_ index: Int) -> some View {
    let highlighted = index == templateChoiceIndex
    let name = templateChoices[index]
    return Button {
      onChooseTemplate(index)
    } label: {
      HStack(spacing: 8) {
        Text(index < 9 ? "\(index + 1)" : "")
          .font(.system(size: 10, weight: .semibold).monospacedDigit())
          .foregroundColor(.white.opacity(highlighted ? 0.95 : 0.55))
          .frame(width: 16, height: 16)
          .background(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
              .strokeBorder(Color.white.opacity(highlighted ? 0.55 : 0.2), lineWidth: 1)
              .opacity(index < 9 ? 1 : 0)
          )
        Text(name)
          .font(.system(size: 12, weight: .medium))
          .foregroundColor(.white.opacity(highlighted ? 1 : 0.8))
          .lineLimit(1)
          .truncationMode(.tail)
        Spacer(minLength: 0)
        if highlighted {
          Text("\u{21A9}")
            .font(.system(size: 10, weight: .semibold))
            .foregroundColor(.white.opacity(0.6))
        }
      }
      .padding(.horizontal, 8)
      .frame(height: QuickActionCardMetrics.rowHeight)
      .background(
        RoundedRectangle(cornerRadius: 7, style: .continuous)
          .fill(highlighted ? Color.white.opacity(0.16) : Color.clear)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(name)
    .accessibilityLabel("Template \(index + 1): \(name)")
    .accessibilityHint(index < 9 ? "\(index + 1)" : "")
    .pointerCursorOnHover()
  }

  private var fieldRow: some View {
    HStack(spacing: 8) {
      Image(systemName: "keyboard")
        .font(.system(size: 10, weight: .semibold))
        .foregroundColor(.white.opacity(isTyping ? 1 : 0.55))
        .frame(width: 16, alignment: .center)
      TextField(QuickActionCardMetrics.typeFieldPlaceholder, text: $typedText)
        .textFieldStyle(.plain)
        .font(.system(size: 12, weight: .medium))
        .foregroundColor(.white)
        .focused($fieldFocused)
        .onSubmit(submit)
        .onExitCommand(perform: onDismiss)
        .accessibilityLabel("Type your own instruction")
    }
    .padding(.horizontal, 8)
    .frame(height: QuickActionCardMetrics.rowHeight)
    .background(
      RoundedRectangle(cornerRadius: 7, style: .continuous)
        .fill(Color.white.opacity(isTyping || selectedIndex == nil ? 0.16 : 0.06))
    )
    .onAppear {
      // The panel takes key status as the card appears; focus on the next turn.
      DispatchQueue.main.async { fieldFocused = true }
    }
  }

  /// ↩ does what the footer says: the typed text, else the highlighted entry, else the speech.
  private func submit() {
    switch RecordingIndicatorModel.returnAction(
      isVisible: true, templateBound: templateName != nil, pickerChoiceCount: templateChoices.count,
      pickerIndex: templateChoiceIndex, typedPrompt: typedText, selectedIndex: selectedIndex,
      actionCount: actions.count)
    {
    case .runTyped: onSubmitTyped()
    case .runAction(let index): onSelect(index)
    case .chooseTemplate(let index): onChooseTemplate(index)
    case .stopAndProcess: onConfirm()
    case .notHandled: break
    }
  }

  // MARK: Footer

  private var footerLabel: String {
    // Footer and key handler share one decision, so the label always words what ↩ does.
    let action = RecordingIndicatorModel.returnAction(
      isVisible: true, templateBound: showsPicker || templateName != nil,
      pickerChoiceCount: showsPicker ? templateChoices.count : 0,
      pickerIndex: templateChoiceIndex, typedPrompt: typedText, selectedIndex: selectedIndex,
      actionCount: actions.count)
    switch action {
    case .chooseTemplate:
      return String(localized: "Press a number to choose")
    case .runTyped:
      return String(localized: "\u{21A9} runs what you typed")
    case .runAction(let index):
      return String(localized: "\u{21A9} runs \u{201C}\(actions[index].text)\u{201D}")
    case .stopAndProcess, .notHandled:
      if showsTemplateHeader, templateEnabled, let templateName {
        // The header names the template; the footer says what goes into it.
        if case .selection(let text, _) = context {
          return String(localized: "\u{21A9} formats the selection (\(text.count.formatted()) chars) as \u{201C}\(templateName)\u{201D}")
        }
        return String(localized: "\u{21A9} formats it as \u{201C}\(templateName)\u{201D}")
      }
      return String(localized: "Speak your instruction")
    }
  }

  private var footer: some View {
    HStack(spacing: 8) {
      DragGripView()
      PillCircleButton(
        symbolName: "xmark", foreground: .white, background: Color(white: 0.28),
        accessibilityLabel: "Discard recording", action: onCancel)
      LevelBarsView(levels: levels, isPending: isPending)
      Text(footerLabel)
        .font(.system(size: 11, weight: .semibold))
        .foregroundColor(.white)
        .lineLimit(1)
        .truncationMode(.tail)
      Spacer(minLength: 0)
      if !isTyping && selectedIndex == nil && !showsPicker {
        Text("\u{21A9}")
          .font(.system(size: 10, weight: .semibold))
          .foregroundColor(.white.opacity(0.4))
      }
      PillCircleButton(
        symbolName: "checkmark", foreground: .black, background: .white,
        accessibilityLabel: isTyping ? ("Run typed instruction" as LocalizedStringKey) : "Stop and process",
        action: onConfirm)
    }
    .padding(.horizontal, 4)
    .frame(height: QuickActionCardMetrics.footerHeight)
  }
}

/// Layout of the Dictate Prompt context symbols at the end of the processing pill.
enum ContextSymbolMetrics {
  static let iconWidth: CGFloat = 14
  static let spacing: CGFloat = 4
  /// Width each symbol adds to the pill.
  static let slot: CGFloat = iconWidth + spacing
  /// Gap between the status word and the first symbol (the HStack already spaces by 8).
  static let leadingGap: CGFloat = 12
}

struct RecordingIndicatorView: View {
  @ObservedObject var model: RecordingIndicatorModel
  let onCancel: () -> Void
  let onConfirm: () -> Void
  let onTogglePause: () -> Void
  let onCycleSpeed: () -> Void
  let onSkip: (TimeInterval) -> Void
  let onSeek: (TimeInterval) -> Void
  let onQuickAction: (Int) -> Void
  let onSubmitTyped: () -> Void
  let onDismissQuickActions: () -> Void
  let onToggleTemplate: () -> Void
  let onChooseTemplate: (Int) -> Void

  /// Seconds the ⏪ / ⏩ buttons jump.
  static let skipInterval: TimeInterval = 10
  /// ←/→ while the pill has key focus: about one spoken sentence, so one press repeats what was missed.
  static let keySkipInterval: TimeInterval = 5

  static func timeLabel(_ seconds: TimeInterval) -> String {
    let whole = max(0, Int(seconds.rounded(.down)))
    return String(format: "%d:%02d", whole / 60, whole % 60)
  }

  /// The Dictate Prompt card while recording with quick actions, else the pill. The card holds
  /// the recording controls itself, so it replaces the pill instead of stacking on it.
  static func panelSize(
    phase: RecordingIndicatorPhase,
    quickActions: [QuickAction],
    showsQuickActions: Bool,
    hasTemplate: Bool = false,
    templateChoiceCount: Int = 0,
    inputDeviceName: String? = nil,
    contextSymbolCount: Int = 0,
    showsStillRecording: Bool = false
  ) -> CGSize {
    let cardVisible = showsQuickActions && phase == .recording
      && (!quickActions.isEmpty || hasTemplate)
    guard cardVisible else { return pillSize(
      for: phase, inputDeviceName: inputDeviceName, contextSymbolCount: contextSymbolCount,
      showsStillRecording: showsStillRecording)
    }
    // A template recording lists only the picker's templates, and never the field.
    let height = hasTemplate
      ? QuickActionCardMetrics.height(count: templateChoiceCount, field: false)
      : QuickActionCardMetrics.height(quickActionCount: quickActions.count)
    return CGSize(width: QuickActionCardMetrics.width, height: height)
  }

  /// The pill grows with a status word so the user can tell listening from transcribing
  /// without decoding icons (Wispr Flow Bar / Superwhisper parity). The recording pill also
  /// grows to name the live microphone (implementer queue row 68, step 1).
  /// The processing pill also grows by one slot per Dictate Prompt context symbol.
  static func pillSize(
    for phase: RecordingIndicatorPhase, inputDeviceName: String? = nil, contextSymbolCount: Int = 0,
    showsStillRecording: Bool = false
  ) -> CGSize {
    switch phase {
    case .recording:
      let deviceExtra = inputDeviceName.map { Self.inputDeviceSuffixWidth($0) } ?? 0
      let hintExtra = showsStillRecording ? Self.stillRecordingExtraWidth : 0
      return CGSize(
        width: 218 + DragGripView.extraWidth + deviceExtra + hintExtra, height: 40)
    case .processing:
      let contextExtra = contextSymbolCount == 0
        ? 0 : ContextSymbolMetrics.leadingGap + CGFloat(contextSymbolCount) * ContextSymbolMetrics.slot
      return CGSize(width: 168 + DragGripView.extraWidth + contextExtra, height: 40)
    case .speaking: return CGSize(width: 420, height: 40)
    }
  }

  static var stillRecordingLabel: String { String(localized: "Still recording") }

  /// How much wider "Still recording" is than the status word the 218 pt were measured for.
  private static var stillRecordingExtraWidth: CGFloat {
    func width(_ text: String) -> CGFloat {
      NSAttributedString(
        string: text, attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold)]
      ).size().width
    }
    return max(0, ceil(width(stillRecordingLabel) - width(String(localized: "Listening"))))
  }

  /// Width the dim "· <device>" suffix adds to the recording pill. Capped so an exotic
  /// device name cannot balloon the pill — the name truncates instead.
  private static func inputDeviceSuffixWidth(_ name: String) -> CGFloat {
    let text = NSAttributedString(
      string: "· \(name)",
      attributes: [.font: NSFont.systemFont(ofSize: 10, weight: .semibold)])
    return min(ceil(text.size().width) + 12, 160)
  }

  var body: some View {
    let pill = Self.pillSize(
      for: model.phase, inputDeviceName: model.inputDeviceName,
      contextSymbolCount: model.promptContext.symbols.count,
      showsStillRecording: model.showsStillRecording)
    let panel = Self.panelSize(
      phase: model.phase,
      quickActions: model.quickActions,
      showsQuickActions: model.quickActionsVisible,
      hasTemplate: model.templateName != nil,
      templateChoiceCount: model.visibleTemplateChoices.count,
      inputDeviceName: model.inputDeviceName,
      contextSymbolCount: model.promptContext.symbols.count,
      showsStillRecording: model.showsStillRecording)
    Group {
      if panel != pill {
        QuickActionCardView(
          actions: model.quickActions,
          selectedIndex: model.quickActionIndex,
          context: model.quickActionContext,
          templateName: model.templateName,
          templateEnabled: model.templateEnabled,
          onToggleTemplate: onToggleTemplate,
          templateChoices: model.visibleTemplateChoices,
          templateChoiceIndex: model.templateChoiceIndex,
          onChooseTemplate: onChooseTemplate,
          levels: model.levels,
          isPending: model.isPending,
          typedText: $model.typedPrompt,
          onSelect: onQuickAction,
          onSubmitTyped: onSubmitTyped,
          onDismiss: onDismissQuickActions,
          onCancel: onCancel,
          onConfirm: onConfirm
        )
        .frame(width: panel.width, height: panel.height)
      } else {
        pillBody(size: pill)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    .environment(\.colorScheme, .dark)
  }

  private func pillBody(size: CGSize) -> some View {
    HStack(spacing: 8) {
      switch model.phase {
      case .recording:
        DragGripView()
        PillCircleButton(
          symbolName: "xmark", foreground: .white, background: Color(white: 0.28),
          accessibilityLabel: "Discard recording", action: onCancel)
        LevelBarsView(levels: model.levels, isPending: model.isPending)
        Text(model.showsStillRecording ? Self.stillRecordingLabel : model.statusLabel)
          .font(.system(size: 11, weight: .semibold))
          .foregroundColor(model.showsStillRecording ? .orange : .white)
          .lineLimit(1)
        if let deviceName = model.inputDeviceName {
          // Verbatim: the device name is a CoreAudio string, not a catalog key. Priority
          // below the status word so a capped pill (160 pt suffix) truncates the name.
          Text(verbatim: "· \(deviceName)")
            .font(.system(size: 10, weight: .semibold))
            .foregroundColor(.white.opacity(0.55))
            .lineLimit(1)
            .truncationMode(.tail)
            .layoutPriority(-1)
        }
        PillCircleButton(
          symbolName: "checkmark", foreground: .black, background: .white,
          accessibilityLabel: "Stop and process", action: onConfirm)
      case .processing:
        DragGripView()
        PillCircleButton(
          symbolName: "xmark", foreground: .white, background: Color(white: 0.28),
          accessibilityLabel: "Cancel processing", action: onCancel)
        if let progress = model.processingProgress {
          ProgressRingView(fraction: progress)
        } else {
          SpinnerView()
        }
        Text(model.statusLabel)
          .font(.system(size: 11, weight: .semibold))
          .foregroundColor(.white)
        let symbols = model.promptContext.symbols
        if !symbols.isEmpty {
          HStack(spacing: ContextSymbolMetrics.spacing) {
            ForEach(symbols, id: \.name) { symbol in
              Image(systemName: symbol.name)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.white.opacity(0.6))
                .frame(width: ContextSymbolMetrics.iconWidth)
                .help(symbol.label)
                .accessibilityLabel(symbol.label)
            }
          }
          .padding(.leading, ContextSymbolMetrics.leadingGap - 8)
          .transition(.opacity)
        }
      case .speaking:
        PillCircleButton(
          symbolName: "xmark", foreground: .white, background: Color(white: 0.28),
          accessibilityLabel: "Stop reading aloud", action: onCancel)
        PillCircleButton(
          symbolName: "gobackward.10", foreground: .white, background: Color(white: 0.28),
          accessibilityLabel: "Back 10 seconds", action: { onSkip(-Self.skipInterval) })
        PillCircleButton(
          symbolName: model.isPaused ? "play.fill" : "pause.fill", foreground: .black, background: .white,
          accessibilityLabel: (model.isBuffering && !model.isPaused)
            ? ("Loading more audio — click to pause" as LocalizedStringKey)
            : (model.isPaused ? "Resume reading aloud" : "Pause reading aloud"),
          isBusy: model.isBuffering && !model.isPaused,
          action: onTogglePause)
        PillCircleButton(
          symbolName: "goforward.10", foreground: .white, background: Color(white: 0.28),
          accessibilityLabel: "Forward 10 seconds", action: { onSkip(Self.skipInterval) })
        ScrubberView(model: model, onSeek: onSeek)
        if model.isBuffering && !model.isPaused {
          Text("Loading…")
            .font(.system(size: 10, weight: .semibold).monospacedDigit())
            .foregroundColor(.white.opacity(0.85))
            .lineLimit(1)
            .fixedSize()
        } else {
          Text("\(Self.timeLabel(model.scrubPosition ?? model.position)) / \(Self.timeLabel(model.duration))")
            .font(.system(size: 10, weight: .semibold).monospacedDigit())
            .foregroundColor(.white.opacity(0.85))
            .lineLimit(1)
            .fixedSize()
        }
        SpeedButton(speed: model.speed, action: onCycleSpeed)
      }
    }
    .padding(.horizontal, 8)
    .frame(width: size.width, height: size.height)
    .background {
      // Two filled capsules: a stroked one drew stray lines at the ends.
      let outlined = model.phase == .recording && model.showsStillRecording
      if outlined { Capsule().fill(Color.orange) }
      Capsule().fill(Color.black.opacity(outlined ? 1 : 0.92)).padding(outlined ? 1.5 : 0)
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel(accessibilityTitle)
  }

  private var accessibilityTitle: String {
    switch model.phase {
    case .recording:
      return model.showsStillRecording ? Self.stillRecordingLabel : model.statusLabel
    case .processing: return model.statusLabel
    case .speaking:
      if model.isPaused { return String(localized: "Read Aloud paused") }
      if model.isBuffering { return String(localized: "Reading aloud — loading") }
      return String(localized: "Reading aloud")
    }
  }
}

// MARK: - Window Plumbing

/// Borderless, non-activating panel so button clicks never steal focus from the
/// app the user is dictating into. It takes key status while the user types a
/// Dictate Prompt instruction (while the quick-action list is up) — non-activating, so
/// the target app stays frontmost. While Read Aloud plays the pill takes key focus
/// (non-activating): Space or ↩ pause/resume, ←/→ 5 s, Esc stop; any other key is passed on
/// to the app, and a click elsewhere hands focus back.
private final class RecordingIndicatorPanel: NSPanel {
  var acceptsKeyInput = false
  /// ⌃1–9 while the card has key focus. Returns true when the digit picked an entry.
  var onControlDigit: ((Int) -> Bool)?
  /// A bare 1–9 while the card has key focus. Returns true when it picked a template.
  var onDigit: ((Int) -> Bool)?
  /// ↑ (-1) / ↓ (+1) while the card has key focus. Returns true when it moved the highlight.
  var onArrow: ((Int) -> Bool)?
  /// ↩ while the card has key focus. Returns true when it ran the highlighted entry.
  var onReturn: (() -> Bool)?
  /// ⇥ while the card has key focus. Returns true when it switched the dictation template.
  var onTab: (() -> Bool)?
  /// Read Aloud transport while the pill has key focus. Returns true when the key is consumed.
  var onSpeakingKey: ((NSEvent) -> Bool)?
  /// A click landed on the pill. The event is still delivered afterwards.
  var onMouseDown: (() -> Void)?
  /// The panel became the key window (by claim or by a click into it).
  var onBecomeKey: (() -> Void)?
  /// Whether a drag may move the pill right now (not while the Read Aloud scrubber needs it).
  var canDrag: (() -> Bool)?
  /// The user let go after moving the pill.
  var onDragEnded: (() -> Void)?
  private var dragStart: (event: NSEvent, mouse: NSPoint, origin: NSPoint)?
  private var isDragging = false
  override var canBecomeKey: Bool { acceptsKeyInput }
  override var canBecomeMain: Bool { false }

  override func becomeKey() {
    super.becomeKey()
    onBecomeKey?()
  }

  /// Moves the pill by hand. The first few points of travel still belong to the click, so a
  /// button press is unaffected; past that, the button gets a release far outside it (so it does
  /// not fire) and the rest of the gesture moves the window.
  private func handleDrag(_ event: NSEvent) -> Bool {
    switch event.type {
    case .leftMouseDown:
      // A press in the card's instruction field selects text; it never moves the window.
      dragStart = hitsTextInput(event) ? nil : (event, NSEvent.mouseLocation, frame.origin)
      isDragging = false
      return false
    case .leftMouseDragged:
      guard let start = dragStart else { return false }
      let mouse = NSEvent.mouseLocation
      let dx = mouse.x - start.mouse.x
      let dy = mouse.y - start.mouse.y
      if !isDragging {
        guard hypot(dx, dy) > 4, canDrag?() == true else { return false }
        isDragging = true
        NSCursor.closedHand.push()
        if let release = NSEvent.mouseEvent(
          with: .leftMouseUp, location: NSPoint(x: -10_000, y: -10_000), modifierFlags: [],
          timestamp: event.timestamp, windowNumber: windowNumber, context: nil,
          eventNumber: start.event.eventNumber, clickCount: 1, pressure: 0)
        {
          super.sendEvent(release)
        }
      }
      setFrameOrigin(NSPoint(x: start.origin.x + dx, y: start.origin.y + dy))
      return true
    case .leftMouseUp:
      dragStart = nil
      guard isDragging else { return false }
      isDragging = false
      NSCursor.pop()
      onDragEnded?()
      return true
    default:
      return false
    }
  }

  /// Whether the press lands in an editable text view (the Dictate Prompt card's field, or its
  /// field editor while it has focus). Walks up from the hit view because SwiftUI wraps it.
  private func hitsTextInput(_ event: NSEvent) -> Bool {
    guard let contentView else { return false }
    let point = contentView.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
    var view = contentView.hitTest(point)
    while let current = view, current !== contentView {
      if current is NSTextField || current is NSText { return true }
      view = current.superview
    }
    return false
  }

  /// Drops a drag that never got a mouse-up, and pops the closed-hand cursor if this drag pushed it.
  func endDrag() {
    let pushedClosedHand = isDragging
    dragStart = nil
    isDragging = false
    if pushedClosedHand { NSCursor.pop() }
  }

  /// Caught here rather than in SwiftUI: the text field would otherwise take ⌃digit as input.
  override func sendEvent(_ event: NSEvent) {
    if handleDrag(event) { return }
    // Read Aloud notices the click (to reclaim keys) but does not swallow it.
    if event.type == .leftMouseDown {
      onMouseDown?()
    }
    if event.type == .keyDown, onSpeakingKey?(event) == true {
      return
    }
    // Only the template picker takes a bare digit, and it shows no field, so nothing is lost.
    if event.type == .keyDown,
      event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
      let characters = event.charactersIgnoringModifiers, characters.count == 1,
      let digit = Int(characters), (1...9).contains(digit),
      onDigit?(digit) == true
    {
      return
    }
    if event.type == .keyDown,
      event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .control,
      let characters = event.charactersIgnoringModifiers, characters.count == 1,
      let digit = Int(characters), (1...9).contains(digit),
      onControlDigit?(digit) == true
    {
      return
    }
    // Also caught here: the text field's editor consumes ↑/↓ as caret moves before SwiftUI's
    // onKeyPress sees them, so the highlight never moved and ↩ stopped with the (empty) speech.
    if event.type == .keyDown,
      event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
      let delta = [126: -1, 125: 1][event.keyCode],
      (firstResponder as? NSTextView)?.hasMarkedText() != true,
      onArrow?(delta) == true
    {
      return
    }
    // ↩ on a highlighted entry is decided here from the model, not by the field's onSubmit:
    // that closure kept a stale "nothing highlighted" and stopped with the (empty) speech.
    if event.type == .keyDown,
      event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
      event.keyCode == 36 || event.keyCode == 76,
      (firstResponder as? NSTextView)?.hasMarkedText() != true,
      onReturn?() == true
    {
      return
    }
    // ⇥ would only move focus out of the field; with a template bound it switches the template.
    if event.type == .keyDown,
      event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
      event.keyCode == 48,
      (firstResponder as? NSTextView)?.hasMarkedText() != true,
      onTab?() == true
    {
      return
    }
    super.sendEvent(event)
  }
}

/// Lets the pill's buttons react to the first click even though the panel never becomes key.
private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - Manager

/// Owns the floating indicator panel. Main-thread only.
final class RecordingIndicatorManager {
  static let shared = RecordingIndicatorManager()

  /// Discard the current recording / cancel processing. Set by MenuBarController.
  var onCancel: (() -> Void)?
  /// Stop recording and start processing. Set by MenuBarController.
  var onConfirm: (() -> Void)?
  /// Read Aloud: pause or resume playback. Set by MenuBarController.
  var onTogglePause: (() -> Void)?
  /// Read Aloud: step to the next playback speed. Set by MenuBarController.
  var onCycleSpeed: (() -> Void)?
  /// Read Aloud: jump the playhead by a signed number of seconds. Set by MenuBarController.
  var onSkip: ((TimeInterval) -> Void)?
  /// Read Aloud: move the playhead to an absolute position in seconds. Set by MenuBarController.
  var onSeek: ((TimeInterval) -> Void)?
  /// Dictate Prompt: the user switched the bound dictation template on (true) or off. Set by
  /// MenuBarController, which keeps the choice on the recording.
  var onTemplateToggled: ((Bool) -> Void)?
  /// Template shortcut with several templates: the picker changed which template stopping applies
  /// (a digit, ↑/↓, ↩ or a click). The index is into the names passed to `showQuickActions`.
  var onTemplateChoice: ((Int) -> Void)?
  /// Dictate Prompt: the user clicked a quick action. The index is into `quickActions`.
  var onQuickAction: ((Int) -> Void)?
  /// Dictate Prompt: the user pressed ↩ in the field. Carries the trimmed, non-empty text.
  var onTypedPrompt: ((String) -> Void)?

  private(set) var isVisible = false
  /// True while the recording pill is up for a press whose microphone is not hot yet.
  var isPending: Bool { model.isPending }
  /// True while the Dictate Prompt card is up. The pending-pill watchdog reads this so it does
  /// not `hide()` the panel and drop key focus while the user is still typing into the card.
  var quickActionsVisible: Bool { model.quickActionsVisible }

  private let model = RecordingIndicatorModel()
  private var panel: RecordingIndicatorPanel?
  /// True when the latest show built a new panel instead of reusing the one on screen.
  private var lastShowWasFresh = false
  /// Space-membership recovery runs at most once per show. Reset in `orderFrontPanel`.
  private var didAttemptSpaceRecovery = false
  /// Observers that re-raise the pill when another app or Space comes forward.
  private var frontObservers: [NSObjectProtocol] = []
  /// Watches display attach/detach/arrangement changes while the pill is visible.
  private var screenObserver: NSObjectProtocol?
  /// Logs when the Read Aloud pill gives up key status. Does not reclaim focus.
  private var keyResignObserver: NSObjectProtocol?
  /// The display chosen when the pill came up. Kept while it is visible, so a resize (recording →
  /// processing, the card growing) does not hop to another screen when focus moves meanwhile.
  private var pillScreen: NSScreen?

  private enum Constants {
    static let bottomMargin: CGFloat = 28
    /// Minimum gap to the screen edge for a pill the user moved.
    static let edgeInset: CGFloat = 8
    /// How close a drop must be to the center line or the default spot to snap onto it.
    static let snapDistance: CGFloat = 24
    static let fadeDuration: TimeInterval = 0.18
    /// averagePower(dB) range mapped onto bar height 0…1.
    static let silenceFloorDB: Float = -48
    static let loudCeilingDB: Float = -14
    /// Joins every Space, including a native full-screen Space, without entering the window cycle.
    static let panelCollectionBehavior: NSWindow.CollectionBehavior = [
      .canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary,
    ]
  }

  private init() {}

  // MARK: Phase transitions

  func showRecording(label: String = String(localized: "Listening"), pending: Bool = false) {
    if model.keyOwner == .speakingPill {
      releaseKeyFocus()
    }
    model.resetLevels()
    model.isPending = pending
    if pending { model.showsStillRecording = false }
    model.statusLabel = label
    model.promptContext = []
    // The pill names the device this recording actually uses (the chosen mic when
    // connected, else the macOS default).
    let deviceStart = ProcessInfo.processInfo.systemUptime
    model.inputDeviceName = MicrophoneSelection.activeInputDeviceName()
    let deviceMs = Int((ProcessInfo.processInfo.systemUptime - deviceStart) * 1000)
    model.phase = .recording
    orderFrontPanel(deviceMs: deviceMs, pending: pending)
  }

  /// Switches to the spinner. When the pill is already on screen (Dictate / Dictate
  /// Prompt hand off from recording) it just shrinks to the processing size. For flows
  /// with no recording phase (Read Aloud / TTS) pass `summonIfNeeded: true` to pull the
  /// processing pill up directly. Otherwise it stays a no-op so pill-less flows
  /// (e.g. file-based processing) don't suddenly grow a pill.
  func showProcessing(summonIfNeeded: Bool = false, label: String = String(localized: "Transcribing")) {
    if model.keyOwner == .speakingPill {
      releaseKeyFocus()
    }
    model.statusLabel = label
    // A fresh processing phase starts indeterminate; progress only comes from the run that set it.
    if model.phase != .processing { model.processingProgress = nil }
    model.showsStillRecording = false
    model.phase = .processing
    if isVisible, let panel {
      position(panel)
    } else if summonIfNeeded {
      orderFrontPanel()
    }
  }

  /// Shows the Read Aloud transport pill, or refreshes its pause / speed state when already
  /// on screen. Summons the pill directly — playback may start without a processing phase on
  /// screen (e.g. Read Aloud triggered while the pill was hidden by another state).
  func showSpeaking(isPaused: Bool, speed: ReadAloudSpeed) {
    model.isPaused = isPaused
    model.speed = speed
    let phaseChanged = model.phase != .speaking
    if phaseChanged {
      model.scrubPosition = nil
      model.isBuffering = false
    }
    model.phase = .speaking
    if isVisible, let panel {
      if phaseChanged {
        position(panel)
        autoClaimSpeakingKeyFocus(panel)
      }
    } else {
      orderFrontPanel()
      if phaseChanged, let panel {
        autoClaimSpeakingKeyFocus(panel)
      }
    }
  }

  /// Whether this Read Aloud session already took key focus on its own. The pill claims once, when
  /// the utterance starts; coming back from a dictation that ran meanwhile must not steal the
  /// user's typing again (a click on the pill may still claim). Reset by `hide()`.
  private var speakingKeyAutoClaimed = false

  private func autoClaimSpeakingKeyFocus(_ panel: RecordingIndicatorPanel) {
    guard !speakingKeyAutoClaimed else { return }
    speakingKeyAutoClaimed = true
    takeKeyFocusForSpeaking(panel)
  }

  /// Feeds the scrubber. Ignored while the user is dragging it, so the knob follows the mouse.
  func updateProgress(position: TimeInterval, duration: TimeInterval, received: TimeInterval) {
    guard model.phase == .speaking else { return }
    model.duration = duration
    model.received = received
    if model.scrubPosition == nil { model.position = position }
  }

  /// Dictate: nobody has spoken for a while, or somebody speaks again.
  func updateStillRecording(_ shows: Bool) {
    guard model.phase == .recording, isVisible, model.showsStillRecording != shows else { return }
    DebugLogger.log("PILL: still-recording hint \(shows ? "shown" : "cleared")")
    model.showsStillRecording = shows
    if let panel { position(panel) }
  }

  /// Dictate Prompt: names the screen context this request sends, as symbols on the processing
  /// pill. Called once per request, after the context is captured; cleared by the next recording
  /// and once the pill has faded out, so it never carries over into another run.
  func showPromptContext(_ sent: PromptContextSent) {
    guard model.promptContext != sent else { return }
    model.promptContext = sent
    if isVisible, let panel { position(panel) }
  }

  /// Read Aloud: on-device synthesis progress while audio is held back to pre-buffer.
  func updateProcessingProgress(_ fraction: Double) {
    guard model.phase == .processing else { return }
    model.processingProgress = fraction
  }

  /// Read Aloud: the player's queue ran dry (or refilled) while the stream is still open.
  func updateBuffering(_ isBuffering: Bool) {
    guard model.phase == .speaking else { return }
    model.isBuffering = isBuffering
  }

  func hide() {
    model.isPending = false
    speakingKeyAutoClaimed = false
    releaseKeyFocus()
    stopKeepingInFront()
    panel?.endDrag()
    guard isVisible, let panel else {
      isVisible = false
      model.promptContext = []
      return
    }
    isVisible = false
    NSAnimationContext.runAnimationGroup({ context in
      context.duration = Constants.fadeDuration
      panel.animator().alphaValue = 0
    }) { [weak self] in
      // A show within the fade sets isVisible again; ordering out then would
      // hide the pill that just came back.
      guard let self, !self.isVisible else { return }
      panel.orderOut(nil)
      self.model.promptContext = []
    }
  }

  /// Grows the pill into the Dictate Prompt card. `preselectIndex` highlights that entry (the
  /// last one run) so ↩ repeats it; nil highlights nothing. The field takes keyboard focus
  /// right away, except while the ⌘C capture is pending (`.reading`): then focus is deferred
  /// to `updateQuickActionContext`, so the copy reaches the user's app. `templateName`: the dictation template
  /// bound to the app underneath; the card then shows even with no quick actions, so the header can
  /// say what stopping does. `templateChoices`: with two or more, the card opens the template
  /// picker on `templateChoiceIndex`, whose name `templateName` must be.
  func showQuickActions(
    _ actions: [QuickAction], context: QuickActionContext, templateName: String? = nil,
    templateChoices: [String] = [], templateChoiceIndex: Int = 0, preselectIndex: Int? = nil
  ) {
    model.quickActions = actions
    model.quickActionIndex = preselectIndex.flatMap { actions.indices.contains($0) ? $0 : nil }
    model.quickActionContext = context
    model.typedPrompt = ""
    model.templateName = templateName
    model.templateEnabled = true
    model.templateChoices = templateChoices
    model.templateChoiceIndex = templateChoices.indices.contains(templateChoiceIndex)
      ? templateChoiceIndex : 0
    model.templatePickerOpen = templateChoices.count > 1
    model.quickActionsVisible = !actions.isEmpty || templateName != nil
    if isVisible, let panel {
      position(panel)
      takeKeyFocusIfListed(panel)
    }
  }

  func hideQuickActions() {
    model.typedPrompt = ""
    guard model.quickActionsVisible || !model.quickActions.isEmpty else { return }
    // Only the card's focus is released here; the Read Aloud pill owns its own (pause re-runs this path).
    releaseKeyFocus()
    model.quickActionsVisible = false
    model.quickActions = []
    model.templateName = nil
    model.templateChoices = []
    model.templatePickerOpen = false
    model.quickActionIndex = nil
    if isVisible, let panel { position(panel) }
  }

  /// The selection arrives after the card is up (the ⌘C poll); the header follows it.
  func updateQuickActionContext(_ context: QuickActionContext) {
    guard model.quickActionsVisible else { return }
    model.quickActionContext = context
    // An edit entry has nothing to act on: the preselected repeat gives way to the field.
    if context.isNothingSelected, let index = model.quickActionIndex,
      model.quickActions.indices.contains(index), model.quickActions[index].isEdit
    {
      model.quickActionIndex = nil
    }
    if isVisible, let panel { takeKeyFocusIfListed(panel) }
  }

  /// Cycles entries and the field below them: ↓ from the field lands on the first entry, ↑ on
  /// the last; ↓ past the last entry and ↑ past the first land on the field.
  func moveQuickActionSelection(by delta: Int) {
    guard model.quickActionsVisible, !model.quickActions.isEmpty else { return }
    let count = model.quickActions.count
    // Position `count` is the field.
    let current = model.quickActionIndex ?? count
    let position = ((current + delta) % (count + 1) + count + 1) % (count + 1)
    model.quickActionIndex = position == count ? nil : position
    DebugLogger.log(
      "QUICK-ACTIONS: Highlight → \(position == count ? "field" : "entry \(position + 1)")")
  }

  /// Tab or a click on the template header: switch the bound template off or back on. The choice
  /// lives on the recording (`onTemplateToggled`), not here — the card is gone by the time the
  /// finished audio is processed.
  private func toggleTemplate() {
    guard let name = model.templateName else { return }
    model.templateEnabled.toggle()
    closeTemplatePicker()
    DebugLogger.log(
      "DICTATION-TEMPLATE: \(model.templateEnabled ? "Applying" : "Not applying") \(name) (Tab)")
    onTemplateToggled?(model.templateEnabled)
  }

  /// Highlights a template in the picker and tells the recording; `close` collapses the list into
  /// the "Praxisnotiz · Tab: Normal" header.
  private func chooseTemplate(_ index: Int, close: Bool) {
    guard model.templateChoices.indices.contains(index) else { return }
    model.templateChoiceIndex = index
    model.templateName = model.templateChoices[index]
    model.templateEnabled = true
    DebugLogger.log("DICTATION-TEMPLATE: Picker → choice \(index + 1)\(close ? ", closed" : "")")
    onTemplateChoice?(index)
    if close { closeTemplatePicker() }
  }

  private func closeTemplatePicker() {
    guard model.templatePickerOpen else { return }
    model.templatePickerOpen = false
    if isVisible, let panel { position(panel) }
  }

  var quickActions: [QuickAction] { model.quickActions }
  var typedPrompt: String {
    model.typedPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// The app the user was in when the pill took key focus. Reactivated on release,
  /// so the result pastes there and typing lands back in that app.
  private var keyFocusReturnApp: NSRunningApplication?

  private func takeKeyFocusIfListed(_ panel: RecordingIndicatorPanel) {
    // isKeyWindow, not acceptsKeyInput: that stays true after a click into another app.
    guard model.keyOwner == .card, !(panel.acceptsKeyInput && panel.isKeyWindow) else { return }
    // The synthetic ⌘C must reach the user's app, not the card: claim only once the capture settled.
    if model.quickActionContext == .reading {
      DebugLogger.log("QUICK-ACTIONS: key focus deferred until the selection copy settles")
      return
    }
    claimKeyFocus(panel)
  }

  /// Read Aloud transport: the pill takes keys only while it is the speaking pill, not the
  /// Dictate Prompt card (that path owns focus through `takeKeyFocusIfListed`).
  private func takeKeyFocusForSpeaking(_ panel: RecordingIndicatorPanel) {
    guard model.keyOwner == .speakingPill else { return }
    // A click into another app takes key status without clearing acceptsKeyInput; a click on
    // the pill then has to reclaim it.
    guard !(panel.acceptsKeyInput && panel.isKeyWindow) else { return }
    claimKeyFocus(panel)
    DebugLogger.log("READ-ALOUD-KEYS: Pill took key focus (isKey=\(panel.isKeyWindow), appActive=\(NSApp.isActive))")
  }

  private func claimKeyFocus(_ panel: RecordingIndicatorPanel) {
    keyFocusReturnApp = NSWorkspace.shared.frontmostApplication
    panel.acceptsKeyInput = true
    panel.makeKey()
  }

  /// Before a synthetic ⌘C: gives up key status the panel holds (speaking pill, card), then waits
  /// until the window server agrees, so the copy reaches the user's app. At most 150 ms.
  /// - Returns: `false` when the panel was not holding key input, so the caller must not reclaim.
  @discardableResult
  @MainActor
  func releaseKeyFocusAndWait(logPrefix: String) async -> Bool {
    guard let panel, panel.acceptsKeyInput || panel.isKeyWindow else { return false }
    let start = Date()
    releaseKeyFocus()
    while panel.isKeyWindow, Date().timeIntervalSince(start) < 0.15 {
      try? await Task.sleep(for: .milliseconds(10))
    }
    let ms = Int(Date().timeIntervalSince(start) * 1000)
    DebugLogger.log("\(logPrefix): Released pill key focus before ⌘C (\(ms) ms, stillKey=\(panel.isKeyWindow))")
    return true
  }

  /// After a synthetic ⌘C that had to drop key focus, put it back on whoever still owns it
  /// (the Dictate Prompt card or the speaking pill). While the card is still reading the
  /// selection, its own update claims later — claiming here would take the ⌘C's target.
  func reclaimKeyFocusAfterCopy() {
    guard let panel else { return }
    switch model.keyOwner {
    case .none:
      return
    case .card:
      guard model.quickActionContext != .reading else { return }
      takeKeyFocusIfListed(panel)
    case .speakingPill:
      takeKeyFocusForSpeaking(panel)
    }
  }

  private func releaseKeyFocus() {
    guard let panel, panel.acceptsKeyInput else { return }
    let hadKey = panel.isKeyWindow
    panel.acceptsKeyInput = false
    panel.resignKey()
    // Only hand focus back if the user didn't move on to another app meanwhile.
    // Fall back to the app in front now when none was recorded (never our own).
    let front = NSWorkspace.shared.frontmostApplication
    let target = keyFocusReturnApp
      ?? (front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front)
    if hadKey, let app = target, app == front {
      app.activate()
    }
    keyFocusReturnApp = nil
  }

  /// A key the Read Aloud pill does not handle belongs to the app the user is typing in: after
  /// focus is handed back, the same key is posted again so it is not lost. Needs Accessibility
  /// (the App Store build usually lacks it); without it the key is dropped as before.
  private func forwardToFrontApp(_ event: NSEvent) {
    guard AXIsProcessTrusted(), let cgEvent = event.cgEvent?.copy() else { return }
    forwardQueue.append(cgEvent)
    guard forwardTask == nil else { return }
    forwardTask = Task { @MainActor [weak self] in
      // Repost once the panel has really given up key status (the first post would hit our own
      // still-key panel and be dropped); a short settle lets the user's app take over.
      let start = Date()
      try? await Task.sleep(for: .milliseconds(20))
      while let panel = self?.panel, panel.isKeyWindow, Date().timeIntervalSince(start) < 0.15 {
        try? await Task.sleep(for: .milliseconds(10))
      }
      guard let self else { return }
      // Keys that arrived meanwhile go out in the order they were typed.
      let events = self.forwardQueue
      self.forwardQueue = []
      self.forwardTask = nil
      for event in events { event.post(tap: .cghidEventTap) }
    }
  }

  private var forwardQueue: [CGEvent] = []
  private var forwardTask: Task<Void, Never>?

  private func submitTyped() {
    let text = typedPrompt
    guard !text.isEmpty else { return }
    onTypedPrompt?(text)
  }

  private func dismissQuickActionsByUser() {
    DebugLogger.log("QUICK-ACTIONS: List hidden — recording continues")
    hideQuickActions()
  }

  /// Feed one metering sample (average power in dB) into the bars.
  func updateLevel(dB: Float) {
    guard isVisible, model.phase == .recording else { return }
    let range = Constants.loudCeilingDB - Constants.silenceFloorDB
    let clamped = max(0, min(1, (dB - Constants.silenceFloorDB) / range))
    // Slight boost so normal speech visibly moves the bars.
    model.pushLevel(CGFloat(pow(clamped, 0.75)))
  }

  // MARK: Panel

  /// A panel already on screen is reused, so a phase change mid-recording does not flicker.
  /// Otherwise the previous instance is closed and a new one is built: a reused NSPanel keeps a
  /// stale Space membership and can miss the active Space when the front app is in native full
  /// screen (pilot report 2026-11-24).
  private func orderFrontPanel(deviceMs: Int = 0, pending: Bool = false) {
    didAttemptSpaceRecovery = false
    let panel: RecordingIndicatorPanel
    var panelMs = 0
    if let existing = self.panel, isVisible {
      panel = existing
      lastShowWasFresh = false
    } else {
      if let existing = self.panel {
        // The resign observer is tied to this instance. Remove it before close so the
        // replacement panel does not inherit a leftover token.
        if let keyResignObserver {
          NotificationCenter.default.removeObserver(keyResignObserver)
          self.keyResignObserver = nil
        }
        existing.orderOut(nil)
        existing.close()
      }
      let panelStart = ProcessInfo.processInfo.systemUptime
      panel = makePanel()
      panelMs = Int((ProcessInfo.processInfo.systemUptime - panelStart) * 1000)
      lastShowWasFresh = true
    }
    self.panel = panel
    let screenStart = ProcessInfo.processInfo.systemUptime
    pillScreen = screenForNewPill()
    let screenMs = Int((ProcessInfo.processInfo.systemUptime - screenStart) * 1000)
    position(panel)
    // No fade-in: the pill has to be on screen at the press. Fade-out in `hide()` stays.
    panel.alphaValue = 1
    // Re-applied on every show: the panel is reused, and anything that lowers its level once
    // (a stray `window.level = .floating` on the key window) would otherwise stick for good.
    panel.level = .statusBar
    panel.orderFrontRegardless()
    if StartLatencyTrace.pressUptime != nil, !StartLatencyTrace.loggedOrderFront {
      StartLatencyTrace.loggedOrderFront = true
      let panelWord = lastShowWasFresh ? "built" : "reused"
      DebugLogger.log(
        "SPEED: PILL fn→orderFront=\(StartLatencyTrace.sinceMs())ms panel=\(panelWord) panelMs=\(panelMs) screenMs=\(screenMs) deviceMs=\(deviceMs) pending=\(pending)")
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
      self?.checkPillUncovered()
    }
    isVisible = true
    takeKeyFocusIfListed(panel)
    startKeepingInFront()
  }

  /// The screen of the window the user is working in (see `IndicatorPlacement`), else the one
  /// under the mouse, else `NSScreen.main`.
  private func screenForNewPill() -> NSScreen? {
    let screens = NSScreen.screens
    let index = IndicatorPlacement.screenIndex(
      frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
      ownPID: ProcessInfo.processInfo.processIdentifier,
      windows: IndicatorPlacement.onScreenWindows(),
      screenFrames: screens.map(\.frame),
      mouse: NSEvent.mouseLocation)
    return index.map { screens[$0] } ?? NSScreen.main
  }

  /// Logs where the pill landed and, when another app's window covers it, lifts the pill above
  /// that window. A tester saw no pill over Citrix/Outlook; this line says why on the next report.
  private func checkPillUncovered() {
    guard isVisible, let panel, panel.isVisible else { return }
    let ownPID = ProcessInfo.processInfo.processIdentifier
    let windows = IndicatorPlacement.onScreenWindows()
    let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
    // AppKit → window-server coordinates: the same flip in the other direction.
    let pillFrame = IndicatorPlacement.appKitRect(fromWindowServer: panel.frame, primaryHeight: primaryHeight)
    let covering = IndicatorPlacement.coveringWindows(
      windows, pillFrame: pillFrame, level: panel.level.rawValue + 1, ownPID: ownPID)
    let front = NSWorkspace.shared.frontmostApplication
    let occluded = !panel.occlusionState.contains(.visible)
    DebugLogger.log(
      "PILL: ordered front — screen=\(panel.screen?.localizedName ?? "nil") front=\(front?.bundleIdentifier ?? "nil") "
        + "onActiveSpace=\(panel.isOnActiveSpace) occluded=\(occluded) level=\(panel.level.rawValue) "
        + "policy=\(NSApp.activationPolicy().rawValue) screens=\(NSScreen.screens.count) "
        + "fresh=\(lastShowWasFresh) key=\(panel.isKeyWindow) acceptsKey=\(panel.acceptsKeyInput) "
        + "behavior=\(panel.collectionBehavior.rawValue) win=\(panel.windowNumber)"
        + (covering.isEmpty ? "" : " covered by " + covering.map { "\($0.ownerName)@\($0.layer)" }.joined(separator: ","))
    )
    if !panel.isOnActiveSpace, !didAttemptSpaceRecovery {
      didAttemptSpaceRecovery = true
      DebugLogger.log("PILL: not on active Space — recovering")
      // Re-claim only if the panel held key before: the user may have clicked into their app.
      let wasKey = panel.isKeyWindow
      panel.orderOut(nil)
      panel.collectionBehavior = Constants.panelCollectionBehavior
      panel.orderFrontRegardless()
      if wasKey, panel.acceptsKeyInput { panel.makeKey() }
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak panel] in
        guard let panel else { return }
        let occluded = !panel.occlusionState.contains(.visible)
        DebugLogger.log("PILL: recovery onActiveSpace=\(panel.isOnActiveSpace) occluded=\(occluded)")
      }
    }
    let level = IndicatorPlacement.level(
      coveringLayers: covering.map(\.layer), base: NSWindow.Level.statusBar.rawValue,
      cap: NSWindow.Level.screenSaver.rawValue)
    guard level > panel.level.rawValue else { return }
    panel.level = NSWindow.Level(rawValue: level)
    panel.orderFrontRegardless()
    DebugLogger.log("PILL: raised to level \(level) above \(covering.map(\.ownerName).joined(separator: ","))")
  }

  /// Re-raises the pill while it is visible when another app activates or the Space changes.
  private func startKeepingInFront() {
    guard frontObservers.isEmpty else { return }
    let center = NSWorkspace.shared.notificationCenter
    let raise: (Notification) -> Void = { [weak self] _ in
      guard let self, self.isVisible, let panel = self.panel else { return }
      panel.orderFrontRegardless()
    }
    frontObservers = [
      center.addObserver(
        forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main, using: raise),
      center.addObserver(
        forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main, using: raise),
    ]
    screenObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, self.isVisible, let panel = self.panel else { return }
        self.position(panel, keepingCurrentScreen: true)
      }
    }
  }

  /// Stops re-raising the pill once it is hidden.
  private func stopKeepingInFront() {
    let center = NSWorkspace.shared.notificationCenter
    for observer in frontObservers {
      center.removeObserver(observer)
    }
    frontObservers.removeAll()
    if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
    screenObserver = nil
  }

  private func makePanel() -> RecordingIndicatorPanel {
    let size = currentPanelSize()
    let panel = RecordingIndicatorPanel(
      contentRect: NSRect(origin: .zero, size: size),
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.level = .statusBar
    // close() in orderFrontPanel must not free the panel out from under an in-flight fade.
    panel.isReleasedWhenClosed = false
    panel.collectionBehavior = Constants.panelCollectionBehavior
    panel.hidesOnDeactivate = false
    panel.isMovable = false
    panel.ignoresMouseEvents = false

    let view = RecordingIndicatorView(
      model: model,
      onCancel: { [weak self] in self?.onCancel?() },
      onConfirm: { [weak self] in self?.onConfirm?() },
      onTogglePause: { [weak self] in self?.onTogglePause?() },
      onCycleSpeed: { [weak self] in self?.onCycleSpeed?() },
      onSkip: { [weak self] seconds in self?.onSkip?(seconds) },
      onSeek: { [weak self] seconds in self?.onSeek?(seconds) },
      onQuickAction: { [weak self] index in self?.onQuickAction?(index) },
      onSubmitTyped: { [weak self] in self?.submitTyped() },
      onDismissQuickActions: { [weak self] in self?.dismissQuickActionsByUser() },
      onToggleTemplate: { [weak self] in self?.toggleTemplate() },
      onChooseTemplate: { [weak self] index in self?.chooseTemplate(index, close: true) }
    )
    let hostingView = FirstMouseHostingView(rootView: view)
    hostingView.frame = NSRect(origin: .zero, size: size)
    hostingView.autoresizingMask = [.width, .height]
    panel.contentView = hostingView
    panel.onControlDigit = { [weak self] digit in
      guard let self, self.model.quickActionsVisible,
        self.model.quickActions.indices.contains(digit - 1)
      else { return false }
      self.onQuickAction?(digit - 1)
      return true
    }
    panel.onDigit = { [weak self] digit in
      guard let self, self.model.quickActionsVisible,
        self.model.visibleTemplateChoices.indices.contains(digit - 1)
      else { return false }
      self.chooseTemplate(digit - 1, close: true)
      return true
    }
    panel.onArrow = { [weak self] delta in
      if let self, self.model.quickActionsVisible, !self.model.visibleTemplateChoices.isEmpty {
        let count = self.model.templateChoices.count
        self.chooseTemplate(((self.model.templateChoiceIndex + delta) % count + count) % count, close: false)
        return true
      }
      guard let self, self.model.quickActionsVisible,
        self.model.typedPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      else { return false }
      self.moveQuickActionSelection(by: delta)
      return true
    }
    panel.onReturn = { [weak self] in
      guard let self else { return false }
      let action = self.model.returnAction
      switch action {
      case .notHandled:
        return false
      case .chooseTemplate(let index):
        // The picker: ↩ takes the highlighted template and keeps recording.
        self.chooseTemplate(index, close: true)
      case .stopAndProcess:
        // No picker and no field to submit, so ↩ stops, as the footer says.
        self.onConfirm?()
      case .runTyped:
        self.submitTyped()
      case .runAction(let index):
        DebugLogger.log("QUICK-ACTIONS: ↩ runs highlighted entry \(index + 1)")
        self.onQuickAction?(index)
      }
      return true
    }
    panel.onTab = { [weak self] in
      guard let self, self.model.quickActionsVisible, self.model.templateName != nil,
        self.model.quickActionContext != .reading
          || !self.model.visibleTemplateChoices.isEmpty
      else { return false }
      self.toggleTemplate()
      return true
    }
    panel.canDrag = { [weak self] in
      guard let self else { return false }
      // The Read Aloud scrubber needs the drag; the card moves like the pill (its field is
      // excluded in `handleDrag`).
      return self.model.phase != .speaking
    }
    panel.onDragEnded = { [weak self] in
      guard let self, let panel = self.panel else { return }
      self.saveAnchor(of: panel)
      self.position(panel)
    }
    panel.onBecomeKey = { [weak self] in
      // The user may have moved to another app and back into the card; the app in front now is
      // where release must hand focus to (the panel never activates our own app).
      guard let front = NSWorkspace.shared.frontmostApplication,
        front.processIdentifier != ProcessInfo.processInfo.processIdentifier
      else { return }
      self?.keyFocusReturnApp = front
    }
    panel.onMouseDown = { [weak self] in
      guard let self, let panel = self.panel else { return }
      self.takeKeyFocusForSpeaking(panel)
      DispatchQueue.main.async { [weak self] in
        guard let self, let panel = self.panel else { return }
        self.takeKeyFocusForSpeaking(panel)
      }
    }
    panel.onSpeakingKey = { [weak self] event in
      guard let self, self.model.keyOwner == .speakingPill,
        self.panel?.acceptsKeyInput == true
      else { return false }
      let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
      if modifiers.contains(.command) {
        self.releaseKeyFocus()
        self.forwardToFrontApp(event)
        DebugLogger.log("READ-ALOUD-KEYS: ⌘ shortcut, focus returned")
        return true
      }
      if modifiers.isEmpty {
        switch event.keyCode {
        case 49:
          if event.isARepeat { return true }
          DebugLogger.log("READ-ALOUD-KEYS: Space")
          self.onTogglePause?()
          return true
        case 36, 76:
          if event.isARepeat { return true }
          DebugLogger.log("READ-ALOUD-KEYS: ↩")
          self.onTogglePause?()
          return true
        case 123:
          if !event.isARepeat { DebugLogger.log("READ-ALOUD-KEYS: ←") }
          self.onSkip?(-RecordingIndicatorView.keySkipInterval)
          return true
        case 124:
          if !event.isARepeat { DebugLogger.log("READ-ALOUD-KEYS: →") }
          self.onSkip?(RecordingIndicatorView.keySkipInterval)
          return true
        case 53:
          if event.isARepeat { return true }
          DebugLogger.log("READ-ALOUD-KEYS: Esc")
          self.onCancel?()
          return true
        case 125, 126:
          return true
        default:
          break
        }
      }
      self.releaseKeyFocus()
      self.forwardToFrontApp(event)
      DebugLogger.log("READ-ALOUD-KEYS: Unhandled key, focus returned")
      return true
    }
    keyResignObserver = NotificationCenter.default.addObserver(
      forName: NSWindow.didResignKeyNotification, object: panel, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, self.model.phase == .speaking, let panel = self.panel else { return }
        DebugLogger.log(
          "READ-ALOUD-KEYS: Pill lost key focus (accepts=\(panel.acceptsKeyInput), front=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil"))"
        )
      }
    }
    return panel
  }

  private func currentPanelSize() -> NSSize {
    let size = RecordingIndicatorView.panelSize(
      phase: model.phase,
      quickActions: model.quickActions,
      showsQuickActions: model.quickActionsVisible,
      hasTemplate: model.templateName != nil,
      templateChoiceCount: model.visibleTemplateChoices.count,
      inputDeviceName: model.inputDeviceName,
      contextSymbolCount: model.promptContext.symbols.count,
      showsStillRecording: model.showsStillRecording)
    return NSSize(width: size.width, height: size.height)
  }

  /// Centers the panel bottom-center at the size matching the current phase, so the
  /// clickable window area always matches the visible pill, on the screen picked at show time.
  ///
  /// `keepingCurrentScreen` (a display was attached/detached/rearranged while visible): stay on the
  /// pill's screen if it still exists, otherwise move to the screen holding the mouse, then main.
  private func position(_ panel: NSPanel, keepingCurrentScreen: Bool = false) {
    var target: NSScreen? = pillScreen.flatMap { NSScreen.screens.contains($0) ? $0 : nil } ?? NSScreen.main
    if keepingCurrentScreen {
      let mouse = NSEvent.mouseLocation
      target = panel.screen.flatMap { current in NSScreen.screens.contains(current) ? current : nil }
        ?? NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
        ?? NSScreen.main
    }
    guard let screen = target else { return }
    pillScreen = screen
    let size = currentPanelSize()
    let visible = screen.visibleFrame
    var origin = NSPoint(
      x: visible.midX - size.width / 2,
      y: visible.minY + Constants.bottomMargin
    )
    if let anchor = Self.savedAnchor() {
      // The pill grows into a card for quick actions, so the anchor is the bottom-center point;
      // clamping keeps the larger card on screen when the pill was parked near an edge.
      let inset = Constants.edgeInset
      origin.x = visible.minX + anchor.x * visible.width - size.width / 2
      origin.y = visible.minY + anchor.y * visible.height
      origin.x = min(max(origin.x, visible.minX + inset), visible.maxX - size.width - inset)
      origin.y = min(max(origin.y, visible.minY + inset), visible.maxY - size.height - inset)
    }
    panel.setFrame(NSRect(origin: origin, size: size), display: true)
  }

  // MARK: - Remembered position

  /// Bottom-center of the pill as a fraction of the screen's visible frame, so it lands in the
  /// same place on a screen of another size. Absent = the default spot, bottom center.
  private static func savedAnchor() -> NSPoint? {
    guard let values = UserDefaults.standard.array(forKey: UserDefaultsKeys.recordingIndicatorAnchor) as? [Double],
      values.count == 2
    else { return nil }
    return NSPoint(x: values[0], y: values[1])
  }

  /// Saves where the user dropped the pill. Dropped near the default spot, it snaps back there
  /// and the saved position is cleared; near the vertical center line it snaps onto it.
  private func saveAnchor(of panel: NSPanel) {
    guard let screen = panel.screen ?? pillScreen else { return }
    pillScreen = screen
    let visible = screen.visibleFrame
    let snap = Constants.snapDistance
    var midX = panel.frame.midX
    let minY = panel.frame.minY
    if abs(midX - visible.midX) < snap { midX = visible.midX }
    if midX == visible.midX, abs(minY - (visible.minY + Constants.bottomMargin)) < snap {
      UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.recordingIndicatorAnchor)
      DebugLogger.log("PILL: dropped at default spot, saved position cleared")
      return
    }
    let anchor = [
      Double((midX - visible.minX) / visible.width),
      Double((minY - visible.minY) / visible.height),
    ]
    UserDefaults.standard.set(anchor, forKey: UserDefaultsKeys.recordingIndicatorAnchor)
    DebugLogger.log("PILL: moved by user, anchor=\(anchor)")
  }
}

// MARK: - Pill status words

extension AppState.RecordingMode {
  /// Short enough for the fixed recording pill width (see `pillSize`).
  var pillLabel: String {
    switch self {
    case .transcription, .liveMeeting: return String(localized: "Listening")
    case .prompt: return String(localized: "Prompting")
    }
  }
}

extension AppState.ProcessingMode {
  /// Short enough for the fixed processing pill width (see `pillSize`).
  var pillLabel: String {
    switch self {
    case .transcribing: return String(localized: "Transcribing")
    case .prompting: return String(localized: "Thinking")
    case .ttsProcessing: return String(localized: "Preparing")
    case .cleaning: return String(localized: "Cleaning up…")
    case .splitting, .processingChunks, .merging:
      return isTTSContext ? String(localized: "Preparing") : String(localized: "Transcribing")
    }
  }
}

/// Press-to-pill latency. `ProcessInfo.systemUptime` and `NSEvent.timestamp` share one clock.
enum StartLatencyTrace {
  /// Uptime of the Fn (or shortcut) press that started the current attempt. Nil when none is open.
  static var pressUptime: TimeInterval?
  /// The first `orderFront` after a press logs once; later phase changes on the same press do not.
  static var loggedOrderFront = false

  static func markPress(uptime: TimeInterval) {
    pressUptime = uptime
    loggedOrderFront = false
  }

  /// Carbon shortcuts have no Fn event. A press already stamped within the last second stands,
  /// so a shortcut that follows an Fn edge does not restart the clock.
  static func markPressIfMissing() {
    let now = ProcessInfo.processInfo.systemUptime
    if let pressUptime, now - pressUptime <= 1.0 { return }
    markPress(uptime: now)
  }

  /// Milliseconds since `pressUptime`, or −1 when no press is open.
  static func sinceMs() -> Int {
    guard let pressUptime else { return -1 }
    return Int((ProcessInfo.processInfo.systemUptime - pressUptime) * 1000)
  }
}

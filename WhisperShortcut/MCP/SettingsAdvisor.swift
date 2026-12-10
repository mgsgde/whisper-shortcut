import Foundation

/// A raw value a finding proposes to write, Equatable so findings can be compared in tests.
enum SettingsFindingValue: Equatable {
  case bool(Bool)
  case string(String)

  /// The raw value the catalog's `validate`/`apply` take.
  var raw: Any {
    switch self {
    case .bool(let b): return b
    case .string(let s): return s
    }
  }
}

/// One thing the in-app Chat's `/improve` review may suggest about the user's setup.
struct SettingsFinding: Equatable {
  enum Priority: String { case blocker, recommended, optional }
  enum Fix: Equatable {
    case set(id: String, value: SettingsFindingValue)
    case userAction(where: String)
  }

  /// A catalog setting id, or "permission.accessibility" / "permission.screen_recording".
  let id: String
  let title: String
  let benefit: String
  let priority: Priority
  /// English label of the current value (also what a suppression compares against).
  let current: String
  /// English label of the recommended value.
  let recommended: String
  let fix: Fix
}

/// Findings the user declined or dismissed, remembered per finding id together with the value the
/// setting had at that moment: a changed value clears the suppression, so a finding only comes
/// back when something it is about has moved.
struct ImproveSuppressions {
  private let defaults: UserDefaults

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
  }

  private var stored: [String: String] {
    (defaults.dictionary(forKey: UserDefaultsKeys.improveSuppressions) as? [String: String]) ?? [:]
  }

  func suppress(id: String, currentValue: String) {
    var all = stored
    all[id] = currentValue
    defaults.set(all, forKey: UserDefaultsKeys.improveSuppressions)
  }

  func isSuppressed(id: String, currentValue: String) -> Bool {
    stored[id] == currentValue
  }

  func storedLabel(for id: String) -> String? {
    stored[id]
  }

  /// Drops one dismissal. Used when the value it was stored against is no longer current, so a
  /// later return to that same label is raised again instead of staying hidden.
  func clear(id: String) {
    var all = stored
    guard all.removeValue(forKey: id) != nil else { return }
    if all.isEmpty {
      defaults.removeObject(forKey: UserDefaultsKeys.improveSuppressions)
    } else {
      defaults.set(all, forKey: UserDefaultsKeys.improveSuppressions)
    }
  }
}

enum SettingsAdvisor {
  /// Most findings one review returns.
  static let maxFindings = 8

  static let accessibilityID = "permission.accessibility"
  static let screenRecordingID = "permission.screen_recording"
  static let usageDataID = "privacy.save_usage_data"
  static let dictationPromptFindingID = "prompt.dictation"
  static let dictatePromptFindingID = "prompt.dictate_prompt"
  static let modelIDs = ["dictation.transcription_model", "chat.model", "dictate_prompt.model"]

  /// Model-deviation findings are nag-once: `review` suppresses them as soon as it has shown them.
  static func isNagOnce(_ id: String) -> Bool { modelIDs.contains(id) }

  // MARK: - Feature states (the one list of "features worth turning on")

  /// One feature the user may want on: its current on/off and permission state, once, for both
  /// projections (the Chat's `/improve` findings and MCP `not_yet_enabled`).
  struct FeatureState {
    enum Permission { case accessibility, screenRecording }

    let setting: MCPSetting
    /// Chat wording (localized).
    let title: String
    let benefit: String
    /// Model-facing English wording for MCP.
    let mcpTitle: String
    let mcpBenefit: String
    let permission: Permission?
    let isOn: Bool
    /// True when no permission is needed or it is granted.
    let permissionGranted: Bool
    /// `how_to_enable` for MCP, by state.
    let mcpOffHow: String
    let mcpOffMissingHow: String?
    let mcpOnMissingHow: String?

    var id: String { setting.id }
  }

  /// One feature, once: Chat order is this array's order, MCP order is `mcpRank`, and the
  /// Settings tab comes from the row. Chat wording is localized; MCP wording is English and
  /// equals the Chat wording unless the row sets its own.
  private struct FeatureSpec {
    let id: String
    let mcpRank: Int
    let settingsTab: SettingsTab
    let title: String
    let benefit: String
    var mcpTitle: String
    var mcpBenefit: String
    let permission: FeatureState.Permission?
    let offHow: String
    var offMissingHow: String? = nil
    var onMissingHow: String? = nil

    init(
      id: String, mcpRank: Int, settingsTab: SettingsTab, title: String, benefit: String,
      mcpTitle: String? = nil, mcpBenefit: String? = nil, permission: FeatureState.Permission?,
      offHow: String, offMissingHow: String? = nil, onMissingHow: String? = nil
    ) {
      self.id = id
      self.mcpRank = mcpRank
      self.settingsTab = settingsTab
      self.title = title
      self.benefit = benefit
      self.mcpTitle = mcpTitle ?? title
      self.mcpBenefit = mcpBenefit ?? benefit
      self.permission = permission
      self.offHow = offHow
      self.offMissingHow = offMissingHow
      self.onMissingHow = onMissingHow
    }
  }

  /// Chat order. `mcpRank` is the `not_yet_enabled` order.
  private static func featureSpecs() -> [FeatureSpec] {
    let grantAccessibility =
      "The user grants Accessibility in WhisperShortcut Settings → Permissions (only they can), then you or they turn on"
    let fnTitle = "Dictate with the Fn key"
    let fnBenefit = "Press Fn to dictate, with no shortcut to remember."
    let fieldTitle = "Send text around the cursor"
    let fieldBenefit = "Dictate Prompt sees the text you are editing, so \"shorten this\" or \"reply to that\" just works."
    let launchTitle = "Launch at login"
    let launchBenefit = "Dictation is ready right after you start your Mac."
    let consentHow = "WhisperShortcut shows the user the consent text before anything changes; do not turn it on any other way."
    return [
      FeatureSpec(
        id: "dictation.fn_key", mcpRank: 2, settingsTab: .general,
        title: String(localized: "Dictate with the Fn key"),
        benefit: String(localized: "Press Fn to dictate, with no shortcut to remember."),
        mcpTitle: fnTitle, mcpBenefit: fnBenefit,
        permission: .accessibility,
        offHow: "Ask the user, then update_settings dictation.fn_key = true.",
        offMissingHow: "\(grantAccessibility) dictation.fn_key.",
        onMissingHow:
          "Fn dictation is on but cannot work without Accessibility. The user grants it in WhisperShortcut Settings → Permissions."),
      FeatureSpec(
        id: "clipboard.auto_paste", mcpRank: 0, settingsTab: .general,
        title: String(localized: "Auto-paste after dictation"),
        benefit: String(localized: "Dictated text lands at the cursor by itself, no Cmd+V needed."),
        mcpTitle: "Auto-paste after dictation",
        mcpBenefit:
          "Dictated text lands at the cursor by itself instead of only on the clipboard, so the user does not have to press Cmd+V after every dictation.",
        permission: .accessibility,
        offHow: "Ask the user, then update_settings clipboard.auto_paste = true.",
        offMissingHow: "\(grantAccessibility) clipboard.auto_paste.",
        onMissingHow:
          "Auto-paste is on but cannot paste without Accessibility. The user grants it in WhisperShortcut Settings → Permissions."),
      FeatureSpec(
        id: "dictate_prompt.field_text_context", mcpRank: 3, settingsTab: .speechToPrompt,
        title: String(localized: "Send text around the cursor"),
        benefit: String(localized: "Dictate Prompt sees the text you are editing, so \"shorten this\" or \"reply to that\" just works."),
        mcpTitle: fieldTitle, mcpBenefit: fieldBenefit, permission: nil,
        offHow: "Propose update_settings dictate_prompt.field_text_context = true. \(consentHow)"),
      FeatureSpec(
        id: "dictate_prompt.screenshot_context", mcpRank: 1, settingsTab: .speechToPrompt,
        title: String(localized: "Send picture of front window"),
        benefit: String(localized: "When the field is empty or unreadable, Dictate Prompt also sees the front window (never the whole screen)."),
        mcpTitle: "Front window picture",
        mcpBenefit:
          "When the focused field is empty, short or unreadable, Dictate Prompt also sees a picture of the front window (never the whole screen), so it understands what the user is replying to or editing.",
        permission: .screenRecording,
        offHow: "Propose update_settings dictate_prompt.screenshot_context = true. \(consentHow)",
        offMissingHow:
          "The user grants Screen Recording in WhisperShortcut Settings → Permissions, then turns on Front window picture in Dictate Prompt settings. That switch shows the consent text first.",
        onMissingHow:
          "The setting is on but does nothing without Screen Recording. The user grants it in WhisperShortcut Settings → Permissions."),
      FeatureSpec(
        id: "general.launch_at_login", mcpRank: 4, settingsTab: .general,
        title: String(localized: "Launch at login"),
        benefit: String(localized: "Dictation is ready right after you start your Mac."),
        mcpTitle: launchTitle, mcpBenefit: launchBenefit, permission: nil,
        offHow:
          "Ask the user, then propose update_settings general.launch_at_login = true; the user accepts it in WhisperShortcut."),
    ]
  }

  /// Ids in MCP `not_yet_enabled` order (the Chat uses `featureStates` order).
  static var mcpFeatureOrder: [String] {
    featureSpecs().sorted { $0.mcpRank < $1.mcpRank }.map(\.id)
  }

  /// Unsuppressed, uncapped, in Chat recommended order. Features the catalog hides (e.g. Fn key
  /// in the App Store build) are left out.
  static func featureStates(
    catalog: [MCPSetting], deps: MCPSettingsCatalog.Dependencies
  ) -> [FeatureState] {
    featureSpecs().compactMap { spec in
      guard let s = catalog.first(where: { $0.id == spec.id }), s.unavailableReason() == nil,
        let value = s.read() as? Bool
      else { return nil }
      let granted: Bool
      switch spec.permission {
      case .accessibility: granted = deps.hasAccessibilityPermission()
      case .screenRecording: granted = deps.hasScreenRecordingPermission()
      case nil: granted = true
      }
      return FeatureState(
        setting: s, title: spec.title, benefit: spec.benefit, mcpTitle: spec.mcpTitle,
        mcpBenefit: spec.mcpBenefit, permission: spec.permission, isOn: value,
        permissionGranted: granted, mcpOffHow: spec.offHow, mcpOffMissingHow: spec.offMissingHow,
        mcpOnMissingHow: spec.onMissingHow)
    }
  }

  /// MCP `get_configuration` → `not_yet_enabled`: the same feature states, no suppressions (an
  /// outside AI app has its own conversation), none of the chat-only entries (models, writing
  /// style, usage data), plus `recent_interactions`, which only exists for MCP.
  static func mcpNotYetEnabled(
    catalog: [MCPSetting], deps: MCPSettingsCatalog.Dependencies, interactionsShared: Bool
  ) -> [[String: Any]] {
    func hint(_ id: String, _ title: String, _ state: String, _ benefit: String, _ how: String) -> [String: Any] {
      ["id": id, "title": title, "state": state, "benefit": benefit, "how_to_enable": how]
    }
    let states = featureStates(catalog: catalog, deps: deps)
    var out: [[String: Any]] = []
    for id in mcpFeatureOrder {
      guard let f = states.first(where: { $0.id == id }) else { continue }
      if f.isOn && f.permissionGranted { continue }
      if f.isOn {
        guard let how = f.mcpOnMissingHow else { continue }
        out.append(hint(id, f.mcpTitle, "on_but_permission_missing", f.mcpBenefit, how))
      } else if f.permissionGranted {
        out.append(hint(id, f.mcpTitle, "off", f.mcpBenefit, f.mcpOffHow))
      } else {
        out.append(hint(id, f.mcpTitle, "off_permission_missing", f.mcpBenefit, f.mcpOffMissingHow ?? f.mcpOffHow))
      }
    }
    if !interactionsShared {
      out.append(hint(
        "recent_interactions", "AI apps may read recent dictations", "off",
        "Lets you read the user's recent dictations and errors, so tuning fixes real mistakes instead of guesses.",
        "The user turns on \"Save usage data\" and \"AI apps may read my recent dictations\" in WhisperShortcut Settings."))
    }
    return out
  }

  // MARK: - Findings

  /// Chat candidates in table order (blocker → recommended → optional), not yet filtered or capped.
  private static func candidates(
    catalog: [MCPSetting], deps: MCPSettingsCatalog.Dependencies
  ) -> [SettingsFinding] {
    func setting(_ id: String) -> MCPSetting? {
      guard let s = catalog.first(where: { $0.id == id }), s.unavailableReason() == nil else { return nil }
      return s
    }
    func label(_ s: MCPSetting, _ value: Any) -> String { MCPSettingsCatalog.label(for: value, kind: s.kind) }

    let states = featureStates(catalog: catalog, deps: deps)
    func blocked(_ p: FeatureState.Permission) -> Bool {
      states.contains { $0.permission == p && $0.isOn && !$0.permissionGranted }
    }

    var out: [SettingsFinding] = []

    // Blockers
    if let s = setting(usageDataID), (s.read() as? Bool) == false, !OfflineModeProbe.isOn(deps) {
      out.append(SettingsFinding(
        id: s.id, title: String(localized: "Save usage data"),
        benefit: String(localized: "Lets Improve learn from your dictations and fix names and wording it keeps getting wrong. It stays on this Mac."),
        priority: .blocker, current: "Off", recommended: "On", fix: .set(id: s.id, value: .bool(true))))
    }
    if blocked(.accessibility) {
      out.append(SettingsFinding(
        id: accessibilityID, title: String(localized: "Accessibility permission"),
        benefit: String(localized: "Auto-paste and Fn dictation are on but can't work without it."),
        priority: .blocker, current: permissionLabel(granted: false), recommended: permissionLabel(granted: true),
        fix: .userAction(where: String(localized: "Settings → Permissions"))))
    }
    if blocked(.screenRecording) {
      out.append(SettingsFinding(
        id: screenRecordingID, title: String(localized: "Screen Recording permission"),
        benefit: String(localized: "Front window picture is on but does nothing without it."),
        priority: .blocker, current: permissionLabel(granted: false), recommended: permissionLabel(granted: true),
        fix: .userAction(where: String(localized: "Settings → Permissions"))))
    }

    // Prompt-section problems, before feature recommendations. A dismissal is stored against
    // `current`, so it returns only when the additions text or the legacy flag changes.
    out.append(contentsOf: promptFindings(deps: deps))

    // Recommended: features that are off. Skipped when turning them on would be refused right
    // now (e.g. no Accessibility permission yet: the blocker above covers that case).
    // Settings with consent text are optional: an AI app must not recommend them the way it
    // recommends Auto-paste. The proposal window shows the consent text before they change.
    for f in states where !f.isOn && f.setting.validate(true) == nil {
      let priority: SettingsFinding.Priority = f.setting.consentText == nil ? .recommended : .optional
      out.append(SettingsFinding(
        id: f.id, title: f.title, benefit: f.benefit, priority: priority,
        current: "Off", recommended: "On", fix: .set(id: f.id, value: .bool(true))))
    }

    // Optional: models that differ from the shipped defaults.
    let defaultModels: [String: String] = [
      "dictation.transcription_model": SettingsDefaults.selectedTranscriptionModel.rawValue,
      "chat.model": SettingsDefaults.selectedChatModel.rawValue,
      "dictate_prompt.model": SettingsDefaults.selectedPromptModel.rawValue,
    ]
    for id in modelIDs {
      guard let s = setting(id), let target = defaultModels[id],
        let current = s.read() as? String, current != target,
        case .enumeration(let options) = s.kind,
        let option = options().first(where: { $0.value == target }), option.available
      else { continue }
      out.append(SettingsFinding(
        id: id, title: MCPSettingsCatalog.reviewTitle(s.title),
        benefit: String(localized: "The recommended model is \(option.label)."),
        priority: .optional, current: label(s, current), recommended: option.label,
        fix: .set(id: id, value: .string(target))))
    }
    if let s = setting("writing_style.enabled"), (s.read() as? Bool) == false, s.validate(true) == nil {
      out.append(SettingsFinding(
        id: s.id, title: String(localized: "Use my writing style in Dictate Prompt"),
        benefit: String(localized: "Dictate Prompt writes the way you do, learned from your sent mail."),
        priority: .optional, current: "Off", recommended: "On", fix: .set(id: s.id, value: .bool(true))))
    }
    return out
  }

  /// One finding per additions section whose guide warnings are non-empty.
  private static func promptFindings(deps: MCPSettingsCatalog.Dependencies) -> [SettingsFinding] {
    let specs: [(SystemPromptSection, String, String, String)] = [
      (
        .dictationAdditions, dictationPromptFindingID,
        String(localized: "Dictation instructions"), "dictation"
      ),
      (
        .promptModeAdditions, dictatePromptFindingID,
        String(localized: "Dictate Prompt instructions"), "dictate_prompt"
      ),
    ]
    var found: [SettingsFinding] = []
    for (section, id, title, toolSection) in specs {
      let snap = deps.promptSectionSnapshot(section)
      let warnings = SystemPromptSectionGuide.warnings(
        for: section, text: snap.text, legacyActive: snap.legacyActive)
      guard !warnings.isEmpty else { continue }
      found.append(SettingsFinding(
        id: id, title: title, benefit: warnings.joined(separator: " "),
        priority: .recommended,
        current: promptStateLabel(text: snap.text, legacyActive: snap.legacyActive),
        recommended: "Cleaned additions",
        fix: .userAction(
          where:
            "update_app_instructions section=\(toolSection): read it, compare with built_in_instructions, propose a cleaned version"
        )))
    }
    return found
  }

  /// What a prompt-finding dismissal is stored against. FNV-1a, not `hashValue`: the latter is
  /// randomized per launch, so a dismissal would never match the next review.
  static func promptStateLabel(text: String, legacyActive: Bool) -> String {
    "len=\(text.count) h=\(fnv1a64Hex(text)) legacy=\(legacyActive ? "1" : "0")"
  }

  /// FNV-1a 64-bit, lowercase hex, 16 digits.
  private static func fnv1a64Hex(_ text: String) -> String {
    var hash: UInt64 = 0xcbf29ce484222325
    for byte in text.utf8 {
      hash ^= UInt64(byte)
      hash = hash &* 0x100000001b3
    }
    return String(format: "%016llx", hash)
  }

  /// The pure review: unsuppressed findings, ordered blocker → recommended → optional (stable
  /// within a priority, in table order), at most `maxFindings`.
  static func findings(
    catalog: [MCPSetting], deps: MCPSettingsCatalog.Dependencies, suppressions: ImproveSuppressions
  ) -> [SettingsFinding] {
    review(catalog: catalog, deps: deps, suppressions: suppressions).findings
  }

  /// Same list as `findings`, without `review`'s writes. `review` suppresses nag-once model
  /// findings the moment it shows them and expires permission dismissals. The menu nudge reads
  /// this so a refresh does not spend those nags.
  static func findingsWithoutSideEffects(
    catalog: [MCPSetting], deps: MCPSettingsCatalog.Dependencies, suppressions: ImproveSuppressions
  ) -> [SettingsFinding] {
    let all = candidates(catalog: catalog, deps: deps)
    return sorted(all.filter {
      !suppressions.isSuppressed(id: $0.id, currentValue: suppressionValue(for: $0))
    })
  }

  /// What a dismissal is stored against. Model nags use `current→recommended`, so a new
  /// recommendation raises them again even when the current label has not moved.
  private static func suppressionValue(for finding: SettingsFinding) -> String {
    guard isNagOnce(finding.id) else { return finding.current }
    return "\(finding.current)→\(finding.recommended)"
  }

  private static func sorted(_ list: [SettingsFinding]) -> [SettingsFinding] {
    let rank: [SettingsFinding.Priority: Int] = [.blocker: 0, .recommended: 1, .optional: 2]
    let ordered = list.enumerated().sorted { a, b in
      let ra = rank[a.element.priority] ?? 3, rb = rank[b.element.priority] ?? 3
      return ra != rb ? ra < rb : a.offset < b.offset
    }.map(\.element)
    return Array(ordered.prefix(maxFindings))
  }

  /// What the Chat's `app_settings` review returns: the findings, how many were held back by
  /// earlier declines, and the nag-once side effect (model-deviation findings are suppressed the
  /// first time they are shown, so they come up once and are never repeated unprompted).
  static func review(
    catalog: [MCPSetting], deps: MCPSettingsCatalog.Dependencies, suppressions: ImproveSuppressions
  ) -> (findings: [SettingsFinding], suppressedCount: Int) {
    expirePermissionDismissals(suppressions, deps: deps)
    let all = candidates(catalog: catalog, deps: deps)
    let suppressedCount = all.filter {
      suppressions.isSuppressed(id: $0.id, currentValue: suppressionValue(for: $0))
    }.count
    let shown = sorted(all.filter {
      !suppressions.isSuppressed(id: $0.id, currentValue: suppressionValue(for: $0))
    })
    for finding in shown where isNagOnce(finding.id) {
      suppressions.suppress(id: finding.id, currentValue: suppressionValue(for: finding))
    }
    return (shown, suppressedCount)
  }

  /// English label of what a finding id is currently set to, i.e. the value a suppression is
  /// stored against. Nil for an id that is neither a permission, a prompt section nor a catalog
  /// setting.
  ///
  /// Accessibility and Screen Recording used to answer "Missing" always, so a dismissal stored
  /// against that word matched again after the permission was granted and then revoked. The live
  /// check (injected in tests) is what a later review compares.
  ///
  /// Prompt findings answer with `promptStateLabel`. `promptSection` nil reads the live store,
  /// the same snapshot `candidates` uses, so a dismissal matches the review that raised it.
  static func currentLabel(
    forFindingID id: String, catalog: [MCPSetting],
    permissionStatus: (PermissionKind) -> PermissionStatus = { PermissionStatusChecker.status(for: $0) },
    promptSection: ((SystemPromptSection) -> (text: String, legacyActive: Bool))? = nil
  ) -> String? {
    switch id {
    case accessibilityID:
      return permissionLabel(granted: permissionStatus(.accessibility) == .granted)
    case screenRecordingID:
      return permissionLabel(granted: permissionStatus(.screenRecording) == .granted)
    case dictationPromptFindingID:
      return promptStateLabel(section: .dictationAdditions, promptSection: promptSection)
    case dictatePromptFindingID:
      return promptStateLabel(section: .promptModeAdditions, promptSection: promptSection)
    default:
      guard let s = catalog.first(where: { $0.id == id }) else { return nil }
      return MCPSettingsCatalog.label(for: s.read(), kind: s.kind)
    }
  }

  private static func promptStateLabel(
    section: SystemPromptSection,
    promptSection: ((SystemPromptSection) -> (text: String, legacyActive: Bool))?
  ) -> String {
    let source = promptSection ?? MCPSettingsCatalog.Dependencies.live.promptSectionSnapshot
    let snap = source(section)
    return promptStateLabel(text: snap.text, legacyActive: snap.legacyActive)
  }

  /// The two words a permission finding and its dismissal share. Anything but granted is
  /// "Missing": denied and not-yet-asked look the same to this review.
  private static func permissionLabel(granted: Bool) -> String {
    granted ? "Granted" : "Missing"
  }

  /// A dismissal remembers the label it saw. Once that label moves (Missing → Granted), drop it.
  /// Otherwise a later revoke stays hidden: the finding only exists while the label is "Missing",
  /// which is exactly the word the dismissal stored.
  private static func expirePermissionDismissals(
    _ suppressions: ImproveSuppressions, deps: MCPSettingsCatalog.Dependencies
  ) {
    let status: (PermissionKind) -> PermissionStatus = { kind in
      switch kind {
      case .accessibility:
        return deps.hasAccessibilityPermission() ? .granted : .denied
      case .screenRecording:
        return deps.hasScreenRecordingPermission() ? .granted : .denied
      case .microphone:
        return .notDetermined
      }
    }
    for id in [accessibilityID, screenRecordingID] {
      guard let live = currentLabel(forFindingID: id, catalog: [], permissionStatus: status),
        let stored = suppressions.storedLabel(for: id), stored != live
      else { continue }
      suppressions.clear(id: id)
    }
  }

  /// The Settings tab that holds a finding's setting, when that is certain.
  ///
  /// Features come from `featureSpecs` (Fn and Auto-paste are on General). The other findings
  /// are one setting each. Anything that is not one setting on one tab (MCP-only
  /// `recent_interactions`) stays nil.
  static func settingsTab(forFindingID id: String) -> SettingsTab? {
    if let tab = featureSpecs().first(where: { $0.id == id })?.settingsTab { return tab }
    switch id {
    case "dictation.transcription_model", dictationPromptFindingID: return .speechToText
    case usageDataID, accessibilityID, screenRecordingID: return .permissions
    case "chat.model": return .chat
    case "dictate_prompt.model", "writing_style.enabled", dictatePromptFindingID: return .speechToPrompt
    default: return nil
    }
  }

  /// JSON the Chat tool hands the model for one finding.
  static func json(_ finding: SettingsFinding) -> [String: Any] {
    var fix: [String: Any]
    switch finding.fix {
    case .set(let id, let value): fix = ["type": "set", "id": id, "value": value.raw]
    case .userAction(let place): fix = ["type": "user_action", "where": place]
    }
    return [
      "id": finding.id, "title": finding.title, "benefit": finding.benefit,
      "priority": finding.priority.rawValue, "current": finding.current,
      "recommended": finding.recommended, "fix": fix,
    ]
  }
}

/// Offline Mode as `privacy.save_usage_data` sees it: that entry is unavailable while it is on, so
/// the advisor never reaches the check with Offline Mode on; this only guards a catalog that does
/// not hide the entry.
private enum OfflineModeProbe {
  static func isOn(_ deps: MCPSettingsCatalog.Dependencies) -> Bool {
    deps.defaults.bool(forKey: UserDefaultsKeys.offlineModeEnabled)
  }
}

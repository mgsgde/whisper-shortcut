import Foundation

/// Renewed consent before Dictate Prompt may send screen context on an edit turn
/// (text is selected). Existing installs that already opted in to compose-only
/// context stay pending until the user agrees to the wider scope.
enum PromptSelectionContextConsent {
  enum Kind: CaseIterable {
    case fieldText
    case windowImage

    var settingKey: String {
      switch self {
      case .fieldText: return UserDefaultsKeys.promptSendsFocusedFieldText
      case .windowImage: return UserDefaultsKeys.screenshotInPromptMode
      }
    }

    var pendingKey: String {
      switch self {
      case .fieldText: return UserDefaultsKeys.promptFieldTextSelectionConsentPending
      case .windowImage: return UserDefaultsKeys.promptWindowImageSelectionConsentPending
      }
    }
  }

  /// Once: every kind whose setting is already on becomes pending. Then the flag is set.
  static func migrateIfNeeded(in defaults: UserDefaults = .standard) {
    guard !defaults.bool(forKey: UserDefaultsKeys.didMigratePromptSelectionContextConsent) else { return }
    for kind in Kind.allCases where settingIsOn(kind, in: defaults) {
      defaults.set(true, forKey: kind.pendingKey)
    }
    defaults.set(true, forKey: UserDefaultsKeys.didMigratePromptSelectionContextConsent)
  }

  /// True only after migration and when this kind is not waiting for renewed consent.
  /// Fails closed before `migrateIfNeeded` has run.
  static func coversSelection(_ kind: Kind, in defaults: UserDefaults = .standard) -> Bool {
    guard defaults.bool(forKey: UserDefaultsKeys.didMigratePromptSelectionContextConsent) else {
      return false
    }
    return !defaults.bool(forKey: kind.pendingKey)
  }

  static func grant(_ kind: Kind, in defaults: UserDefaults = .standard) {
    defaults.set(false, forKey: kind.pendingKey)
  }

  /// Kinds whose setting is on and that are still waiting for renewed consent.
  static func pendingKinds(in defaults: UserDefaults = .standard) -> [Kind] {
    Kind.allCases.filter { settingIsOn($0, in: defaults) && defaults.bool(forKey: $0.pendingKey) }
  }

  static func shouldAsk(in defaults: UserDefaults = .standard) -> Bool {
    !defaults.bool(forKey: UserDefaultsKeys.askedPromptSelectionContextConsent)
      && !pendingKinds(in: defaults).isEmpty
  }

  static func markAsked(in defaults: UserDefaults = .standard) {
    defaults.set(true, forKey: UserDefaultsKeys.askedPromptSelectionContextConsent)
  }

  private static func settingIsOn(_ kind: Kind, in defaults: UserDefaults) -> Bool {
    defaults.bool(forKey: kind.settingKey, default: false)
  }
}

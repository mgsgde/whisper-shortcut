import XCTest

@testable import WhisperShortcut_AppStore

/// `SettingTexts` is the one table of Settings titles and captions. The catalog is built the
/// same way `MCPConfigToolsTests` builds it: fake `Dependencies` via `MCPTestEnv`, never `.live`.
final class SettingTextsTests: XCTestCase {

  private func catalog() -> [MCPSetting] {
    MCPTestEnv().settingsCatalog
  }

  private func isBoolOrEnum(_ setting: MCPSetting) -> Bool {
    switch setting.kind {
    case .bool, .enumeration: return true
    default: return false
    }
  }

  func testIDsAreUniqueAndTextsAreNonEmpty() {
    let ids = SettingTexts.all.map(\.id)
    XCTAssertEqual(Set(ids).count, ids.count)
    for text in SettingTexts.all {
      XCTAssertFalse(text.englishTitle.isEmpty, text.id)
      XCTAssertFalse(text.englishCaption.isEmpty, text.id)
    }
  }

  func testEverySettingTextIDIsACatalogID() {
    let catalogIDs = Set(catalog().map(\.id))
    for text in SettingTexts.all {
      XCTAssertTrue(catalogIDs.contains(text.id), text.id)
    }
  }

  func testBoolAndEnumSettingsAreMigratedOrPendingNeverBoth() {
    for setting in catalog() where isBoolOrEnum(setting) {
      let migrated = SettingTexts.byID[setting.id] != nil
      let pending = SettingTexts.pendingCatalogIDs.contains(setting.id)
      XCTAssertTrue(migrated != pending, setting.id)
    }
    // shrink-only
    XCTAssertLessThanOrEqual(SettingTexts.pendingCatalogIDs.count, 33)
  }

  /// Every caption is an existing string-catalog key, with a German translation, so moving the
  /// literal into `SettingTexts` does not drop the translation the Settings row already had.
  func testCaptionKeysHaveGermanTranslations() throws {
    let url = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("WhisperShortcut/Localizable.xcstrings")
    let data = try Data(contentsOf: url)
    let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let strings = try XCTUnwrap(root["strings"] as? [String: Any])
    for text in SettingTexts.all {
      let entry = try XCTUnwrap(strings[text.englishCaption] as? [String: Any], "missing caption key for \(text.id)")
      let locs = try XCTUnwrap(entry["localizations"] as? [String: Any], text.id)
      let de = try XCTUnwrap(locs["de"] as? [String: Any], "\(text.id) caption has no de translation")
      if let unit = de["stringUnit"] as? [String: Any] {
        XCTAssertEqual(unit["state"] as? String, "translated", text.id)
        XCTAssertFalse((unit["value"] as? String ?? "").isEmpty, text.id)
      }
    }
  }

  func testFieldHintJSONDescriptionIsTheCaption() {
    guard let setting = catalog().first(where: { $0.id == "dictation.field_hint" }) else {
      return XCTFail("dictation.field_hint missing from the catalog")
    }
    let json = MCPConfigTools.settingJSON(setting)
    XCTAssertEqual(json["description"] as? String, SettingTexts.fieldHint.englishCaption)
  }
}

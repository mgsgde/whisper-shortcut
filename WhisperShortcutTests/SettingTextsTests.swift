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

  func testFieldHintJSONDescriptionIsTheCaption() {
    guard let setting = catalog().first(where: { $0.id == "dictation.field_hint" }) else {
      return XCTFail("dictation.field_hint missing from the catalog")
    }
    let json = MCPConfigTools.settingJSON(setting)
    XCTAssertEqual(json["description"] as? String, SettingTexts.fieldHint.englishCaption)
  }
}

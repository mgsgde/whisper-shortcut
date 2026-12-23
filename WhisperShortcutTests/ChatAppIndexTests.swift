import XCTest

@testable import WhisperShortcut_AppStore

/// Cloud Chat's always-on app index. The catalog is built the same way `SettingSectionsTests`
/// builds it: fake `Dependencies` via `MCPTestEnv`, with `dictation.field_hint` swapped in when
/// the App Store catalog marks it unavailable.
final class ChatAppIndexTests: XCTestCase {

  /// The App Store catalog marks `dictation.field_hint` unavailable. Swap in a readable copy
  /// with the default off, the same way `SettingSectionsTests` does, so the assertions can
  /// see the id and its caption.
  private func catalogWithFieldHint() -> [MCPSetting] {
    var items = MCPTestEnv().settingsCatalog
    if let index = items.firstIndex(where: { $0.id == "dictation.field_hint" }),
      items[index].unavailableReason() != nil
    {
      items[index] = MCPSetting(
        id: "dictation.field_hint",
        title: SettingTexts.fieldHint.englishTitle,
        category: "dictation",
        kind: .bool,
        read: { false },
        validate: { _ in nil },
        apply: { _ in })
    }
    return items
  }

  func testHeadContainsFieldHintFeatureAndIsDeterministic() {
    let items = catalogWithFieldHint()
    let features = ["Dictate: Record speech."]
    let first = ChatAppIndex.head(features: features, catalog: items)
    let second = ChatAppIndex.head(features: features, catalog: items)
    XCTAssertEqual(first, second)
    XCTAssertTrue(first.contains("You cannot see the app's code"), first)
    XCTAssertTrue(first.contains("dictation.field_hint"), first)
    XCTAssertTrue(first.contains(SettingTexts.fieldHint.englishCaption), first)
    XCTAssertTrue(SettingTexts.fieldHint.inIndex)
    XCTAssertTrue(first.contains("- Dictate: Record speech."), first)
  }

  /// Captions of `inIndex` settings are in the head. Captions of the others stay out:
  /// `screenshot.save_enabled` has a caption, and it is not flagged.
  func testHeadIncludesIndexedCaptionAndOmitsUnindexed() {
    let head = ChatAppIndex.head(features: ["Dictate: Record speech."], catalog: MCPTestEnv().settingsCatalog)
    XCTAssertTrue(SettingTexts.temperature.inIndex)
    XCTAssertTrue(head.contains(SettingTexts.temperature.englishCaption), head)
    XCTAssertFalse(SettingTexts.screenshotSave.inIndex)
    XCTAssertFalse(head.contains(SettingTexts.screenshotSave.englishCaption), head)
  }

  func testTailBoolOffOmitsStringsAndLists() {
    let items = catalogWithFieldHint()
    let tail = ChatAppIndex.tail(catalog: items)
    XCTAssertTrue(tail.contains("dictation.field_hint=off"), tail)
    for setting in items {
      switch setting.kind {
      case .string, .stringList:
        XCTAssertFalse(tail.contains(setting.id), "\(setting.id) leaked into \(tail)")
      case .bool, .enumeration, .shortcut:
        break
      }
    }
  }

  func testTokenBudget() throws {
    guard let doc = OfflineChatAppContext.bundledFeatureDoc() else {
      throw XCTSkip("bundled feature doc is nil")
    }
    let features = OfflineChatAppContext.featureDigest(fromReadme: doc)
    let items = MCPTestEnv().settingsCatalog
    let head = ChatAppIndex.head(features: features, catalog: items)
    let tail = ChatAppIndex.tail(catalog: items)
    print("APP-INDEX-SIZE head=\(head.count) tail=\(tail.count)")
    // Measured 10016 after the 2026-12-02 caption move (~2.5k tokens); raise only on purpose.
    XCTAssertLessThanOrEqual(head.count, 10500)
    XCTAssertLessThanOrEqual(tail.count, 2500)
  }

  func testDumpIndex() throws {
    let doc = OfflineChatAppContext.bundledFeatureDoc() ?? ""
    let features = OfflineChatAppContext.featureDigest(fromReadme: doc)
    let items = MCPTestEnv().settingsCatalog
    let head = ChatAppIndex.head(features: features, catalog: items)
    let tail = ChatAppIndex.tail(catalog: items)
    print("APP-INDEX-BEGIN\n" + head + "\n" + tail + "\nAPP-INDEX-END")
  }
}

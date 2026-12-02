import XCTest

@testable import WhisperShortcut_AppStore

/// Section ids, the settings each section exposes, and the chat context block. The catalog is
/// built the same way `SettingTextsTests` builds it: fake `Dependencies` via `MCPTestEnv`.
final class SettingSectionsTests: XCTestCase {

  private func catalog() -> [MCPSetting] {
    MCPTestEnv().settingsCatalog
  }

  func testRawValuesAreUnique() {
    let raw = SettingSectionID.allCases.map(\.rawValue)
    XCTAssertEqual(Set(raw).count, raw.count)
  }

  func testSettingIDsAreCatalogIDsAndNotShared() {
    let catalogIDs = Set(catalog().map(\.id))
    var seen: [String: SettingSectionID] = [:]
    for section in SettingSectionID.allCases {
      for id in section.settingIDs {
        XCTAssertTrue(catalogIDs.contains(id), "\(section.rawValue) lists unknown id \(id)")
        if let other = seen[id] {
          XCTFail("\(id) is in both \(other.rawValue) and \(section.rawValue)")
        }
        seen[id] = section
      }
    }
    for id in catalogIDs {
      XCTAssertNotNil(seen[id], "catalog id \(id) is not in any section")
    }
  }

  func testEverySettingTextIsInASection() {
    let covered = Set(SettingSectionID.allCases.flatMap(\.settingIDs))
    for text in SettingTexts.all {
      XCTAssertTrue(covered.contains(text.id), text.id)
    }
  }

  func testFieldHintBlockContainsCaptionAndOff() {
    var items = catalog()
    let section = SettingSectionID.allCases.first { $0.settingIDs.contains("dictation.field_hint") }
    guard let section else { return XCTFail("no section holds dictation.field_hint") }
    // The App Store catalog marks this control unavailable (the section is not in that build).
    // Swap in a readable copy with the same id and the default off, so the block still carries
    // the caption. A direct-build catalog already reads the fake default.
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
    let block = SettingSectionContext.block(section: section, title: "Names from the Text Field", catalog: items)
    XCTAssertTrue(block.contains(SettingTexts.fieldHint.englishCaption), block)
    XCTAssertTrue(block.contains("off"), block)
  }

  func testStringSettingIsNotShared() {
    let items = catalog()
    guard let setting = items.first(where: { $0.id == "chat.openrouter_model_id" }) else {
      return XCTFail("chat.openrouter_model_id missing from the catalog")
    }
    guard let section = SettingSectionID.allCases.first(where: { $0.settingIDs.contains(setting.id) }) else {
      return XCTFail("no section holds \(setting.id)")
    }
    let block = SettingSectionContext.block(section: section, title: nil, catalog: items)
    XCTAssertTrue(block.contains("(not shared)"), block)
    if let raw = setting.read() as? String, !raw.isEmpty {
      XCTAssertFalse(block.contains(raw), block)
    }
  }

  func testChatSessionDecodesWithoutSettingsSectionID() throws {
    let json = """
      {"id":"11111111-1111-1111-1111-111111111111","lastUpdated":0,"messages":[]}
      """.data(using: .utf8)!
    let session = try JSONDecoder().decode(ChatSession.self, from: json)
    XCTAssertNil(session.settingsSectionID)
  }

  func testChatSessionSettingsSectionIDRoundTrips() throws {
    var session = ChatSession(id: UUID(uuidString: "22222222-2222-2222-2222-222222222222")!, lastUpdated: Date(timeIntervalSinceReferenceDate: 10), messages: [])
    session.settingsSectionID = SettingSectionID.dictationFieldHint.rawValue
    let data = try JSONEncoder().encode(session)
    let decoded = try JSONDecoder().decode(ChatSession.self, from: data)
    XCTAssertEqual(decoded.settingsSectionID, SettingSectionID.dictationFieldHint.rawValue)
  }
}

import AppKit
import Testing

@testable import WhisperShortcut_AppStore

/// A group whose rows all hide themselves left two separators on top of each other in the status
/// menu (fresh install, Dictation only). These pin which separators the refresh pass hides.
@Suite("Status menu separators")
@MainActor
struct StatusMenuSeparatorsTests {

  private func row(_ title: String, hidden: Bool = false) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
    item.isHidden = hidden
    return item
  }

  private func separator(tag: Int = 0, hidden: Bool = false) -> NSMenuItem {
    let item = NSMenuItem.separator()
    item.tag = tag
    item.isHidden = hidden
    return item
  }

  private func visibleShape(_ items: [NSMenuItem]) -> String {
    items.filter { !$0.isHidden }.map { $0.isSeparatorItem ? "-" : $0.title }.joined(separator: " ")
  }

  @Test("A group whose rows are all hidden leaves one separator, not two")
  func emptyGroupCollapses() {
    let items = [
      row("Dictate"), separator(), row("Copy Last", hidden: true), row("Recent", hidden: true),
      separator(), row("Settings…"),
    ]
    StatusMenuSeparators.hideRedundant(in: items)
    #expect(visibleShape(items) == "Dictate - Settings…")
  }

  @Test("A separator comes back once the group shows a row again")
  func separatorReturns() {
    let copyLast = row("Copy Last", hidden: true)
    let items = [row("Dictate"), separator(), copyLast, separator(), row("Settings…")]
    StatusMenuSeparators.hideRedundant(in: items)
    copyLast.isHidden = false
    StatusMenuSeparators.hideRedundant(in: items)
    #expect(visibleShape(items) == "Dictate - Copy Last - Settings…")
  }

  @Test("Leading and trailing separators are hidden")
  func edgesHidden() {
    let items = [separator(), row("Dictate"), separator()]
    StatusMenuSeparators.hideRedundant(in: items)
    #expect(visibleShape(items) == "Dictate")
  }

  @Test("Tagged separators keep the visibility their owner set")
  func taggedSeparatorsUntouched() {
    let ownedHidden = separator(tag: 42, hidden: true)
    let ownedShown = separator(tag: 43)
    let items = [row("Stop"), ownedShown, separator(), row("Dictate"), ownedHidden, row("Settings…")]
    StatusMenuSeparators.hideRedundant(in: items)
    #expect(ownedHidden.isHidden)
    #expect(!ownedShown.isHidden)
    #expect(visibleShape(items) == "Stop - Dictate Settings…")
  }
}

/// The starter lists are German medical terms; Settings offers them only to German dictation.
@Suite("Glossary starter lists")
struct GlossaryStarterListsOfferTests {
  @Test("Offered for German, and for Automatic on a German Mac only")
  func offeredForGermanOnly() {
    #expect(GlossaryStarterLists.isOffered(for: .de, preferredLanguages: ["en-US"]))
    #expect(!GlossaryStarterLists.isOffered(for: .en, preferredLanguages: ["de-DE"]))
    #expect(GlossaryStarterLists.isOffered(for: .auto, preferredLanguages: ["de-DE", "en-US"]))
    #expect(!GlossaryStarterLists.isOffered(for: .auto, preferredLanguages: ["en-US", "de-DE"]))
    #expect(!GlossaryStarterLists.isOffered(for: .auto, preferredLanguages: []))
  }
}

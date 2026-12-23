import Foundation
import Testing

@testable import WhisperShortcut_AppStore

/// The glossary used to be parsed in four places, and the copies disagreed on the `Terms:`
/// label, the word cap, and diacritics. These pin the one parser those readers now share.
@Suite("Glossary document")
struct GlossaryDocumentTests {

  private static let fiveWords = "Alpha Beta Gamma Delta Epsilon"
  private static let sixWords = "Alpha Beta Gamma Delta Epsilon Zeta"

  @Test("Terms label, both annotation languages, the word cap, and diacritics")
  func parseFixture() {
    let text = " Terms: \(Self.fiveWords), \(Self.sixWords)\n"
      + "Terms: Cursor\n"
      + "Godde (not \"Goedde, Gödde\")\n"
      + "Claude (nicht \"Cloud\")\n"
    let document = GlossaryDocument.parse(text)

    #expect(document.entries.map(\.term) == [
      Self.fiveWords, Self.sixWords, "Cursor", "Godde", "Claude",
    ])
    #expect(document.entries[0].term.split(separator: " ").count == GlossaryDocument.maxTermWords)
    #expect(GlossaryDocument.withinWordCap(document.entries[0].term))
    #expect(document.entries[1].term.split(separator: " ").count == GlossaryDocument.maxTermWords + 1)
    #expect(!GlossaryDocument.withinWordCap(document.entries[1].term))
    #expect(document.entries[3].rejectedSpellings == ["Goedde", "Gödde"])
    #expect(document.entries[4].rejectedSpellings == ["Cloud"])
    #expect(GlossaryDocument.fold("Gödde") == GlossaryDocument.fold("Godde"))
    #expect(GlossaryDocument.fold("Gödde") != GlossaryDocument.fold("Goedde"))
  }

  /// Deleting the `^\s*` from the shared prefix turns the indented label into a term.
  @Test("A leading space before Terms is not part of the term")
  func leadingSpaceBeforeTermsIsNotPartOfTheTerm() {
    #expect(GlossaryDocument.parse("  Terms: Pia").entries.map(\.term) == ["Pia"])
    #expect(GlossaryDocument.parse("Terms: Pia").entries.map(\.term) == ["Pia"])
    #expect(GlossaryDocument.termsLabel(on: "  Terms: Pia") == "  Terms: ")
  }

  @Test("Removing one member keeps the rest of the comma line, the label and other lines")
  func removeMember() {
    let text = "Terms: Christoph, Kimi, Wianco\n  Zuhause \nHause"
    let result = GlossaryDocument.removingEntries(["christoph"], from: text)
    #expect(result.text == "Terms: Kimi, Wianco\n  Zuhause \nHause")
    #expect(result.notFound.isEmpty)
  }

  @Test("An entry never matches a substring or the misheard form in an annotation")
  func removeExactOnly() {
    let text = "Zuhause\nWianco (not \"Vianco\")"
    #expect(GlossaryDocument.removingEntries(["Hause"], from: text).notFound == ["Hause"])
    #expect(GlossaryDocument.removingEntries(["Vianco"], from: text).notFound == ["Vianco"])
    #expect(GlossaryDocument.removingEntries(["Hause"], from: "Hause, Zuhause").text == "Zuhause")
  }

  @Test("An annotated line goes by its term or by the whole line")
  func removeAnnotated() {
    let line = "Wianco (not \"Vianco\", \"Viancko\")"
    #expect(GlossaryDocument.removingEntries(["Wianco"], from: "Kimi\n" + line).text == "Kimi")
    #expect(GlossaryDocument.removingEntries([line], from: "Kimi\n" + line).text == "Kimi")
    #expect(GlossaryDocument.removingEntries(["A"], from: "A, " + line).text == line)
  }

  @Test("Several entries go at once, every match of each")
  func removeSeveral() {
    let result = GlossaryDocument.removingEntries(["Woche", "Haus"], from: "Woche, Kimi\nHaus\nwoche")
    #expect(result.text == "Kimi")
    #expect(result.notFound.isEmpty)
  }

  @Test("An unknown entry is reported, so the whole call can be refused")
  func removeUnknown() {
    #expect(GlossaryDocument.removingEntries(["Kimi", "Nope"], from: "Kimi").notFound == ["Nope"])
  }

  @Test("Fold matches POSIX, including the Turkish I that a Turkish locale would split")
  func foldIsLocaleIndependent() {
    #expect(GlossaryDocument.fold("I") == "i")
    #expect(GlossaryDocument.fold("İ") == "i")
    let turkishI = "I".folding(
      options: [.diacriticInsensitive, .caseInsensitive],
      locale: Locale(identifier: "tr_TR"))
    #expect(turkishI != "i")
    #expect(GlossaryDocument.fold("I") != turkishI)
  }
}

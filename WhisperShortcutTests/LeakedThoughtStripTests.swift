import Foundation
import Testing
@testable import WhisperShortcut_AppStore

/// Gemini sometimes writes its reasoning into the visible answer between `start_thought` and
/// `end_thought`. `ChatViewModel` is `@MainActor`, and so is this static.
@MainActor
@Suite("Leaked thought strip")
struct LeakedThoughtStripTests {

  @Test("Text without markers is unchanged, apart from the leading whitespace trim")
  func noMarkersUnchanged() {
    #expect(ChatViewModel.stripLeakedThoughtTokens("Hello there") == "Hello there")
    #expect(ChatViewModel.stripLeakedThoughtTokens("Hello\nthere") == "Hello\nthere")
    #expect(ChatViewModel.stripLeakedThoughtTokens("  \nHello") == "Hello")
  }

  @Test("A full block at the start is removed and the answer is kept")
  func fullBlockAtStartRemoved() {
    let leaked = """
    start_thought
    Context: Work Chat (Teams) with colleague Mark.
    Wait, let's keep it close to dictation.
    end_thought
    Thanks Mark, I'll send the notes.
    """
    #expect(ChatViewModel.stripLeakedThoughtTokens(leaked) == "Thanks Mark, I'll send the notes.")
  }

  @Test("An end_thought with no opener drops the prefix")
  func orphanEndThoughtDropsPrefix() {
    let leaked = """
    Context: Work Chat with colleague Mark.
    Wait, let's keep it close to dictation.
    end_thought
    Thanks Mark, I'll send the notes.
    """
    #expect(ChatViewModel.stripLeakedThoughtTokens(leaked) == "Thanks Mark, I'll send the notes.")
  }

  @Test("A start_thought with no closer drops the tail")
  func unclosedStartThoughtDropsTail() {
    let leaked = "Thanks Mark, I'll send the notes.\nstart_thought\nStill checking the spelling."
    #expect(ChatViewModel.stripLeakedThoughtTokens(leaked) == "Thanks Mark, I'll send the notes.\n")
  }

  @Test("Two blocks are both removed")
  func twoBlocksRemoved() {
    let leaked = "start_thought first end_thought Hello start_thought second end_thought there"
    #expect(ChatViewModel.stripLeakedThoughtTokens(leaked) == "Hello  there")
  }

  @Test("An orphan end_thought before an unclosed start_thought is still removed")
  func orphanEndBeforeUnclosedStart() {
    #expect(ChatViewModel.stripLeakedThoughtTokens("A end_thought B start_thought C") == "B")
  }

  @Test("The thought flag decodes on a response part")
  func thoughtFlagDecodes() throws {
    let response = try Self.decodeResponse(
      #"{"candidates":[{"content":{"parts":[{"text":"thinking...","thought":true},{"text":"Hallo Mark"}]}}]}"#)
    let parts = response.candidates[0].content.parts
    #expect(parts[0].thought == true)
    #expect(parts[1].thought == nil)
  }

  @Test("Dictate Prompt text skips thought parts")
  func dictatePromptSkipsThoughtParts() throws {
    let response = try Self.decodeResponse(
      #"{"candidates":[{"content":{"parts":[{"text":"thinking...","thought":true},{"text":"Hallo Mark"}]}}]}"#)
    #expect(SpeechService.dictatePromptText(from: response) == "Hallo Mark")
  }

  @Test("Dictate Prompt text strips a leaked thought block in a single part")
  func dictatePromptStripsLeakedBlock() throws {
    let response = try Self.decodeResponse(
      #"{"candidates":[{"content":{"parts":[{"text":"start_thought Check spelling... end_thought\nHallo Mark"}]}}]}"#)
    #expect(SpeechService.dictatePromptText(from: response) == "Hallo Mark")
  }

  private static let exampleAPlanning = """
    Notice from the audio:
    "Hi Christina, wir haben ...?"

    User voice style:
    Hi Kristina,
    Work chat register, informal.
    Keep it concise and clear.
    """

  private static let exampleAAnswer =
    "Hi Christina, wir haben für die IT mal drei Telekom SIM-Karten bestellt. Kannst du mal schauen, was das im Monat kostet?"

  private static let exampleBPlanning = """
    The user dictates an email to "Herr Irion".
    Content:
    - Two open mediCAD invoices

    Formatting:
    - E-Mail style

    Details:
    "Hallo Herr Irion, ..."

    Check prompt constraints:
    - No markdown bold/headers.
    - Return ONLY plain text.
    """

  private static let exampleBAnswer = """
    Hallo Herr Irion,

    bei mir liegen noch zwei offene Rechnungen.

    Mit freundlichen Grüßen
    """

  @Test("Example A as two parts drops the planning part")
  func exampleATwoParts() {
    #expect(LeakedPlanningStrip.strip(parts: [Self.exampleAPlanning, Self.exampleAAnswer]) == Self.exampleAAnswer)
  }

  @Test("Example B as two parts drops the planning part")
  func exampleBTwoParts() {
    #expect(LeakedPlanningStrip.strip(parts: [Self.exampleBPlanning, Self.exampleBAnswer]) == Self.exampleBAnswer)
  }

  @Test("Example B glued into one part keeps the email")
  func exampleBOnePart() {
    #expect(LeakedPlanningStrip.strip(parts: [Self.exampleBPlanning + Self.exampleBAnswer]) == Self.exampleBAnswer)
  }

  @Test("Example A glued into one part keeps the message")
  func exampleAOnePart() {
    #expect(LeakedPlanningStrip.strip(parts: [Self.exampleAPlanning + Self.exampleAAnswer]) == Self.exampleAAnswer)
  }

  @Test("A normal German answer is unchanged")
  func germanAnswerUnchanged() {
    let answer = "Hallo Mark,\n\nkurz: Danke."
    #expect(LeakedPlanningStrip.strip(parts: [answer]) == answer)
    #expect(LeakedPlanningStrip.looksLikePlanning("Hallo Herr Irion,") == false)
    #expect(LeakedPlanningStrip.looksLikePlanning("Betreff: Rechnung") == false)
  }

  @Test("A two-part answer that is not planning is joined")
  func normalTwoPartsJoined() {
    #expect(LeakedPlanningStrip.strip(parts: ["Hallo ", "Mark"]) == "Hallo Mark")
  }

  @Test("A Formatting label with no glue point is unchanged")
  func formattingWithoutGlueUnchanged() {
    let text = "Formatting: keep this whole note."
    #expect(LeakedPlanningStrip.strip(parts: [text]) == text)
  }

  @Test("A planning part is dropped even when the answer is not glued to it")
  func separatePlanningPartWithoutGlue() {
    let planning = "Notice from the audio:\n\"Hi?\""
    let answer = "Hi Christina, danke."
    #expect(LeakedPlanningStrip.strip(parts: [planning, answer]) == answer)
  }

  @Test("When every part is planning, the joined text is kept")
  func allPlanningPartsUnchanged() {
    let parts = ["Plan: draft the note.", "Formatting: plain text."]
    #expect(LeakedPlanningStrip.strip(parts: parts) == parts.joined())
  }

  @Test("A glue point accepts Unicode uppercase letters")
  func gluePointAcceptsUnicodeUppercase() {
    #expect(LeakedPlanningStrip.strip(parts: ["Check constraints: note.Ähne"]) == "Ähne")
    #expect(LeakedPlanningStrip.strip(parts: ["Check constraints: note.Öl"]) == "Öl")
    #expect(LeakedPlanningStrip.strip(parts: ["Check constraints: note.Übung"]) == "Übung")
  }

  @Test("The Dictate Prompt agent reply drops a Plan / The user block")
  func agentReplyDropsPlanningBlock() {
    let raw = """
    Plan: write a short greeting.
    The user asked for a hello.

    Hallo Mark
    """
    #expect(SpeechService.cleanedDictatePromptText(parts: [raw]) == "Hallo Mark")
    #expect(SpeechService.cleanedDictatePromptText(parts: ["The user wants a greeting.\n\nHallo Mark"]) == "Hallo Mark")
  }

  @Test("Dictate Prompt drops a separate planning part before pasting")
  func dictatePromptDropsSeparatePlanningPart() throws {
    let response = try Self.decodeResponse(
      #"{"candidates":[{"content":{"parts":[{"text":"Notice from the audio:\n\"Hi?\""},{"text":"Hi Christina, danke."}]}}]}"#)
    #expect(SpeechService.dictatePromptText(from: response) == "Hi Christina, danke.")
  }

  @Test("A glue point after an abbreviation or a short word never cuts a real answer")
  func abbreviationsDoNotCut() {
    let usOffice = "Task: Ship it to the U.S. office"
    #expect(LeakedPlanningStrip.strip(parts: [usOffice]) == usOffice)
    let doctor = "Details: call Dr.Meyer tomorrow"
    #expect(LeakedPlanningStrip.strip(parts: [doctor]) == doctor)
    let clearOffice = "Selected text: Ship it to the U.S.Office today"
    #expect(LeakedPlanningStrip.strip(parts: [clearOffice]) == clearOffice)
    let clearDoctor = "Check constraints: call Dr.Meyer tomorrow"
    #expect(LeakedPlanningStrip.strip(parts: [clearDoctor]) == clearDoctor)
  }

  @Test("A glued leak after a lowercase word or a digit still cuts")
  func gluedLeakAfterWordOrDigitCuts() {
    #expect(
      LeakedPlanningStrip.strip(parts: ["Check constraints: rewrite the email politely.Hello Anna, thanks"])
        == "Hello Anna, thanks")
    #expect(
      LeakedPlanningStrip.strip(parts: ["Selected text: list 2025.Results follow"]) == "Results follow")
  }

  private static let kathrinPlanning = """
    - Selected text: A message from Kathrin asking Martin if he wants to rejoin the "Kulturgruppe".
    - Voice instruction: "Formuliere mir eine Nachricht, dass ich mich für das Reinschnuppern bedanken möchte."
    - Task: Respond to Kathrin based on the prompt. Keep tone appropriate (friendly, polite, addressed to Kathrin).
    - Output: The message Martin writes back.

    Drafting:
    Hallo Kathrin,

    vielen Dank für deine Nachricht und nochmals danke, dass ich damals reinschnuppern durfte.

    Leider schaffe ich es zeitlich nicht mehr, wieder dazuzustoßen. Ich wünsche euch mit der Kulturgruppe aber weiterhin viel Erfolg und alles Gute!

    Viele Grüße
    MartinHallo Kathrin,

    vielen Dank für deine Nachricht und nochmals danke, dass ich damals bei euch reinschnuppern durfte.

    Leider kriege ich es zeitlich einfach nicht mehr unter und werde daher nicht wieder dazustoßen können. Ich wünsche euch mit der Kulturgruppe aber weiterhin viel Erfolg!

    Herzliche Grüße
    Martin
    """

  private static let kathrinLastLetter = """
    Hallo Kathrin,

    vielen Dank für deine Nachricht und nochmals danke, dass ich damals bei euch reinschnuppern durfte.

    Leider kriege ich es zeitlich einfach nicht mehr unter und werde daher nicht wieder dazustoßen können. Ich wünsche euch mit der Kulturgruppe aber weiterhin viel Erfolg!

    Herzliche Grüße
    Martin
    """

  @Test("A bulleted plan with a glued second letter keeps the last letter")
  func bulletedPlanGluedSecondLetterKeepsLast() {
    #expect(LeakedPlanningStrip.strip(parts: [Self.kathrinPlanning]) == Self.kathrinLastLetter)
  }

  @Test("A bulleted plan whose second letter starts on its own line keeps the last letter")
  func bulletedPlanSeparatedSecondLetterKeepsLast() {
    let raw = Self.kathrinPlanning.replacingOccurrences(
      of: "MartinHallo Kathrin,", with: "Martin\nHallo Kathrin,")
    #expect(raw.contains("Martin\nHallo Kathrin,"))
    #expect(LeakedPlanningStrip.strip(parts: [raw]) == Self.kathrinLastLetter)
  }

  @Test("Two bulleted planning labels are dropped and the answer is kept")
  func twoBulletedLabelsDropPlanning() {
    let raw = "- Selected text: a mail.\n- Task: Reply politely.\n\nHallo Anna,\n\ndanke dir!"
    #expect(LeakedPlanningStrip.strip(parts: [raw]) == "Hallo Anna,\n\ndanke dir!")
  }

  @Test("A repeated opening line without planning is unchanged")
  func repeatedOpeningWithoutPlanningUnchanged() {
    let raw = "Hallo Team,\n\nPunkt eins.\n\nHallo Team,\n\nPunkt zwei."
    #expect(LeakedPlanningStrip.strip(parts: [raw]) == raw)
  }

  @Test("A shopping list and a single Output bullet are unchanged")
  func plainBulletsUnchanged() {
    let shopping = "- Milch\n- Brot\n- Eier"
    #expect(LeakedPlanningStrip.strip(parts: [shopping]) == shopping)
    let oneOutput = "- Output: 5 Stück pro Tag"
    #expect(LeakedPlanningStrip.strip(parts: [oneOutput]) == oneOutput)
  }

  @Test("One bulleted label in a list is not planning")
  func singleBulletedLabelUnchanged() {
    let raw = "- Task: Angebot schreiben\n- Montag anrufen\n\nNotizen zum Kunden"
    #expect(LeakedPlanningStrip.strip(parts: [raw]) == raw)
  }

  @Test("Two variants without a draft header are both kept")
  func twoVariantsWithoutDraftHeaderKept() {
    let raw = """
      - Selected text: two variants.
      - Output: both.

      Hallo Kathrin,

      Variante eins.

      Hallo Kathrin,

      Variante zwei.
      """
    let kept = """
      Hallo Kathrin,

      Variante eins.

      Hallo Kathrin,

      Variante zwei.
      """
    #expect(LeakedPlanningStrip.strip(parts: [raw]) == kept)
  }

  @Test(
    "A real answer that only resembles planning stays whole",
    arguments: [
      "The user cannot log in since the last update.\n\nSteps to reproduce: open the app and press login.",
      "The user interface is slow.\n\nPlease check the settings page first.",
      "Task: Fix the login on Safari.\nDetails: It fails since Monday.\n\nPlease reply by Friday.",
      "Content: Quarterly report\nFormatting: A4\n\nPlease print it twice.",
      "Plan: Kontrolle in zwei Wochen.Medikation: Ibuprofen",
      "Plan: Kontrolle in zwei Wochen, Labor.\n\nMedikation: Ibuprofen",
      "Details: siehe Anhang.\n\nViele Grüße",
      "- Task: Angebot schreiben\n- Output: PDF\n\nBitte bis Freitag.",
      "Draft: Vertrag Nord.\n\nBitte prüfen.",
    ])
  func realAnswersStayWhole(text: String) {
    #expect(SpeechService.cleanedDictatePromptText(parts: [text]) == text)
  }

  @Test("Separate parts with only weak labels are joined unchanged")
  func weakSeparatePartsJoined() {
    let parts = ["Plan: Kontrolle in zwei Wochen.\n\n", "Medikation: Ibuprofen"]
    #expect(LeakedPlanningStrip.strip(parts: parts) == parts.joined())
  }

  @Test("A glue-like spot inside the answer never cuts it")
  func glueInsideAnswerNeverCuts() {
    let answer = "Hallo Anna,\n\nTermin:Montag 10 Uhr"
    #expect(LeakedPlanningStrip.strip(parts: ["The user wants a note.\n\n" + answer]) == answer)
    let drafted = "- Selected text: a mail.\n- Task: reply.\n\nDrafting:\n" + answer
    #expect(LeakedPlanningStrip.strip(parts: [drafted]) == answer)
  }

  @Test("A glue point inside the planning notes still cuts")
  func glueInsideNotesCuts() {
    let raw = "Check constraints:\n- Return ONLY plain text.Hallo Herr Irion,\n\nbis morgen."
    #expect(LeakedPlanningStrip.strip(parts: [raw]) == "Hallo Herr Irion,\n\nbis morgen.")
  }

  private static func decodeResponse(_ json: String) throws -> GeminiChatResponse {
    try JSONDecoder().decode(GeminiChatResponse.self, from: Data(json.utf8))
  }
}

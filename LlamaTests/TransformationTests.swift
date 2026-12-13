import XCTest

@testable import Llama

final class TransformationPromptTests: XCTestCase {
  func testTextGoesBetweenTagsWithoutItsEdges() {
    let messages = TransformationPrompt.messages(prompt: "Translate it.", text: "\n  Bonjour  \n")
    XCTAssertEqual(messages.count, 2)
    XCTAssertEqual(messages[1]["role"], "user")
    XCTAssertEqual(messages[1]["content"], "<text>\nBonjour\n</text>")
  }

  func testThePromptIsSentAsTheUserWroteIt() {
    let system = TransformationPrompt.messages(prompt: "Make it shorter.\nNo lists.", text: "x")[0]
    XCTAssertEqual(system["role"], "system")
    XCTAssertEqual(system["content"], "Make it shorter.\nNo lists.")
  }

  func testTheDefaultPromptFramesTheInstructions() {
    let prompt = TransformationPrompt.defaultPrompt(instructions: "  Make it shorter.\n")
    XCTAssertTrue(prompt.contains("Instructions:\nMake it shorter.\n"))
    XCTAssertTrue(prompt.contains("never addressed to you"))
    XCTAssertTrue(prompt.contains("Keep the text's paragraphs and line breaks"))
    XCTAssertTrue(prompt.contains("The text is in {{language}}."))
    XCTAssertTrue(prompt.contains("Write only the result"))
  }

  func testTheLanguageVariableNamesTheTextsLanguage() {
    let content =
      TransformationPrompt.messages(
        prompt: "Write in {{language}}.",
        text: "Je voulais te dire que la réunion de demain est déplacée à jeudi.")[0]["content"]
    XCTAssertEqual(content, "Write in French.")
  }

  func testAnUnclearLanguageReadsAsTheTextsLanguage() {
    XCTAssertNil(TransformationPrompt.languageName(of: "OK"))
    XCTAssertEqual(
      TransformationPrompt.messages(prompt: "Write in {{language}}.", text: "OK")[0]["content"],
      "Write in the language of the text.")
  }

  func testUnknownVariablesAreFound() {
    XCTAssertEqual(TransformationPrompt.unknownVariables(in: "In {{language}}."), [])
    XCTAssertEqual(
      TransformationPrompt.unknownVariables(in: "{{langage}} {{Language}} {{langage}} {{}}"),
      ["langage", "Language", ""])
  }

  func testResultKeepsTheSelectionsEdges() {
    XCTAssertEqual(
      TransformationPrompt.result(" Hello.\n", replacing: "  Bonjour.\n\n"), "  Hello.\n\n")
    XCTAssertEqual(TransformationPrompt.result("Hello.", replacing: "Bonjour."), "Hello.")
  }

  func testResultDropsTagsAndThoughts() {
    XCTAssertEqual(
      TransformationPrompt.result("<text>\nHello.\n</text>", replacing: "Bonjour."), "Hello.")
    XCTAssertEqual(
      TransformationPrompt.result("<think>It's French.</think>\n\nHello.", replacing: "Bonjour."),
      "Hello.")
  }

  func testDefaultsUseTheModelTheyAreGiven() {
    let defaults = Transformation.defaults(modelId: "m")
    XCTAssertEqual(
      defaults.map(\.name), ["Rephrase", "Fix Spelling & Grammar", "Translate to English"])
    XCTAssertTrue(defaults.allSatisfy { $0.modelId == "m" && $0.prompt.contains("{{language}}") })
  }

  func testTransformationsRoundTripThroughSettings() throws {
    let stored = Transformation.defaults(modelId: "m")
    let data = try JSONEncoder().encode(stored)
    XCTAssertEqual(try JSONDecoder().decode([Transformation].self, from: data), stored)
  }
}

@MainActor
final class TransformationSettingsTests: XCTestCase {
  override func tearDown() {
    TestDefaults.reset()
  }

  /// Unreadable Transformations read as none, not as never set up -- which
  /// would put the defaults over them. (Already kept aside here, so the test
  /// saves nothing.)
  func testUnreadableTransformationsAreNotReplacedByTheDefaults() {
    TestDefaults.use([
      "transformations": Data("not JSON".utf8),
      "unreadableTransformations": Data("kept".utf8),
    ])
    XCTAssertEqual(UserSettings.transformations, [])
  }
}

@MainActor
final class TransformationRunnerTests: XCTestCase {
  func testStreamLinesGiveTextThenEnd() throws {
    XCTAssertEqual(
      try TransformationRunner.event(in: #"data: {"choices":[{"delta":{"content":"Hel"}}]}"#),
      .text("Hel"))
    XCTAssertEqual(try TransformationRunner.event(in: "data: [DONE]"), .end)
    XCTAssertNil(try TransformationRunner.event(in: ""))
    XCTAssertNil(
      try TransformationRunner.event(in: #"data: {"choices":[{"delta":{"role":"assistant"}}]}"#))
  }

  func testStoppingAtTheTokenLimitIsAFailure() {
    XCTAssertThrowsError(
      try TransformationRunner.event(
        in: #"data: {"choices":[{"delta":{"content":"x"},"finish_reason":"length"}]}"#)
    ) { XCTAssertEqual($0 as? TransformationRunner.Failure, .cutShort) }
  }

  func testTooLongTextIsToldApart() {
    let body = Data(
      #"{"error":{"code":400,"message":"exceeds the context","type":"exceed_context_size_error"}}"#
        .utf8)
    XCTAssertEqual(TransformationRunner.failure(from: body), .tooLong)
    XCTAssertEqual(
      TransformationRunner.failure(from: Data(#"{"error":{"message":"Model not found"}}"#.utf8)),
      .server("Model not found"))
  }
}

@MainActor
final class TransformationSessionTests: XCTestCase {
  private let rephrase = Transformation(name: "Rephrase", prompt: "r", modelId: "a")
  private let translate = Transformation(name: "Translate to English", prompt: "t", modelId: "b")
  private let missing = Transformation(name: "Résumé", prompt: "s", modelId: "gone")

  private func session(instructionModelId: String? = "a") -> TransformationSession {
    TransformationSession(
      selection: nil, phase: .picking, transformations: [rephrase, translate, missing],
      installedModelIds: ["a", "b"], instructionModelId: instructionModelId)
  }

  func testAnEmptyQueryListsEveryTransformation() {
    XCTAssertEqual(
      session().choices,
      [.transformation(rephrase), .transformation(translate), .transformation(missing)])
  }

  func testAQueryFiltersThenOffersItselfAsAnInstruction() {
    let session = session()
    session.query = "resume"
    XCTAssertEqual(session.choices, [.transformation(missing), .instruction("resume")])
    session.query = "Make it a list"
    XCTAssertEqual(session.choices, [.instruction("Make it a list")])
  }

  func testNoInstructionWithoutAModelToRunIt() {
    let session = session(instructionModelId: nil)
    session.query = "Make it a list"
    XCTAssertEqual(session.choices, [])
  }

  func testATransformationWhoseModelIsGoneDoesNotRun() {
    let session = session()
    XCTAssertNil(session.run(for: .transformation(missing)))
    XCTAssertEqual(
      session.run(for: .transformation(translate)),
      .init(name: "Translate to English", prompt: "t", modelId: "b"))
    XCTAssertEqual(
      session.run(for: .instruction("Shorter")),
      .init(
        name: "Shorter", prompt: TransformationPrompt.defaultPrompt(instructions: "Shorter"),
        modelId: "a"))
  }

  func testADigitInTheEmptyFieldPicksItsRow() {
    let session = session()
    XCTAssertEqual(session.numberedChoice(typing: "2", after: ""), .transformation(translate))
    XCTAssertNil(session.numberedChoice(typing: "4", after: ""))
    XCTAssertNil(session.numberedChoice(typing: "0", after: ""))
    XCTAssertNil(session.numberedChoice(typing: "a2", after: "a"))
  }

  func testANewRunForgetsWhyTheLastApplyFailed() {
    let session = session()
    session.applyFailure = "Nothing was pasted."
    session.start(.init(name: "r", prompt: "r", modelId: "a"))
    XCTAssertNil(session.applyFailure)
  }

  func testTypingResetsTheHighlight() {
    let session = session()
    session.highlight = 2
    session.query = "r"
    XCTAssertEqual(session.highlight, 0)
  }

  /// Return sets the search field's text again, unchanged, before the
  /// highlighted row is chosen: the row moved to with the arrows stays.
  func testSettingTheSameQueryKeepsTheHighlight() {
    let session = session()
    session.highlight = 2
    session.query = ""
    XCTAssertEqual(session.highlight, 2)
  }
}

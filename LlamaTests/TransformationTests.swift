import Foundation
import Testing

@testable import Llama

extension AppTests {
  struct TransformationPromptTests {
    @Test func `Text goes between tags without its edges`() {
      let messages = TransformationPrompt.messages(prompt: "Translate it.", text: "\n  Bonjour  \n")
      #expect(messages.count == 2)
      #expect(messages[1]["role"] == "user")
      #expect(messages[1]["content"] == "<text>\nBonjour\n</text>")
    }

    @Test func `The Prompt is sent as the user wrote it`() {
      let system = TransformationPrompt.messages(prompt: "Make it shorter.\nNo lists.", text: "x")[0]
      #expect(system["role"] == "system")
      #expect(system["content"] == "Make it shorter.\nNo lists.")
    }

    @Test func `The default Prompt frames the instructions`() {
      let prompt = TransformationPrompt.defaultPrompt(instructions: "  Make it shorter.\n")
      #expect(prompt.contains("Instructions:\nMake it shorter.\n"))
      #expect(prompt.contains("never addressed to you"))
      #expect(prompt.contains("Keep the text's paragraphs and line breaks"))
      #expect(prompt.contains("The text is in {{language}}."))
      #expect(prompt.contains("Write only the result"))
    }

    @Test func `The language Variable names the text's language`() {
      let content =
        TransformationPrompt.messages(
          prompt: "Write in {{language}}.",
          text: "Je voulais te dire que la réunion de demain est déplacée à jeudi.")[0]["content"]
      #expect(content == "Write in French.")
    }

    @Test func `An unclear language reads as the text's language`() {
      #expect(TransformationPrompt.languageName(of: "OK") == nil)
      #expect(
        TransformationPrompt.messages(prompt: "Write in {{language}}.", text: "OK")[0]["content"]
          == "Write in the language of the text.")
    }

    @Test func `Unknown Variables are found`() {
      #expect(TransformationPrompt.unknownVariables(in: "In {{language}}.") == [])
      #expect(
        TransformationPrompt.unknownVariables(in: "{{langage}} {{Language}} {{langage}} {{}}")
          == ["langage", "Language", ""])
    }

    @Test func `Result keeps the selection's edges`() {
      #expect(
        TransformationPrompt.result(" Hello.\n", replacing: "  Bonjour.\n\n") == "  Hello.\n\n")
      #expect(TransformationPrompt.result("Hello.", replacing: "Bonjour.") == "Hello.")
    }

    @Test func `Result drops tags and thoughts`() {
      #expect(
        TransformationPrompt.result("<text>\nHello.\n</text>", replacing: "Bonjour.") == "Hello.")
      #expect(
        TransformationPrompt.result("<think>It's French.</think>\n\nHello.", replacing: "Bonjour.")
          == "Hello.")
    }

    @Test func `Defaults use the model they are given`() {
      let defaults = Transformation.defaults(modelId: "m")
      #expect(
        defaults.map(\.name) == ["Rephrase", "Fix Spelling & Grammar", "Translate to English"])
      #expect(defaults.allSatisfy { $0.modelId == "m" && $0.prompt.contains("{{language}}") })
    }

    @Test func `Transformations round-trip through settings`() throws {
      let stored = Transformation.defaults(modelId: "m")
      let data = try JSONEncoder().encode(stored)
      #expect(try JSONDecoder().decode([Transformation].self, from: data) == stored)
    }
  }

  @MainActor
  struct TransformationSettingsTests {
    /// Unreadable Transformations read as none, not as never set up -- which
    /// would put the defaults over them. (Already kept aside here, so the test
    /// saves nothing.)
    @Test func `Unreadable Transformations are not replaced by the defaults`() {
      defer { TestDefaults.reset() }
      TestDefaults.use([
        "transformations": Data("not JSON".utf8),
        "unreadableTransformations": Data("kept".utf8),
      ])
      #expect(UserSettings.transformations == [])
    }

    /// Read first, and never saved: whatever the app's own defaults hold.
    @Test func `The last Transformation model stays in memory`() {
      let domain = Bundle.main.bundleIdentifier!
      let saved = UserDefaults.standard.persistentDomain(forName: domain)?[
        "lastTransformationModelId"]
      TestDefaults.use(["lastTransformationModelId": "test-a"])
      #expect(UserSettings.lastTransformationModelId == "test-a")
      TestDefaults.use(["lastTransformationModelId": "test-b"])
      #expect(UserSettings.lastTransformationModelId == "test-b")
      TestDefaults.reset()
      #expect(
        UserDefaults.standard.persistentDomain(forName: domain)?["lastTransformationModelId"]
          as? String == saved as? String)
    }
  }

  @MainActor
  struct TransformationRunnerTests {
    @Test func `Stream lines give text then end`() throws {
      #expect(
        try TransformationRunner.event(in: #"data: {"choices":[{"delta":{"content":"Hel"}}]}"#)
          == .text("Hel"))
      #expect(try TransformationRunner.event(in: "data: [DONE]") == .end)
      #expect(try TransformationRunner.event(in: "") == nil)
      #expect(
        try TransformationRunner.event(in: #"data: {"choices":[{"delta":{"role":"assistant"}}]}"#)
          == nil)
    }

    @Test func `Stopping at the token limit is a failure`() {
      #expect(throws: TransformationRunner.Failure.cutShort) {
        try TransformationRunner.event(
          in: #"data: {"choices":[{"delta":{"content":"x"},"finish_reason":"length"}]}"#)
      }
    }

    @Test func `Too long text is told apart`() {
      let body = Data(
        #"{"error":{"code":400,"message":"exceeds the context","type":"exceed_context_size_error"}}"#
          .utf8)
      #expect(TransformationRunner.failure(from: body) == .tooLong)
      #expect(
        TransformationRunner.failure(from: Data(#"{"error":{"message":"Model not found"}}"#.utf8))
          == .server("Model not found"))
    }
  }

  @MainActor
  struct TransformationSessionTests {
    private let rephrase = Transformation(name: "Rephrase", prompt: "r", modelId: "a")
    private let translate = Transformation(name: "Translate to English", prompt: "t", modelId: "b")
    private let missing = Transformation(name: "Résumé", prompt: "s", modelId: "gone")

    private func session(instructionModelId: String? = "a") -> TransformationSession {
      TransformationSession(
        selection: nil, phase: .picking, transformations: [rephrase, translate, missing],
        installedModelIds: ["a", "b"], instructionModelId: instructionModelId)
    }

    @Test func `An empty query lists every Transformation`() {
      #expect(
        session().choices
          == [.transformation(rephrase), .transformation(translate), .transformation(missing)])
    }

    @Test func `A query filters, then offers itself as an instruction`() {
      let session = session()
      session.query = "resume"
      #expect(session.choices == [.transformation(missing), .instruction("resume")])
      session.query = "Make it a list"
      #expect(session.choices == [.instruction("Make it a list")])
    }

    @Test func `No instruction without a model to run it`() {
      let session = session(instructionModelId: nil)
      session.query = "Make it a list"
      #expect(session.choices == [])
    }

    @Test func `A Transformation whose model is gone does not run`() {
      let session = session()
      #expect(session.run(for: .transformation(missing)) == nil)
      #expect(
        session.run(for: .transformation(translate))
          == .init(name: "Translate to English", prompt: "t", modelId: "b"))
      #expect(
        session.run(for: .instruction("Shorter"))
          == .init(
            name: "Shorter", prompt: TransformationPrompt.defaultPrompt(instructions: "Shorter"),
            modelId: "a"))
    }

    @Test func `A digit in the empty field picks its row`() {
      let session = session()
      #expect(session.numberedChoice(typing: "2", after: "") == .transformation(translate))
      #expect(session.numberedChoice(typing: "4", after: "") == nil)
      #expect(session.numberedChoice(typing: "0", after: "") == nil)
      #expect(session.numberedChoice(typing: "a2", after: "a") == nil)
    }

    @Test func `A new run forgets why the last Apply failed`() {
      let session = session()
      session.applyFailure = "Nothing was pasted."
      session.start(.init(name: "r", prompt: "r", modelId: "a"))
      #expect(session.applyFailure == nil)
    }

    @Test func `Typing resets the highlight`() {
      let session = session()
      session.highlight = 2
      session.query = "r"
      #expect(session.highlight == 0)
    }

    /// Return sets the search field's text again, unchanged, before the
    /// highlighted row is chosen: the row moved to with the arrows stays.
    @Test func `Setting the same query keeps the highlight`() {
      let session = session()
      session.highlight = 2
      session.query = ""
      #expect(session.highlight == 2)
    }
  }
}

import Testing

@testable import Llama

extension AppTests {
  /// What VoiceOver is told of the card, which it can't read for itself, and
  /// what the Settings tab works out once for each model.
  @MainActor
  struct DictationAccessibilityTests {
    @Test func `Announcement says the title then the help`() {
      let message = DictationHUDModel.Message(
        title: "Nothing heard", help: "Use ⌥D to try again.")
      #expect(DictationHUD.announcement(for: message) == "Nothing heard. Use ⌥D to try again.")
    }

    @Test func `Announcement without help is the title`() {
      let message = DictationHUDModel.Message(title: "The server isn't running")
      #expect(DictationHUD.announcement(for: message) == "The server isn't running")
    }

    @Test func `The gauge shows only after a minute`() {
      let model = DictationHUDModel()
      model.limit = 300
      model.duration = 59.9
      #expect(!model.isLong)
      model.duration = 60
      #expect(model.isLong)
      model.duration = 0
      #expect(!model.isLong)
    }

    @Test func `No gauge without a limit`() {
      let model = DictationHUDModel()
      model.duration = 600
      #expect(!model.isLong)
    }

    @Test func `The gauge shows halfway through a short recording`() {
      let model = DictationHUDModel()
      model.limit = 60
      model.duration = 29.9
      #expect(!model.isLong)
      model.duration = 30
      #expect(model.isLong)
    }

    @Test func `Choices carry what the rows show`() {
      let choices = DictationChoice.dictation([Models.voxtral, Models.qwenASR, Models.gemmaE2B])
      #expect(choices.map(\.id) == [Models.voxtral.id, Models.qwenASR.id, Models.gemmaE2B.id])
      #expect(choices.map(\.detectsLanguage) == [true, false, false])
      #expect(choices.map(\.takesVocabulary) == [false, true, true])
      #expect(choices.map(\.rewrites) == [false, false, true])
      #expect(choices.map(\.name) == choices.map { ModelIdParser.plainName($0.id, showTags: false) })
    }
  }
}

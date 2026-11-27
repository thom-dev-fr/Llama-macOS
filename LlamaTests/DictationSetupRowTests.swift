import Testing

@testable import Llama

extension AppTests {
  @MainActor
  struct DictationSetupRowTests {
    @Test func `A shortcut is asked for once a model is installed`() {
      #expect(
        DictationSetupRow.subtitle(engineSupported: true, hasShortcut: false, hasModel: true)
          == "Set a shortcut to start")
    }

    @Test func `A model comes before the shortcut`() {
      #expect(
        DictationSetupRow.subtitle(engineSupported: true, hasShortcut: false, hasModel: false)
          == "Needs a speech model")
    }

    @Test func `An engine too old comes first`() {
      #expect(
        DictationSetupRow.subtitle(engineSupported: false, hasShortcut: false, hasModel: false)
          == "Needs llama.cpp \(DictationModel.minEngine.tag) or newer")
    }
  }
}

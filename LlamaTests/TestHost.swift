import Foundation
import Testing

@testable import Llama

/// Every suite of the target, nested in this one so that they run one test at
/// a time: they share the app's settings (`TestDefaults`), its system-wide
/// hotkeys and the main actor, where the tests interleave at each `await`.
@Suite(.serialized) enum AppTests {}

/// Settings the tests read, kept out of the app's own defaults: these values
/// sit in the argument domain, which is searched first and never saved.
enum TestDefaults {
  static func use(_ values: [String: Any]) {
    UserDefaults.standard.setVolatileDomain(values, forName: UserDefaults.argumentDomain)
  }

  static func reset() {
    use([
      "dictationLanguage": "en",
      "dictationVocabulary": [String](),
      "dictationRewrites": false,
      "dictationPreloadsRewriter": false,
    ])
  }
}

extension AppTests {
  @MainActor
  struct TestHostTests {
    /// The app hosting the tests leaves its launch work out, the server first.
    @Test func `Host does not start the server`() {
      #expect(LlamaServer.shared.state == .idle)
    }

    @Test func `Defaults stay in memory`() {
      TestDefaults.use(["dictationLanguage": "xx"])
      #expect(UserSettings.dictationLanguage == "xx")
      TestDefaults.reset()
      #expect(UserSettings.dictationLanguage == "en")
    }
  }
}

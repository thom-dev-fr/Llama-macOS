import Foundation
import XCTest

@testable import Llama

/// Settings the tests read, kept out of the app's own defaults: these values
/// sit in the argument domain, which is searched first and never saved.
enum TestDefaults {
  static func use(_ values: [String: Any]) {
    UserDefaults.standard.setVolatileDomain(values, forName: UserDefaults.argumentDomain)
  }

  /// No vocabulary, no rewrite, English.
  static func reset() {
    use([
      "dictationLanguage": "en",
      "dictationVocabulary": [String](),
      "dictationRewrites": false,
      "dictationPreloadsRewriter": false,
    ])
  }
}

@MainActor
final class TestHostTests: XCTestCase {
  /// The app hosting the tests leaves its launch work out, the server first.
  func testHostDoesNotStartTheServer() {
    XCTAssertEqual(LlamaServer.shared.state, .idle)
  }

  func testDefaultsStayInMemory() {
    TestDefaults.use(["dictationLanguage": "xx"])
    XCTAssertEqual(UserSettings.dictationLanguage, "xx")
    TestDefaults.reset()
    XCTAssertEqual(UserSettings.dictationLanguage, "en")
  }
}

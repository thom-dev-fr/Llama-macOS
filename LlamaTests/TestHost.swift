import Foundation
import XCTest

@testable import Llama

/// Settings the tests read, kept out of the app's own defaults: these values
/// sit in the argument domain, which is searched first and never saved.
enum TestDefaults {
  static func use(_ values: [String: Any]) {
    UserDefaults.standard.setVolatileDomain(values, forName: UserDefaults.argumentDomain)
  }

  /// None of the app's own settings.
  static func reset() {
    use([:])
  }
}

@MainActor
final class TestHostTests: XCTestCase {
  /// The app hosting the tests leaves its launch work out, the server first.
  func testHostDoesNotStartTheServer() {
    XCTAssertEqual(LlamaServer.shared.state, .idle)
  }

  /// Read first, and never saved: whatever the app's own defaults hold.
  func testDefaultsStayInMemory() {
    let domain = Bundle.main.bundleIdentifier!
    let saved = UserDefaults.standard.persistentDomain(forName: domain)?[
      "lastTransformationModelId"]
    TestDefaults.use(["lastTransformationModelId": "test-a"])
    XCTAssertEqual(UserSettings.lastTransformationModelId, "test-a")
    TestDefaults.use(["lastTransformationModelId": "test-b"])
    XCTAssertEqual(UserSettings.lastTransformationModelId, "test-b")
    TestDefaults.reset()
    XCTAssertEqual(
      UserDefaults.standard.persistentDomain(forName: domain)?["lastTransformationModelId"]
        as? String, saved as? String)
  }
}

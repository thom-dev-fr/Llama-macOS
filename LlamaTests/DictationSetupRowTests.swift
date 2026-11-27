import XCTest

@testable import Llama

/// What the menu's row says stands between the user and dictating.
@MainActor
final class DictationSetupRowTests: XCTestCase {
  func testAShortcutIsAskedForOnceAModelIsInstalled() {
    XCTAssertEqual(
      DictationSetupRow.subtitle(engineSupported: true, hasShortcut: false, hasModel: true),
      "Set a shortcut to start")
  }

  func testAModelComesBeforeTheShortcut() {
    XCTAssertEqual(
      DictationSetupRow.subtitle(engineSupported: true, hasShortcut: false, hasModel: false),
      "Needs a speech model")
  }

  func testAnEngineTooOldComesFirst() {
    XCTAssertEqual(
      DictationSetupRow.subtitle(engineSupported: false, hasShortcut: false, hasModel: false),
      "Needs llama.cpp \(DictationModel.minEngine.tag) or newer")
  }
}

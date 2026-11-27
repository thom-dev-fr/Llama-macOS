import XCTest

@testable import Llama

/// What VoiceOver is told of the card, which it can't read for itself, and
/// what the Settings tab works out once for each model.
@MainActor
final class DictationAccessibilityTests: XCTestCase {
  func testAnnouncementSaysTheTitleThenTheHelp() {
    let message = DictationHUDModel.Message(
      title: "Nothing heard", help: "Use ⌥D to try again.")
    XCTAssertEqual(DictationHUD.announcement(for: message), "Nothing heard. Use ⌥D to try again.")
  }

  func testAnnouncementWithoutHelpIsTheTitle() {
    let message = DictationHUDModel.Message(title: "The server isn't running")
    XCTAssertEqual(DictationHUD.announcement(for: message), "The server isn't running")
  }

  func testTheGaugeShowsOnlyAfterAMinute() {
    let model = DictationHUDModel()
    model.duration = 59.9
    XCTAssertFalse(model.isLong)
    model.duration = 60
    XCTAssertTrue(model.isLong)
    model.duration = 0
    XCTAssertFalse(model.isLong)
  }

  func testChoicesCarryWhatTheRowsShow() {
    let choices = DictationChoice.dictation([Models.voxtral, Models.qwenASR, Models.gemmaE2B])
    XCTAssertEqual(choices.map(\.id), [Models.voxtral.id, Models.qwenASR.id, Models.gemmaE2B.id])
    XCTAssertEqual(choices.map(\.detectsLanguage), [true, false, false])
    XCTAssertEqual(choices.map(\.takesVocabulary), [false, true, true])
    XCTAssertEqual(choices.map(\.rewrites), [false, false, true])
    XCTAssertEqual(
      choices.map(\.name), choices.map { ModelIdParser.plainName($0.id, showTags: false) })
  }
}

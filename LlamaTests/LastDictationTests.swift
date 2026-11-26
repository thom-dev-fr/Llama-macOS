import XCTest

@testable import Llama

/// The menu's card acts on the text it shows (point 5 of the review).
@MainActor
final class LastDictationTests: XCTestCase {
  private func dictate(_ text: String, with harness: Harness) async {
    harness.server.answer = { _ in ["text": text] }
    harness.dictate(Audio.speech(seconds: 1))
    await waitUntil { harness.inserted.last == text }
  }

  func testInsertUsesTheCardsTextAfterAnotherDictation() async {
    let harness = Harness(model: Models.qwenASR)
    await dictate("A", with: harness)
    let card = LastDictationView(text: harness.controller.lastText!) {
      harness.controller.insertAgain($0)
    }
    await dictate("B", with: harness)
    XCTAssertEqual(harness.controller.lastText, "B")

    card.insertLast()
    await waitUntil { harness.inserted.count == 3 }
    XCTAssertEqual(harness.inserted, ["A", "B", "A"])
  }

  func testInsertBeforeTheNextDictationEnds() async {
    let harness = Harness(model: Models.qwenASR)
    await dictate("A", with: harness)
    let card = LastDictationView(text: "A") { harness.controller.insertAgain($0) }
    card.insertLast()  // the paste waits for the menu to close
    await dictate("B", with: harness)
    await waitUntil { harness.inserted.count == 3 }
    XCTAssertEqual(harness.inserted.filter { $0 == "A" }.count, 2)
  }

  func testAFinishedDictationTellsTheMenu() async {
    let harness = Harness(model: Models.qwenASR)
    let told = expectation(forNotification: .LBLastDictationDidChange, object: harness.controller)
    await dictate("B", with: harness)
    await fulfillment(of: [told], timeout: 1)
  }

  func testCopyUsesTheCardsText() {
    var copied: [String] = []
    let card = LastDictationView(text: "B", copy: { copied.append($0) }, insert: { _ in })
    card.copyLast()
    XCTAssertEqual(copied, ["B"])
  }
}

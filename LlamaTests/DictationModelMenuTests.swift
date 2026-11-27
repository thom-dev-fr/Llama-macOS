import XCTest

@testable import Llama

/// The Dictation Model's submenu in the menu.
@MainActor
final class DictationModelMenuTests: XCTestCase {
  private func items(_ models: [Model], selected: Model?) -> [NSMenuItem] {
    DictationModelRow.submenuItems(
      models: models, selectedId: selected?.id, showTags: { _ in false })
  }

  func testLiveModelsComeFirstUnderTheirOwnHeader() {
    let items = items([Models.qwenASR, Models.voxtral, Models.gemmaE2B], selected: nil)
    let headers = items.filter(\.isSectionHeader).map(\.title)
    XCTAssertEqual(headers, ["Writes as you speak", "Writes when you finish"])
    let ids = items.compactMap { $0.representedObject as? String }
    XCTAssertEqual(ids, [Models.voxtral.id, Models.qwenASR.id, Models.gemmaE2B.id])
  }

  func testAGroupWithNoModelHasNoHeader() {
    let items = items([Models.qwenASR], selected: nil)
    XCTAssertEqual(items.filter(\.isSectionHeader).map(\.title), ["Writes when you finish"])
  }

  func testTheSelectedModelIsChecked() {
    let items = items([Models.voxtral, Models.qwenASR], selected: Models.qwenASR)
    let checked = items.filter { $0.state == .on }.compactMap { $0.representedObject as? String }
    XCTAssertEqual(checked, [Models.qwenASR.id])
  }

  func testModelsThatTakeAVocabularySaySo() {
    let items = items([Models.voxtral, Models.qwenASR], selected: nil)
    let badged = items.filter { $0.badge != nil }.compactMap { $0.representedObject as? String }
    XCTAssertEqual(badged, [Models.qwenASR.id])
  }

  func testSettingsComeLast() {
    XCTAssertEqual(items([Models.voxtral], selected: nil).last?.title, "Dictation Settings…")
  }
}

import Carbon.HIToolbox
import XCTest

@testable import Llama

/// Settings and the menu say when the dictation shortcut doesn't work, from
/// whether it was registered (point 6 of the review). With combos nobody uses,
/// held by the test where another app would hold them.
@MainActor
final class ShortcutCautionTests: XCTestCase {
  private let allModifiers = cmdKey | optionKey | controlKey | shiftKey
  private lazy var busy = GlobalHotkey.Combo(keyCode: kVK_F17, modifiers: allModifiers)
  private lazy var free = GlobalHotkey.Combo(keyCode: kVK_F18, modifiers: allModifiers)
  private lazy var shared = GlobalHotkey.Combo(keyCode: kVK_F19, modifiers: allModifiers)
  private lazy var other = GlobalHotkey.Combo(keyCode: kVK_F16, modifiers: allModifiers)

  private func setting(dictation: GlobalHotkey.Combo?, quickPrompt: GlobalHotkey.Combo? = nil) {
    var values: [String: Any] = [
      "dictationLanguage": "en", "dictationVocabulary": [String](), "dictationRewrites": false,
    ]
    func stored(_ combo: GlobalHotkey.Combo) -> [String: Int] {
      ["keyCode": combo.keyCode, "modifiers": combo.modifiers]
    }
    if let dictation { values["dictationShortcut"] = stored(dictation) }
    if let quickPrompt { values["globalInputShortcut"] = stored(quickPrompt) }
    TestDefaults.use(values)
  }

  override func tearDown() async throws {
    TestDefaults.reset()
  }

  func testCautionFollowsTheRegistration() async {
    let otherApp = GlobalHotkey(combo: busy) { _ in }
    XCTAssertNotNil(otherApp)
    let harness = Harness(model: Models.qwenASR)
    setting(dictation: busy)
    let registered = expectation(
      forNotification: .LBDictationShortcutRegistrationDidChange, object: harness.controller)
    harness.controller.start()
    await fulfillment(of: [registered], timeout: 1)
    XCTAssertFalse(harness.controller.isShortcutRegistered)
    XCTAssertEqual(
      harness.controller.shortcutCaution, "Something else uses this shortcut, so it doesn't work.")

    // As Settings does when a combo is picked.
    setting(dictation: free)
    harness.controller.registerHotkey()
    XCTAssertTrue(harness.controller.isShortcutRegistered)
    XCTAssertNil(harness.controller.shortcutCaution)
    withExtendedLifetime(otherApp) {}
  }

  func testShortcutQuickPromptLetsGoOf() async {
    var quickPrompt = GlobalHotkey(combo: shared) { _ in }
    XCTAssertNotNil(quickPrompt)
    let harness = Harness(model: Models.qwenASR)
    setting(dictation: shared, quickPrompt: shared)
    harness.controller.start()
    XCTAssertEqual(
      harness.controller.shortcutCaution,
      "Quick prompt uses this shortcut too, so only one of them works.")

    // Quick prompt moves to another combo, and lets go of this one.
    setting(dictation: shared, quickPrompt: other)
    quickPrompt = nil
    let registered = expectation(
      forNotification: .LBDictationShortcutRegistrationDidChange, object: harness.controller)
    // As the Quick prompt setting does, once Quick prompt has let go.
    harness.controller.registerHotkeyIfMissing()
    await fulfillment(of: [registered], timeout: 1)
    XCTAssertTrue(harness.controller.isShortcutRegistered)
    XCTAssertNil(harness.controller.shortcutCaution)
    XCTAssertNil(quickPrompt)
  }
}

import Carbon.HIToolbox
import Foundation
import Testing

@testable import Llama

extension AppTests {
  /// Settings and the menu say when the dictation shortcut doesn't work, from
  /// whether it was registered. With combos nobody uses, held by the test where
  /// another app would hold them.
  @MainActor
  final class ShortcutCautionTests {
    private static let allModifiers = cmdKey | optionKey | controlKey | shiftKey
    private let busy = GlobalHotkey.Combo(keyCode: kVK_F17, modifiers: allModifiers)
    private let free = GlobalHotkey.Combo(keyCode: kVK_F18, modifiers: allModifiers)
    private let shared = GlobalHotkey.Combo(keyCode: kVK_F19, modifiers: allModifiers)
    private let other = GlobalHotkey.Combo(keyCode: kVK_F16, modifiers: allModifiers)

    deinit {
      TestDefaults.reset()
    }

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

    @Test func `Caution follows the registration`() async {
      let otherApp = GlobalHotkey(combo: busy) { _ in }
      #expect(otherApp != nil)
      let harness = Harness(model: Models.qwenASR)
      setting(dictation: busy)
      await confirmation("Registration is told") { registered in
        let observer = NotificationCenter.default.addObserver(
          forName: .LBDictationShortcutRegistrationDidChange, object: harness.controller, queue: nil
        ) { _ in registered() }
        harness.controller.start()
        NotificationCenter.default.removeObserver(observer)
      }
      #expect(!harness.controller.isShortcutRegistered)
      #expect(
        harness.controller.shortcutCaution
          == "Something else uses this shortcut, so it doesn't work.")

      // As Settings does when a combo is picked.
      setting(dictation: free)
      harness.controller.registerHotkey()
      #expect(harness.controller.isShortcutRegistered)
      #expect(harness.controller.shortcutCaution == nil)
      withExtendedLifetime(otherApp) {}
    }

    @Test func `Shortcut Quick prompt lets go of`() async {
      var quickPrompt = GlobalHotkey(combo: shared) { _ in }
      #expect(quickPrompt != nil)
      let harness = Harness(model: Models.qwenASR)
      setting(dictation: shared, quickPrompt: shared)
      harness.controller.start()
      #expect(
        harness.controller.shortcutCaution
          == "Quick prompt uses this shortcut too, so only one of them works.")

      // Quick prompt moves to another combo, and lets go of this one.
      setting(dictation: shared, quickPrompt: other)
      quickPrompt = nil
      await confirmation("Registration is told") { registered in
        let observer = NotificationCenter.default.addObserver(
          forName: .LBDictationShortcutRegistrationDidChange, object: harness.controller, queue: nil
        ) { _ in registered() }
        // As the Quick prompt setting does, once Quick prompt has let go.
        harness.controller.registerHotkeyIfMissing()
        await waitUntil(timeout: 1) { harness.controller.isShortcutRegistered }
        NotificationCenter.default.removeObserver(observer)
      }
      #expect(harness.controller.shortcutCaution == nil)
      #expect(quickPrompt == nil)
    }
  }
}

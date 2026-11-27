import Foundation
import Testing

@testable import Llama

extension AppTests {
  /// The menu's card acts on the text it shows.
  @MainActor
  struct LastDictationTests {
    private func dictate(_ text: String, with harness: Harness) async {
      harness.server.answer = { _ in ["text": text] }
      harness.dictate(Audio.speech(seconds: 1))
      await waitUntil { harness.inserted.last == text }
    }

    @Test func `Insert uses the card's text after another dictation`() async throws {
      let harness = Harness(model: Models.qwenASR)
      await dictate("A", with: harness)
      let card = LastDictationView(text: try #require(harness.controller.lastText)) {
        harness.controller.insertAgain($0)
      }
      await dictate("B", with: harness)
      #expect(harness.controller.lastText == "B")

      card.insertLast()
      await waitUntil { harness.inserted.count == 3 }
      #expect(harness.inserted == ["A", "B", "A"])
    }

    @Test func `Insert before the next dictation ends`() async {
      let harness = Harness(model: Models.qwenASR)
      await dictate("A", with: harness)
      let card = LastDictationView(text: "A") { harness.controller.insertAgain($0) }
      card.insertLast()  // the paste waits for the menu to close
      await dictate("B", with: harness)
      await waitUntil { harness.inserted.count == 3 }
      #expect(harness.inserted.filter { $0 == "A" }.count == 2)
    }

    @Test func `A finished dictation tells the menu`() async {
      let harness = Harness(model: Models.qwenASR)
      await confirmation("The menu is told") { told in
        let observer = NotificationCenter.default.addObserver(
          forName: .LBLastDictationDidChange, object: harness.controller, queue: nil
        ) { _ in told() }
        await dictate("B", with: harness)
        NotificationCenter.default.removeObserver(observer)
      }
    }

    @Test func `Copy uses the card's text`() {
      var copied: [String] = []
      let card = LastDictationView(text: "B", copy: { copied.append($0) }, insert: { _ in })
      card.copyLast()
      #expect(copied == ["B"])
    }
  }
}

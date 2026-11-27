import AppKit
import Testing

@testable import Llama

extension AppTests {
  /// A clipboard too slow to save is left as it was, and the text offered to
  /// copy instead. The clipboard is read on the main thread, as `NSPasteboard`
  /// must be, so one slow read still holds it up.
  @MainActor
  struct SlowClipboardTests {
    private static let slow = NSPasteboard.PasteboardType("app.llama.tests.slow")

    /// Makes its data a second after it's asked for, as an app can.
    private final class SlowProvider: NSObject, NSPasteboardItemDataProvider {
      func pasteboard(
        _ pasteboard: NSPasteboard?, item: NSPasteboardItem,
        provideDataForType type: NSPasteboard.PasteboardType
      ) {
        Thread.sleep(forTimeInterval: 1)
        item.setString("late", forType: type)
      }
    }
    private let provider = SlowProvider()

    private func copySlowThenA(to pasteboard: NSPasteboard) {
      let promised = NSPasteboardItem()
      promised.setDataProvider(provider, forTypes: [Self.slow])
      let plain = NSPasteboardItem()
      plain.setString("A", forType: .string)
      pasteboard.clearContents()
      pasteboard.writeObjects([promised, plain])
    }

    @Test func `Slow clipboard is left alone`() {
      let pasteboard = NSPasteboard(name: .init("app.llama.tests.\(UUID().uuidString)"))
      defer { pasteboard.releaseGlobally() }
      copySlowThenA(to: pasteboard)
      let before = pasteboard.changeCount
      var pressed = false
      let inserter = TextInserter(pasteboard: pasteboard, canPaste: { true }, paste: { pressed = true })

      let started = Date()
      let outcome = inserter.insert("bonjour")
      let blocked = Date().timeIntervalSince(started)
      print("Main thread held for \(String(format: "%.2f", blocked)) s by the slow read")

      #expect(outcome == .clipboardKept)
      #expect(!pressed)
      #expect(pasteboard.changeCount == before, "Nothing was written")
      #expect(pasteboard.pasteboardItems?.count == 2)
      #expect(pasteboard.pasteboardItems?.last?.string(forType: .string) == "A")
      #expect(blocked < 1.5, "One read, then no more")
    }

    @Test func `The text is offered to copy`() async {
      let harness = Harness(model: Models.qwenASR)
      copySlowThenA(to: harness.pasteboard)
      harness.dictate(Audio.speech(seconds: 1))
      await waitUntil(timeout: 8) { harness.message == "Not pasted" }
      #expect(harness.inserted == [])
      #expect(harness.controller.lastText == "bonjour", "Also in the menu's card")
      #expect(harness.pasteboard.pasteboardItems?.last?.string(forType: .string) == "A")

      guard case .message(let card) = harness.controller.hud.model.phase else {
        Issue.record("The card shows a message")
        return
      }
      #expect(card.text == "bonjour")
      #expect(card.actions.map(\.title) == ["Dismiss", "Copy"])
      card.actions[1].perform()
      #expect(harness.pasteboard.string(forType: .string) == "bonjour")
      #expect(harness.message == "Copied")
    }
  }
}

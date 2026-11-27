import AppKit
import Foundation
import Testing

@testable import Llama

extension AppTests {
  /// The clipboard is only read when macOS lets it be without asking: an alert
  /// would come up in the middle of pasting, over the app the text is for.
  @MainActor
  final class ClipboardAccessTests {
    private let pasteboard = NSPasteboard(name: .init("app.llama.tests.\(UUID().uuidString)"))

    /// Records each time its data is asked for, as a read would.
    private final class WatchedProvider: NSObject, NSPasteboardItemDataProvider {
      private(set) var reads = 0

      func pasteboard(
        _ pasteboard: NSPasteboard?, item: NSPasteboardItem,
        provideDataForType type: NSPasteboard.PasteboardType
      ) {
        reads += 1
        item.setString("A", forType: type)
      }
    }
    private let provider = WatchedProvider()

    deinit { pasteboard.releaseGlobally() }

    private func copyWatched() {
      let item = NSPasteboardItem()
      item.setDataProvider(provider, forTypes: [.string])
      pasteboard.clearContents()
      pasteboard.writeObjects([item])
    }

    private func inserter(canRead: Bool, pasted: @escaping (String) -> Void = { _ in }) -> TextInserter {
      TextInserter(
        pasteboard: pasteboard, canPaste: { true }, canRead: { canRead },
        paste: { [pasteboard] in pasted(pasteboard.string(forType: .string) ?? "") })
    }

    @Test func `Without access nothing is read and the text is pasted`() async {
      copyWatched()
      var pasted: [String] = []
      let outcome = inserter(canRead: false) { pasted.append($0) }.insert("bonjour")
      #expect(outcome == .pastedWithoutAccess)
      #expect(pasted == ["bonjour"])
      try? await Task.sleep(for: .milliseconds(900))
      #expect(provider.reads == 0, "The clipboard was never read")
      #expect(pasteboard.string(forType: .string) == "bonjour", "Nothing to put back")
    }

    @Test func `Without access a dictation over the last one loses nothing`() {
      let inserter = inserter(canRead: false)
      _ = inserter.insert("A")
      #expect(inserter.insert("B") == .pasted)
    }

    @Test func `With access the clipboard is put back`() async {
      copyWatched()
      #expect(inserter(canRead: true).insert("bonjour") == .pasted)
      try? await Task.sleep(for: .milliseconds(900))
      #expect(provider.reads == 1)
      #expect(pasteboard.string(forType: .string) == "A")
    }

    @Test func `A pasteboard of the app's own may always be read`() {
      #expect(TextInserter.mayRead(pasteboard))
    }

    @Test func `The card says why and offers access`() async throws {
      let harness = Harness(model: Models.qwenASR)
      harness.canReadClipboard = false
      harness.pasteboard.clearContents()
      harness.pasteboard.setString("A", forType: .string)
      harness.dictate(Audio.speech(seconds: 1))
      await waitUntil { harness.inserted == ["bonjour"] }
      guard case .message(let card) = harness.controller.hud.model.phase else {
        Issue.record("The card shows a message")
        return
      }
      #expect(card.title == "Your clipboard now holds this text")
      #expect(card.help?.contains("Paste from Other Apps") == true)
      #expect(card.actions.map(\.title) == ["Dismiss", "Allow…"])
    }
  }
}

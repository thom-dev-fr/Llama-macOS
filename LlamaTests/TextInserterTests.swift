import AppKit
import Foundation
import Testing

@testable import Llama

extension AppTests {
  /// Pasting puts back what the user had copied, however many dictations are
  /// pasted in a row. On a pasteboard of the test's own, never the user's
  /// clipboard, with ⌘V not pressed.
  @MainActor
  final class TextInserterTests {
    private let pasteboard = NSPasteboard(name: .init("app.llama.tests.\(UUID().uuidString)"))
    private var pasted: [String] = []
    private static let custom = NSPasteboard.PasteboardType("app.llama.tests.custom")

    deinit { pasteboard.releaseGlobally() }

    private func inserter() -> TextInserter {
      TextInserter(
        pasteboard: pasteboard, canPaste: { true },
        paste: { [unowned self] in pasted.append(pasteboard.string(forType: .string) ?? "") })
    }

    /// "A" as two representations: plain text, and data of an app's own.
    private func copyA() {
      let item = NSPasteboardItem()
      item.setString("A", forType: .string)
      item.setData(Data([1, 2, 3]), forType: Self.custom)
      pasteboard.clearContents()
      pasteboard.writeObjects([item])
    }

    private func copy(_ text: String) {
      pasteboard.clearContents()
      pasteboard.setString(text, forType: .string)
    }

    @Test func `Insertions in a row put back the first clipboard`() async {
      copyA()
      let inserter = inserter()
      #expect(inserter.insert("B") == .pasted)
      try? await Task.sleep(for: .milliseconds(300))
      #expect(inserter.insert("C") == .pasted)
      #expect(pasted == ["B", "C"])
      try? await Task.sleep(for: .milliseconds(900))

      #expect(pasteboard.pasteboardItems?.count == 1)
      #expect(pasteboard.string(forType: .string) == "A")
      #expect(pasteboard.data(forType: Self.custom) == Data([1, 2, 3]))
    }

    @Test func `What the user copies meanwhile stays`() async {
      copyA()
      let inserter = inserter()
      _ = inserter.insert("B")
      try? await Task.sleep(for: .milliseconds(300))
      _ = inserter.insert("C")
      copy("D")
      try? await Task.sleep(for: .milliseconds(900))
      #expect(pasteboard.string(forType: .string) == "D")

      // And it's D that comes back after the next one.
      _ = inserter.insert("E")
      try? await Task.sleep(for: .milliseconds(900))
      #expect(pasteboard.string(forType: .string) == "D")
    }

    @Test func `Without permission the text is copied`() {
      copyA()
      let inserter = TextInserter(
        pasteboard: pasteboard, canPaste: { false }, paste: { Issue.record("No ⌘V without permission") })
      #expect(inserter.insert("B") == .copied)
      #expect(pasteboard.string(forType: .string) == "B")
    }
  }
}

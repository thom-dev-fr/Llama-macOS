import AppKit
import XCTest

@testable import Llama

/// Pasting puts back what the user had copied, however many dictations are
/// pasted in a row (point 4 of the review). On a pasteboard of the test's own,
/// never the user's clipboard, with ⌘V not pressed.
@MainActor
final class TextInserterTests: XCTestCase {
  private var pasteboard: NSPasteboard!
  private var pasted: [String] = []
  private static let custom = NSPasteboard.PasteboardType("app.llama.tests.custom")

  override func setUp() async throws {
    pasteboard = NSPasteboard(name: .init("app.llama.tests.\(UUID().uuidString)"))
    pasted = []
  }

  override func tearDown() async throws {
    pasteboard.releaseGlobally()
  }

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

  func testInsertionsInARowPutBackTheFirstClipboard() async {
    copyA()
    let inserter = inserter()
    XCTAssertEqual(inserter.insert("B"), .pasted)
    try? await Task.sleep(for: .milliseconds(300))
    XCTAssertEqual(inserter.insert("C"), .pasted)
    XCTAssertEqual(pasted, ["B", "C"])
    try? await Task.sleep(for: .milliseconds(900))

    XCTAssertEqual(pasteboard.pasteboardItems?.count, 1)
    XCTAssertEqual(pasteboard.string(forType: .string), "A")
    XCTAssertEqual(pasteboard.data(forType: Self.custom), Data([1, 2, 3]))
  }

  func testWhatTheUserCopiesMeanwhileStays() async {
    copyA()
    let inserter = inserter()
    _ = inserter.insert("B")
    try? await Task.sleep(for: .milliseconds(300))
    _ = inserter.insert("C")
    copy("D")
    try? await Task.sleep(for: .milliseconds(900))
    XCTAssertEqual(pasteboard.string(forType: .string), "D")

    // And it's D that comes back after the next one.
    _ = inserter.insert("E")
    try? await Task.sleep(for: .milliseconds(900))
    XCTAssertEqual(pasteboard.string(forType: .string), "D")
  }

  func testWithoutPermissionTheTextIsCopied() {
    copyA()
    let inserter = TextInserter(
      pasteboard: pasteboard, canPaste: { false }, paste: { XCTFail("No ⌘V without permission") })
    XCTAssertEqual(inserter.insert("B"), .copied)
    XCTAssertEqual(pasteboard.string(forType: .string), "B")
  }
}

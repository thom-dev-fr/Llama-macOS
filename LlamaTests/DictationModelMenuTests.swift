import AppKit
import Testing

@testable import Llama

extension AppTests {
  @MainActor
  struct DictationModelMenuTests {
    private func items(_ models: [Model], selected: Model?) -> [NSMenuItem] {
      DictationModelRow.submenuItems(
        models: models, selectedId: selected?.id, showTags: { _ in false })
    }

    @Test func `Live models come first under their own header`() {
      let items = items([Models.qwenASR, Models.voxtral, Models.gemmaE2B], selected: nil)
      let headers = items.filter(\.isSectionHeader).map(\.title)
      #expect(headers == ["Writes as you speak", "Writes when you finish"])
      let ids = items.compactMap { $0.representedObject as? String }
      #expect(ids == [Models.voxtral.id, Models.qwenASR.id, Models.gemmaE2B.id])
    }

    @Test func `A group with no model has no header`() {
      let items = items([Models.qwenASR], selected: nil)
      #expect(items.filter(\.isSectionHeader).map(\.title) == ["Writes when you finish"])
    }

    @Test func `The selected model is checked`() {
      let items = items([Models.voxtral, Models.qwenASR], selected: Models.qwenASR)
      let checked = items.filter { $0.state == .on }.compactMap { $0.representedObject as? String }
      #expect(checked == [Models.qwenASR.id])
    }

    @Test func `Models that take a vocabulary say so`() {
      let items = items([Models.voxtral, Models.qwenASR], selected: nil)
      let badged = items.filter { $0.badge != nil }.compactMap { $0.representedObject as? String }
      #expect(badged == [Models.qwenASR.id])
    }

    @Test func `Settings come last`() {
      #expect(items([Models.voxtral], selected: nil).last?.title == "Dictation Settings…")
    }
  }
}

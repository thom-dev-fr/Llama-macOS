import AppKit
import ApplicationServices

/// Text selected in another app, and where it is: enough to show something
/// under it, and to tell later whether it's still what's selected there.
@MainActor
struct TextSelection {
  let text: String
  /// The app it's selected in.
  let processId: pid_t
  /// The field holding it, when the app tells through Accessibility.
  let element: AXUIElement?
  /// What the field said was selected in it, through Accessibility, when it
  /// said anything: what's compared later. Not `text`, which may have come
  /// another way -- ⌘C, a Service -- and read differently (line breaks,
  /// non-breaking spaces), or where the field says nothing is selected.
  let selectedInField: String?
  /// The window holding it, likewise.
  let window: AXUIElement?
  /// Where it is on screen, in AppKit's coordinates (origin at the bottom left
  /// of the main screen), when the app tells.
  let bounds: CGRect?

  /// What's selected in the app in front, without the clipboard when the app
  /// tells it through Accessibility, with ⌘C otherwise (Electron apps, most web
  /// pages in Chromium). `nil` when nothing is selected, or no app is in front.
  static func current() async -> TextSelection? {
    guard let app = OtherApp.inFront else { return nil }
    let place = Place.of(app.processIdentifier)
    if let text = place.selectedText { return place.selection(text) }
    guard let text = await TextInserter.shared.copySelection(), !text.isEmpty else { return nil }
    return place.selection(text)
  }

  /// `text`, as selected in the app in front: when it reaches the app some
  /// other way (a Service).
  static func inFront(text: String) -> TextSelection? {
    guard let app = OtherApp.inFront else { return nil }
    return Place.of(app.processIdentifier).selection(text)
  }

  /// The app it's selected in, while it runs.
  var app: NSRunningApplication? {
    NSRunningApplication(processIdentifier: processId).flatMap { $0.isTerminated ? nil : $0 }
  }

  /// Whether this is still what's selected in its app, so that pasting there
  /// replaces it: the same field focused, the same text selected. When the
  /// app doesn't tell which field or what's selected, the same window. The
  /// app needn't be in front: it's brought back before pasting.
  var isStillSelected: Bool {
    guard app != nil else { return false }
    let place = Place.of(processId)
    if let element, let focused = place.element {
      guard CFEqual(element, focused) else { return false }
      if let selectedInField { return Self.selectedText(of: focused) == selectedInField }
    }
    if let window, let focused = place.window { return CFEqual(window, focused) }
    // Nothing to compare by: the same app is all there is to go on.
    return element == nil && window == nil
  }

  /// An app, and its focused field and window.
  private struct Place {
    let processId: pid_t
    let element: AXUIElement?
    let window: AXUIElement?

    @MainActor static func of(_ processId: pid_t) -> Place {
      let application = AXUIElementCreateApplication(processId)
      return Place(
        processId: processId,
        element: attribute(kAXFocusedUIElementAttribute, of: application),
        window: attribute(kAXFocusedWindowAttribute, of: application))
    }

    /// What the field says is selected in it, unless it says nothing, or
    /// that nothing is -- which some fields say even of text selected in
    /// them, left to ⌘C to read.
    @MainActor var selectedText: String? {
      element.flatMap(TextSelection.selectedText).flatMap { $0.isEmpty ? nil : $0 }
    }

    @MainActor func selection(_ text: String) -> TextSelection {
      TextSelection(
        text: text, processId: processId, element: element, selectedInField: selectedText,
        window: window, bounds: element.flatMap(TextSelection.selectionBounds))
    }
  }

  private static func selectedText(of element: AXUIElement) -> String? {
    var value: CFTypeRef?
    guard
      AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &value)
        == .success
    else { return nil }
    return value as? String
  }

  /// Where the selection in `element` is, or `nil` when the app doesn't say
  /// or says something that's nowhere on screen.
  private static func selectionBounds(of element: AXUIElement) -> CGRect? {
    var range: CFTypeRef?
    guard
      AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &range)
        == .success, let range
    else { return nil }
    var value: CFTypeRef?
    guard
      AXUIElementCopyParameterizedAttributeValue(
        element, kAXBoundsForRangeParameterizedAttribute as CFString, range, &value) == .success,
      let value, CFGetTypeID(value) == AXValueGetTypeID()
    else { return nil }
    var rect = CGRect.zero
    guard AXValueGetValue(value as! AXValue, .cgRect, &rect), rect.height > 0 else { return nil }
    // Accessibility measures from the top left of the main screen, AppKit
    // from its bottom left.
    guard let main = NSScreen.screens.first else { return nil }
    let flipped = CGRect(
      x: rect.minX, y: main.frame.maxY - rect.maxY, width: rect.width, height: rect.height)
    return NSScreen.screens.contains { $0.frame.intersects(flipped) } ? flipped : nil
  }

  private static func attribute(_ name: String, of element: AXUIElement) -> AXUIElement? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success,
      let value, CFGetTypeID(value) == AXUIElementGetTypeID()
    else { return nil }
    return (value as! AXUIElement)
  }
}

/// The app the user works in, other than this one -- which macOS brings to the
/// front when it runs one of the app's Services, so "the app in front" is no
/// longer the one the text was selected in by then.
@MainActor
enum OtherApp {
  private static var lastActive: NSRunningApplication?
  private static var observer: NSObjectProtocol?

  /// The app in front, or the last one that was if it's this one.
  static var inFront: NSRunningApplication? {
    if let front = NSWorkspace.shared.frontmostApplication, !isSelf(front) { return front }
    return lastActive.flatMap { $0.isTerminated ? nil : $0 }
  }

  /// Starts following which app is in front. Before this, `inFront` only
  /// knows the app in front right now.
  static func startTracking() {
    guard observer == nil else { return }
    if let front = NSWorkspace.shared.frontmostApplication, !isSelf(front) { lastActive = front }
    observer = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
    ) { note in
      guard
        let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
        !isSelf(app)
      else { return }
      MainActor.assumeIsolated { lastActive = app }
    }
  }

  private nonisolated static func isSelf(_ app: NSRunningApplication) -> Bool {
    app.processIdentifier == ProcessInfo.processInfo.processIdentifier
  }
}

import AppKit

/// The Accessibility permission, which the app needs to read what's selected
/// in other apps and paste into them.
enum AccessibilityPermission {
  static var isGranted: Bool { AXIsProcessTrusted() }

  /// Shows macOS's own prompt, which leads to the Accessibility list in System
  /// Settings with the app added to it, switched off.
  static func request() {
    let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
    _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
  }
}

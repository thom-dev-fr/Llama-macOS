import AVFoundation
import AppKit

/// The system permissions dictation needs.
enum DictationPermissions {
  static var canRecord: Bool {
    AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
  }

  /// Asks for the microphone, the way that works: macOS shows its prompt only
  /// once, so after that the way to change the answer is System Settings.
  static func requestMicrophone() {
    if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
      AVCaptureDevice.requestAccess(for: .audio) { _ in }
    } else {
      openMicrophoneSettings()
    }
  }

  /// Whether the app may paste into others (Accessibility). Dictation works
  /// without it -- the text is left on the clipboard.
  static var canInsert: Bool { AXIsProcessTrusted() }

  /// Asks for Accessibility: shows the system prompt, which lists the app in
  /// System Settings and leads there.
  static func requestAccessibility() {
    let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
    _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
  }

  static func openMicrophoneSettings() {
    open("Privacy_Microphone")
  }

  private static func open(_ pane: String) {
    let url = "x-apple.systempreferences:com.apple.preference.security?\(pane)"
    NSWorkspace.shared.open(URL(string: url)!)
  }
}

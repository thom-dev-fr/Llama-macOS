import AVFoundation
import AppKit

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

  static func requestAccessibility() {
    let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
    _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
  }

  static func openMicrophoneSettings() {
    open("Privacy_Microphone")
  }

  /// Whether the clipboard can be read without macOS asking, to put back what
  /// the user had copied once the text is pasted.
  static var canReadClipboard: Bool { TextInserter.mayRead(.general) }

  /// Opens Paste from Other Apps, where Always Allow is. An app is only listed
  /// there once macOS has asked about it, so the clipboard is read first if it
  /// never has been: the user is asked now, while nothing waits on the answer.
  static func requestClipboard() {
    if #available(macOS 26, *), NSPasteboard.general.accessBehavior == .default {
      _ = NSPasteboard.general.string(forType: .string)
    }
    open("Privacy_Pasteboard")
  }

  private static func open(_ pane: String) {
    let url = "x-apple.systempreferences:com.apple.preference.security?\(pane)"
    NSWorkspace.shared.open(URL(string: url)!)
  }
}

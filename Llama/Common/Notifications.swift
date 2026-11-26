import Foundation

extension Notification.Name {
  /// Posted when the server's process state or loaded model statuses change.
  static let LBServerStateDidChange = Notification.Name("LBServerStateDidChange")
  static let LBModelDownloadsDidChange = Notification.Name("LBModelDownloadsDidChange")
  static let LBModelDownloadedListDidChange = Notification.Name("LBModelDownloadedListDidChange")
  static let LBUserSettingsDidChange = Notification.Name("LBUserSettingsDidChange")
  /// Posted when a model's downloads all finish (weights verified + promoted into
  /// the HF cache), so the menu bar can flag a not-yet-seen completion on its icon.
  static let LBModelDownloadDidComplete = Notification.Name("LBModelDownloadDidComplete")
  /// Posted when the app-owned CLI install state changes (idle/installing/failed),
  /// so the menu can surface a "setting up…" banner or a retry affordance.
  static let LBCLIInstallStateDidChange = Notification.Name("LBCLIInstallStateDidChange")
  /// Posted when the Dictation Model is picked, from Settings or from the menu.
  static let LBDictationModelDidChange = Notification.Name("LBDictationModelDidChange")
  /// Posted once the dictation shortcut has been registered again, or failed to
  /// be: whether it works can change without its setting changing.
  static let LBDictationShortcutRegistrationDidChange = Notification.Name(
    "LBDictationShortcutRegistrationDidChange")
  /// Posted when a dictation has given text, for the menu's card to show it.
  static let LBLastDictationDidChange = Notification.Name("LBLastDictationDidChange")
}

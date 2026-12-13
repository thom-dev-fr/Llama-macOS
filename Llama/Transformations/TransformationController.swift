import AppKit
import SwiftUI
import os.log

/// Owns the Transformations: the two ways to reach them -- the "Transform with
/// Llama…" Service on right-click, and a global shortcut -- and the panel they
/// both open under the selection, where a Transformation is picked, run, and
/// its result applied.
///
/// Nothing replaces the selection until the user applies the result: a
/// Transformation that went wrong mustn't cost them the text they had.
@MainActor
final class TransformationController {
  static let shared = TransformationController()

  private let logger = Logger(subsystem: Logging.subsystem, category: "Transformations")
  private var hotkey: GlobalHotkey?
  private var panel: TransformationPanel?
  private var session: TransformationSession?
  private var runTask: Task<Void, Never>?
  private var watchTask: Task<Void, Never>?

  /// Where the panel was put: under the selection (top edge kept as it grows)
  /// or, without room there, above it (bottom edge kept).
  private var anchorEdge: (y: CGFloat, isTop: Bool) = (0, true)

  func start() {
    OtherApp.startTracking()
    registerHotkey()
    let service = TransformationService()
    NSApp.servicesProvider = service
    // The Service is only listed once the system has read it from the app's
    // Info.plist, which it otherwise does at its own pace.
    NSUpdateDynamicServices()
  }

  func registerHotkey() {
    hotkey = nil
    guard let combo = UserSettings.transformationShortcut else { return }
    hotkey = GlobalHotkey(combo: combo) { [weak self] _ in
      Task { @MainActor in self?.openFromShortcut() }
    }
    if hotkey == nil {
      logger.error(
        "Failed to register the Transformation hotkey (\(combo.displayString, privacy: .public))")
    }
  }

  /// Registers the hotkey again if it couldn't be had, once another feature
  /// has let go of the combo this one was after.
  func registerHotkeyIfMissing() {
    guard hotkey == nil else { return }
    registerHotkey()
  }

  // MARK: - Opening

  /// The shortcut reads the selection itself, which takes Accessibility.
  private func openFromShortcut() {
    guard AccessibilityPermission.isGranted else {
      present(selection: nil, phase: .needsAccessibility)
      return
    }
    Task {
      let selection = await TextSelection.current()
      open(selection)
    }
  }

  /// The Service hands over the selected text.
  func open(text: String) {
    open(TextSelection.inFront(text: text))
  }

  private func open(_ selection: TextSelection?) {
    guard let selection, !TransformationPrompt.core(of: selection.text).isEmpty else {
      present(selection: nil, phase: .noSelection)
      return
    }
    let phase: TransformationSession.Phase =
      GlobalInputController.chatModels.isEmpty ? .noModels : .picking
    present(selection: selection, phase: phase)
  }

  /// Shows a new panel for `selection`, in place of any other: one at a time.
  private func present(selection: TextSelection?, phase: TransformationSession.Phase) {
    close(returningToApp: false)
    logger.info(
      "Opening on \(selection?.text.count ?? 0) characters, at \(selection?.bounds.map { "\($0)" } ?? "the pointer", privacy: .public): \(String(describing: phase), privacy: .public)"
    )
    let transformations = Transformation.all
    let installed = Set(GlobalInputController.chatModels.map(\.id))
    let instructionModelId =
      [UserSettings.lastTransformationModelId, transformations.first?.modelId]
      .compactMap { $0 }.first(where: installed.contains)
      ?? GlobalInputController.preferredChatModelId()
    let session = TransformationSession(
      selection: selection, phase: phase, transformations: transformations,
      installedModelIds: installed, instructionModelId: instructionModelId)
    self.session = session

    let panel = TransformationPanel()
    panel.onCancel = { [weak self] in self?.close() }
    panel.onResignKey = { [weak self] in
      // Nothing to lose before a result: clicking away closes the panel as it
      // does a menu. After, it stays until the user is done with the result.
      switch self?.session?.phase {
      case .picking, .noSelection, .needsAccessibility, .noModels: self?.close()
      default: break
      }
    }
    panel.contentView = NSHostingView(
      rootView: TransformationView(
        session: session, hostWindow: panel, actions: actions,
        onHeightChange: { [weak self, weak panel] height in
          guard let panel else { return }
          self?.resize(panel, toHeight: height)
        }))
    self.panel = panel
    place(panel, near: selection?.bounds)
    panel.makeKeyAndOrderFront(nil)

    if phase == .noSelection {
      Task { [weak self, weak session] in
        try? await Task.sleep(for: .seconds(1.5))
        guard let self, let session, self.session === session else { return }
        self.close()
      }
    }
  }

  private var actions: TransformationView.Actions {
    TransformationView.Actions(
      choose: { [weak self] in self?.choose($0) },
      apply: { [weak self] in self?.apply() },
      copy: { [weak self] in self?.copy() },
      retry: { [weak self] in self?.retry() },
      back: { [weak self] in self?.back() },
      close: { [weak self] in self?.close() },
      allowAccessibility: { AccessibilityPermission.request() })
  }

  /// Closes the panel. When Llama is in front -- a Service brought it there
  /// -- the app the text came from goes back to the front, where the user
  /// was, unless another panel takes this one's place.
  func close(returningToApp: Bool = true) {
    if returningToApp, NSApp.isActive, let panel, panel.isVisible,
      let app = session?.selection?.app
    {
      app.activate()
    }
    runTask?.cancel()
    runTask = nil
    watchTask?.cancel()
    watchTask = nil
    panel?.onResignKey = nil
    panel?.orderOut(nil)
    panel = nil
    session = nil
  }

  // MARK: - Running

  private func choose(_ choice: TransformationSession.Choice) {
    guard let session, let run = session.run(for: choice) else { return }
    start(run, in: session)
  }

  private func retry() {
    guard let session, let run = session.run else { return }
    start(run, in: session)
  }

  private func back() {
    guard let session else { return }
    runTask?.cancel()
    watchTask?.cancel()
    session.output = ""
    session.phase = .picking
  }

  private func start(_ run: TransformationSession.Run, in session: TransformationSession) {
    guard let text = session.selection?.text else { return }
    runTask?.cancel()
    watchTask?.cancel()
    session.start(run)
    UserSettings.lastTransformationModelId = run.modelId
    runTask = Task { [weak self, weak session] in
      do {
        let output = try await TransformationRunner.run(
          prompt: run.prompt, text: text, modelId: run.modelId,
          onText: { text in
            // A run that's been replaced -- Retry, Back -- may still get what
            // the server had already sent: it's not this run's text.
            guard !Task.isCancelled else { return }
            session?.output = text
          })
        guard let session, !Task.isCancelled else { return }
        session.output = output
        if TransformationPrompt.core(of: output).isEmpty {
          session.phase = .failed("The model wrote nothing.")
        } else {
          session.phase = .done
          self?.watchSelection(of: session)
        }
      } catch {
        guard let session, !Task.isCancelled else { return }
        self?.logger.error("Transformation failed: \(error.localizedDescription, privacy: .public)")
        session.phase = .failed(error.localizedDescription)
      }
    }
  }

  /// Keeps `selectionChanged` current while the result waits, so Apply is
  /// only offered while it would replace the text the result is for.
  private func watchSelection(of session: TransformationSession) {
    watchTask = Task { [weak session] in
      while !Task.isCancelled, let session, session.phase == .done {
        session.selectionChanged = !(session.selection?.isStillSelected ?? false)
        try? await Task.sleep(for: .milliseconds(400))
      }
    }
  }

  // MARK: - Result

  private func apply() {
    guard let session, session.phase == .done, let selection = session.selection else { return }
    guard AccessibilityPermission.isGranted else {
      session.needsAccessibilityToApply = true
      AccessibilityPermission.request()
      return
    }
    guard selection.isStillSelected else {
      session.selectionChanged = true
      return
    }
    guard let app = selection.app, let panel else {
      session.selectionChanged = true
      return
    }
    let result = session.result
    let appName = app.localizedName ?? "the app"
    watchTask?.cancel()
    watchTask = nil
    session.applyFailure = nil
    // Hidden, not closed, until the text is in: the result mustn't be lost
    // if pasting fails. Hidden first, as a panel with the keyboard would
    // take the ⌘V itself. The app the text goes to has to be in front for
    // ⌘V to reach it: a Service brought Llama to the front, and the user
    // may have gone to another app meanwhile.
    panel.orderOut(nil)
    app.activate()
    Task { [weak self, weak session] in
      let deadline = ContinuousClock.now + .seconds(1)
      while !app.isActive, ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(20))
      }
      try? await Task.sleep(for: .milliseconds(100))
      // Another panel took this one's place meanwhile.
      guard let self, let session, self.session === session else { return }
      guard app.isActive else {
        self.applyFailed(
          in: session, "\(appName) didn't come back to the front: nothing was pasted.")
        return
      }
      switch TextInserter.shared.insert(result) {
      case .pasted, .pastedOverClipboard, .pastedWithoutAccess:
        self.close(returningToApp: false)
      case .copied:
        session.needsAccessibilityToApply = true
        self.applyFailed(in: session, nil)
      case .clipboardKept:
        self.applyFailed(
          in: session, "The clipboard took too long to save: nothing was pasted.")
      }
    }
  }

  /// Shows the result again, as it was before Apply, with why nothing was
  /// pasted.
  private func applyFailed(in session: TransformationSession, _ reason: String?) {
    logger.error("Apply failed: \(reason ?? "no Accessibility", privacy: .public)")
    session.applyFailure = reason
    panel?.makeKeyAndOrderFront(nil)
    watchSelection(of: session)
  }

  private func copy() {
    guard let session, session.phase == .done else { return }
    Clipboard.copy(session.result)
    close()
  }

  // MARK: - Placement

  private static let width: CGFloat = 440
  private static let gap: CGFloat = 6

  /// Under the selection, left edges lined up, when the app says where it is;
  /// under the pointer otherwise. Above, when there's no room under it.
  private func place(_ panel: NSPanel, near bounds: CGRect?) {
    let anchor =
      bounds ?? CGRect(origin: NSEvent.mouseLocation, size: .zero).insetBy(dx: 0, dy: -10)
    let screen =
      NSScreen.screens.first { $0.frame.intersects(anchor.insetBy(dx: -1, dy: -1)) }
      ?? NSScreen.main
    guard let visible = screen?.visibleFrame else { return }
    // Room for the picker as it first shows, before it reports its height.
    let expected: CGFloat = 240
    let isTop = anchor.minY - Self.gap - expected >= visible.minY
    anchorEdge = isTop ? (anchor.minY - Self.gap, true) : (anchor.maxY + Self.gap, false)
    let x = min(max(anchor.minX, visible.minX + 8), visible.maxX - Self.width - 8)
    panel.setFrame(frame(x: x, height: 120), display: false)
  }

  private func resize(_ panel: NSPanel, toHeight height: CGFloat) {
    guard abs(panel.frame.height - height) > 0.5 else { return }
    panel.setFrame(frame(x: panel.frame.minX, height: height), display: true)
    panel.invalidateShadow()
  }

  private func frame(x: CGFloat, height: CGFloat) -> NSRect {
    let y = anchorEdge.isTop ? anchorEdge.y - height : anchorEdge.y
    return NSRect(x: x, y: y, width: Self.width, height: height)
  }
}

/// The "Transform with Llama…" Service declared in Info.plist (`NSServices`).
/// It only takes the selected text: the result waits in the panel for the
/// user to apply it, rather than being handed back to the app, which would
/// stay frozen until the model is done.
final class TransformationService: NSObject {
  @objc func transformText(
    _ pasteboard: NSPasteboard, userData: String?,
    error: AutoreleasingUnsafeMutablePointer<NSString>
  ) {
    guard let text = pasteboard.string(forType: .string) else {
      error.pointee = "No text was selected." as NSString
      return
    }
    MainActor.assumeIsolated {
      TransformationController.shared.open(text: text)
    }
  }
}

/// A borderless floating panel, like `CapturePanel`, that takes the keyboard
/// without bringing Llama to the front: the app the selection is in stays
/// active, with its selection.
final class TransformationPanel: NSPanel {
  var onCancel: (() -> Void)?
  var onResignKey: (() -> Void)?

  init() {
    super.init(
      contentRect: NSRect(x: 0, y: 0, width: 440, height: 120),
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false)
    isFloatingPanel = true
    level = .floating
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
    isOpaque = false
    backgroundColor = .clear
    hasShadow = true
    hidesOnDeactivate = false
    isReleasedWhenClosed = false
  }

  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }

  override func cancelOperation(_ sender: Any?) {
    onCancel?()
  }

  override func resignKey() {
    super.resignKey()
    onResignKey?()
  }
}

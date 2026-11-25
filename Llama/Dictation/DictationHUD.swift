import AppKit
import SwiftUI

/// What the dictation HUD shows.
@MainActor
@Observable
final class DictationHUDModel {
  enum Phase: Equatable {
    case listening
    case transcribing
    /// Something worth a glance that needs no answer; goes away on its own.
    case notice(String)
    /// Something went wrong. Stays until dismissed, or until the next dictation.
    case failure(String)
  }

  struct Action: Identifiable {
    let title: String
    let perform: () -> Void
    var id: String { title }
  }

  var phase: Phase = .listening
  /// Whether the microphone is delivering sound, so it's time to speak.
  var isMicrophoneLive = false
  /// Set when the microphone is taking long enough to open to say so.
  var isMicrophoneSlow = false
  /// Microphone level, from 0 to 1.
  var level: Float = 0
  /// The text so far, from a Live Model. Empty with any other.
  var liveText = ""
  /// Set in the last seconds before the recording stops by itself.
  var secondsLeft: Int?
  /// Buttons offered under a failure or a notice.
  var actions: [Action] = []
}

/// A small floating pill at the bottom of the screen that says what dictation
/// is doing.
///
/// Never takes focus: the text has to land where the user was typing, so the
/// app in front must keep its key window throughout -- including when a button
/// in the pill is clicked.
@MainActor
final class DictationHUD {
  let model = DictationHUDModel()

  private var panel: NSPanel?
  private var hideTask: Task<Void, Never>?

  func showListening() {
    model.isMicrophoneLive = false
    model.isMicrophoneSlow = false
    model.level = 0
    model.liveText = ""
    model.secondsLeft = nil
    show(.listening)
  }

  func showTranscribing() {
    model.secondsLeft = nil
    show(.transcribing)
  }

  func showNotice(_ text: String, actions: [DictationHUDModel.Action] = []) {
    show(.notice(text), actions: actions)
    // Longer when there's a button to reach.
    let delay: Duration = actions.isEmpty ? .seconds(2) : .seconds(6)
    hideTask = Task { [weak self] in
      try? await Task.sleep(for: delay)
      guard !Task.isCancelled else { return }
      self?.hide()
    }
  }

  func showFailure(_ text: String, actions: [DictationHUDModel.Action]) {
    show(.failure(text), actions: actions)
  }

  func hide() {
    hideTask?.cancel()
    hideTask = nil
    panel?.orderOut(nil)
  }

  private func show(
    _ phase: DictationHUDModel.Phase, actions: [DictationHUDModel.Action] = []
  ) {
    hideTask?.cancel()
    hideTask = nil
    model.phase = phase
    model.actions = actions

    let panel = panel ?? makePanel()
    self.panel = panel
    // Clicks pass through unless there's something to click.
    panel.ignoresMouseEvents = actions.isEmpty
    if !panel.isVisible { position(panel) }
    panel.orderFrontRegardless()
  }

  /// The panel is larger than the pill, which sizes itself inside it. The rest
  /// is fully transparent, so clicks there reach what's behind.
  private static let panelSize = NSSize(width: 560, height: 160)

  private func makePanel() -> NSPanel {
    let panel = HUDPanel(
      contentRect: NSRect(origin: .zero, size: Self.panelSize),
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    panel.level = .statusBar
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = false  // drawn by the pill, whose shape changes
    panel.hidesOnDeactivate = false
    panel.contentView = FirstClickHostingView(rootView: DictationHUDView(model: model))
    return panel
  }

  /// Bottom center of the screen the user is typing on.
  private func position(_ panel: NSPanel) {
    guard let frame = NSScreen.main?.visibleFrame else { return }
    panel.setFrameOrigin(
      NSPoint(x: frame.midX - Self.panelSize.width / 2, y: frame.minY + 24))
  }
}

private final class HUDPanel: NSPanel {
  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }
}

/// The panel is never key, so without this every click would be swallowed as
/// the one that would have made it key.
private final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

struct DictationHUDView: View {
  let model: DictationHUDModel

  var body: some View {
    pill
      .padding(20)  // room for the shadow
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
  }

  private var pill: some View {
    HStack(spacing: 10) {
      content
    }
    .font(.system(size: 13))
    .padding(.horizontal, 14)
    .padding(.vertical, 9)
    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
    .overlay(
      RoundedRectangle(cornerRadius: 18).strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
    )
    .shadow(color: .black.opacity(0.25), radius: 8, y: 2)
  }

  @ViewBuilder private var content: some View {
    switch model.phase {
    case .listening:
      LevelMeter(level: model.level, isLive: model.isMicrophoneLive)
      if model.isMicrophoneSlow && !model.isMicrophoneLive {
        Text("Opening microphone…")
          .foregroundStyle(.secondary)
      }
      liveText
      if let seconds = model.secondsLeft {
        Text("\(seconds)s left")
          .monospacedDigit()
          .foregroundStyle(.secondary)
      }

    case .transcribing:
      ProgressView()
        .controlSize(.small)
      // What's there already says as much, and is on its way out with the rest.
      if model.liveText.isEmpty {
        Text("Transcribing…")
      } else {
        liveText
      }

    case .notice(let text):
      Text(text)
      buttons

    case .failure(let text):
      Image(systemName: "exclamationmark.triangle.fill")
        .foregroundStyle(.yellow)
      Text(text)
        .lineLimit(2)
      buttons
    }
  }

  /// The end of the text so far: the words just said are the ones to check.
  @ViewBuilder private var liveText: some View {
    if !model.liveText.isEmpty {
      ViewThatFits(in: .horizontal) {
        Text(model.liveText)
          .lineLimit(1)
          .fixedSize()
        // Three lines, scrolled to the bottom. Not `truncationMode(.head)`:
        // over several lines it keeps the first ones and drops the middle.
        Text(model.liveText)
          .fixedSize(horizontal: false, vertical: true)
          .frame(width: 400, height: 48, alignment: .bottomLeading)
          .clipped()
      }
    }
  }

  private var buttons: some View {
    ForEach(model.actions) { action in
      Button(action.title, action: action.perform)
        .controlSize(.small)
    }
  }
}

/// A row of bars that rise with the microphone level. Grey until there is one,
/// since red says speak.
private struct LevelMeter: View {
  let level: Float
  let isLive: Bool

  /// Each bar's share of the level: taller in the middle.
  private static let weights: [CGFloat] = [0.45, 0.75, 1, 0.75, 0.45]

  var body: some View {
    HStack(spacing: 3) {
      ForEach(Self.weights.indices, id: \.self) { index in
        Capsule()
          .fill(isLive ? Color.red : Color.secondary.opacity(0.5))
          .frame(width: 3, height: 4 + 14 * CGFloat(level) * Self.weights[index])
      }
    }
    .frame(height: 18)
    .animation(.easeOut(duration: 0.1), value: level)
    .accessibilityElement()
    .accessibilityLabel(isLive ? "Listening" : "Opening microphone")
  }
}

import AppKit
import SwiftUI

@MainActor
@Observable
final class DictationHUDModel {
  enum Phase {
    case listening
    case transcribing
    case message(Message)
  }

  enum Step {
    case loadingModel
    case transcribing
    case rewriting
    /// A Live Model writing its last words.
    case finishing

    var title: String {
      switch self {
      case .loadingModel: "Loading model"
      case .transcribing: "Transcribing"
      case .rewriting: "Rewriting"
      case .finishing: "Finishing"
      }
    }
  }

  struct Message {
    enum Symbol { case success, warning, microphoneOff }

    var symbol: Symbol?
    var title: String
    var help: String?
    /// Dictated text, on the clipboard for the user to paste.
    var text: String?
    var kept: Kept?
    /// Buttons, the main one last. One by itself only closes the card.
    var actions: [Action] = []
  }

  /// A recording kept for a retry, as the card shows it: not its samples,
  /// which SwiftUI would hold on to as long as it keeps the card.
  struct Kept {
    let levels: [Float]
    let duration: TimeInterval

    init(_ recording: Recording) {
      levels = recording.meterLevels(count: 46)
      duration = recording.openDuration
    }
  }

  struct Action: Identifiable {
    let title: String
    let perform: () -> Void
    var id: String { title }
  }

  var phase: Phase = .listening
  var step: Step = .transcribing
  var isMicrophoneLive = false
  var isMicrophoneSlow = false
  var inputName: String?
  /// Microphone levels, from 0 to 1, the last one now.
  var levels: [Float] = []
  var liveText = ""
  var duration: TimeInterval = 0 {
    didSet { isLong = limit.isFinite && duration >= min(Self.gaugeStart, limit / 2) }
  }
  /// How long the recording may go on, if not for good. The gauge shows from
  /// a minute in, or halfway through a shorter one.
  var limit: TimeInterval = .infinity
  /// Whether the card shows how much of the time is used. Kept apart from
  /// `duration`, which changes four times a second, so the card's layout is
  /// only redrawn when this does.
  private(set) var isLong = false
  var secondsLeft: Int?
  var isHandsFree = false
  var shortcut: String?
  var modelName = ""
  var isCancelable = false

  static let levelCount = 64
  private static let gaugeStart: TimeInterval = 60

  func append(level: Float) {
    levels.append(level)
    if levels.count > Self.levelCount { levels.removeFirst(levels.count - Self.levelCount) }
  }
}

/// A small floating card at the bottom of the screen that says what dictation
/// is doing.
///
/// Never takes focus: the text has to land where the user was typing, so the
/// app in front must keep its key window throughout -- including when a button
/// in the card is clicked.
@MainActor
final class DictationHUD {
  let model = DictationHUDModel()

  private var panel: NSPanel?
  private var hideTask: Task<Void, Never>?

  func showListening(isCancelable: Bool, modelName: String, limit: TimeInterval) {
    model.limit = limit
    model.isMicrophoneLive = false
    model.isMicrophoneSlow = false
    model.inputName = nil
    model.levels = []
    model.liveText = ""
    model.duration = 0
    model.secondsLeft = nil
    model.isHandsFree = false
    model.isCancelable = isCancelable
    model.modelName = modelName
    show(.listening)
  }

  func showTranscribing() {
    model.secondsLeft = nil
    show(.transcribing)
  }

  func showTranscribing(_ recording: Recording, isCancelable: Bool, modelName: String) {
    model.levels = recording.meterLevels(count: DictationHUDModel.levelCount)
    // The text of the attempt that failed, which this one writes again.
    model.liveText = ""
    model.duration = recording.openDuration
    model.isCancelable = isCancelable
    model.modelName = modelName
    showTranscribing()
  }

  func show(_ message: DictationHUDModel.Message, for duration: Duration? = nil) {
    show(.message(message))
    announce(message)
    guard let duration else { return }
    hideTask = Task { [weak self] in
      try? await Task.sleep(for: duration)
      guard !Task.isCancelled else { return }
      self?.hide()
    }
  }

  /// The card never takes focus, so VoiceOver wouldn't read it otherwise.
  /// Messages only: they come once the microphone is closed, and VoiceOver
  /// speaking while it's open would be in the dictation.
  private func announce(_ message: DictationHUDModel.Message) {
    NSAccessibility.post(
      element: NSApp as Any, notification: .announcementRequested,
      userInfo: [
        .announcement: Self.announcement(for: message),
        .priority: NSAccessibilityPriorityLevel.high.rawValue,
      ])
  }

  static func announcement(for message: DictationHUDModel.Message) -> String {
    [message.title, message.help].compactMap { $0 }.joined(separator: ". ")
  }

  func hide() {
    hideTask?.cancel()
    hideTask = nil
    panel?.orderOut(nil)
  }

  private func show(_ phase: DictationHUDModel.Phase) {
    hideTask?.cancel()
    hideTask = nil
    model.phase = phase
    model.shortcut = UserSettings.dictationShortcut?.displayString

    let panel = panel ?? makePanel()
    self.panel = panel
    if case .message(let message) = phase {
      panel.ignoresMouseEvents = message.actions.isEmpty
    } else {
      panel.ignoresMouseEvents = true
    }
    if !panel.isVisible { position(panel) }
    panel.orderFrontRegardless()
  }

  /// The panel is larger than the card, which sizes itself inside it. The rest
  /// is fully transparent, so clicks there reach what's behind.
  private static let panelSize = NSSize(width: 480, height: 320)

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
    panel.hasShadow = false  // drawn by the card, whose shape changes
    panel.hidesOnDeactivate = false
    panel.contentView = FirstClickHostingView(rootView: DictationHUDView(model: model))
    return panel
  }

  private func position(_ panel: NSPanel) {
    guard let frame = NSScreen.main?.visibleFrame else { return }
    panel.setFrameOrigin(
      NSPoint(x: frame.midX - Self.panelSize.width / 2, y: frame.minY + 14))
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
    card
      .padding(30)  // room for the shadow
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
  }

  private var card: some View {
    VStack(alignment: .leading, spacing: 10) {
      switch model.phase {
      case .listening: ListeningContent(model: model)
      case .transcribing: TranscribingContent(model: model)
      case .message(let message): MessageContent(message: message)
      }
    }
    .font(.system(size: 13))
    .padding(.horizontal, 16)
    .padding(.vertical, 12)
    // The same from one state of a dictation to the next, so nothing moves
    // under the user's eyes. Only text makes it taller.
    .frame(width: 420, alignment: .leading)
    .frame(minHeight: minHeight, alignment: .top)
    // The shadow is the background's: on the card, what's in it would cast one.
    .background(
      .regularMaterial.shadow(.drop(color: .black.opacity(0.22), radius: 10, y: 3)), in: shape
    )
    .overlay(shape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
    .fixedSize(horizontal: false, vertical: true)
  }

  private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 14, style: .continuous) }

  private var minHeight: CGFloat? {
    if case .message = model.phase { nil } else { 108 }
  }
}

// MARK: - Recording

/// What changes several times a second -- the levels, the time -- is read by
/// views of its own, so the rest of the card isn't redrawn with it.
private struct ListeningContent: View {
  let model: DictationHUDModel

  private var title: String {
    if model.isMicrophoneLive { return "Listening" }
    // Most microphones open too fast for anything here to be read.
    return model.isMicrophoneSlow ? "Opening microphone" : ""
  }

  var body: some View {
    HStack(spacing: 10) {
      LiveLevelMeter(model: model)
      Text(title)
        .fontWeight(.semibold)
      if let seconds = model.secondsLeft {
        Text("\(seconds)s left")
          .fontWeight(.semibold)
          .monospacedDigit()
          .foregroundStyle(.red)
      } else if model.isMicrophoneLive {
        ElapsedText(model: model)
      }
      Spacer(minLength: 0)
      CancelHint(model: model)
    }

    if !model.isMicrophoneLive {
      if model.isMicrophoneSlow {
        Text((model.inputName.map { "\($0). " } ?? "") + "Speak when the bars turn red.")
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .truncationMode(.middle)
        ProgressView()
          .progressViewStyle(.linear)
          .controlSize(.small)
      }
    } else {
      if model.liveText.isEmpty {
        LiveWaveform(model: model, color: .red)
      } else {
        TailText(text: Text(model.liveText))
      }
      if model.isLong {
        LiveTimeGauge(model: model)
      } else if model.liveText.isEmpty, let shortcut = model.shortcut {
        Text(
          model.isHandsFree
            ? "Press \(shortcut) again to finish" : "Release \(shortcut) to finish"
        )
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
      }
    }
  }
}

private struct LiveLevelMeter: View {
  let model: DictationHUDModel

  var body: some View {
    LevelMeter(level: model.levels.last ?? 0, isLive: model.isMicrophoneLive)
  }
}

private struct LiveWaveform: View {
  let model: DictationHUDModel
  let color: Color

  var body: some View {
    Waveform(levels: model.levels, color: color)
  }
}

private struct ElapsedText: View {
  let model: DictationHUDModel

  var body: some View {
    Text(DurationText.string(model.duration))
      .monospacedDigit()
      .foregroundStyle(.secondary)
  }
}

private struct LiveTimeGauge: View {
  let model: DictationHUDModel

  var body: some View {
    TimeGauge(share: model.duration / model.limit)
  }
}

// MARK: - Transcribing

private struct TranscribingContent: View {
  let model: DictationHUDModel

  var body: some View {
    HStack(spacing: 10) {
      ProgressView()
        .controlSize(.small)
      Text(model.step.title)
        .fontWeight(.semibold)
      // The last words are moments away, however long the rest was.
      if model.step != .finishing {
        Text("\(DurationText.string(model.duration)) of speech")
          .monospacedDigit()
          .foregroundStyle(.secondary)
      }
      Spacer(minLength: 0)
      CancelHint(model: model)
    }

    if model.liveText.isEmpty {
      Waveform(levels: model.levels, color: .secondary)
      Text("\(model.modelName), on this Mac")
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .truncationMode(.middle)
    } else {
      TimelineView(.periodic(from: .now, by: 0.6)) { context in
        let isOn = Int(context.date.timeIntervalSinceReferenceDate / 0.6).isMultiple(of: 2)
        TailText(
          text: Text(model.liveText)
            + Text(" ●").font(.system(size: 9)).foregroundStyle(.secondary.opacity(isOn ? 1 : 0.2)))
      }
    }
  }
}

// MARK: - Messages

private struct MessageContent: View {
  let message: DictationHUDModel.Message

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 10) {
      symbol
      Text(message.title)
        .fontWeight(.semibold)
        .lineLimit(4)
        .fixedSize(horizontal: false, vertical: true)
      if message.text != nil {
        Spacer(minLength: 0)
        KeyHint(label: "Paste", key: "⌘V")
      }
    }

    if let text = message.text {
      Text(text)
        .font(.system(size: 15))
        .lineLimit(3)
    }
    if let help = message.help {
      Text(help)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
    // Not worth showing when there's next to nothing in it: a microphone
    // unplugged right away.
    if let kept = message.kept, kept.duration >= 0.5 {
      HStack(spacing: 12) {
        Waveform(levels: kept.levels, color: .secondary, height: 20)
        Spacer(minLength: 0)
        Text("\(DurationText.string(kept.duration)) kept")
          .monospacedDigit()
          .foregroundStyle(.secondary)
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 7)
      .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    }
    if !message.actions.isEmpty {
      HStack(spacing: 8) {
        Spacer(minLength: 0)
        ForEach(message.actions) { action in
          Button(action.title, action: action.perform)
            .buttonStyle(
              CardButtonStyle(
                isPrimary: message.actions.count > 1 && action.id == message.actions.last?.id))
        }
      }
    }
  }

  @ViewBuilder private var symbol: some View {
    switch message.symbol {
    case .success:
      Image(systemName: "checkmark").foregroundStyle(.green)
    case .warning:
      Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
    case .microphoneOff:
      Image(systemName: "mic.slash.fill").foregroundStyle(.secondary)
    case nil:
      EmptyView()
    }
  }
}

// MARK: - Parts

/// The end of a text that may be long: the words just said are the ones to
/// check. Not `truncationMode(.head)`: over several lines it keeps the first
/// ones and drops the middle.
private struct TailText: View {
  let text: Text

  var body: some View {
    text
      .font(.system(size: 15))
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxHeight: 114, alignment: .bottom)
      .clipped()
      .fixedSize(horizontal: false, vertical: true)
  }
}

private enum DurationText {
  static func string(_ duration: TimeInterval) -> String {
    let seconds = Int(max(duration, 0))
    return String(format: "%d:%02d", seconds / 60, seconds % 60)
  }
}

private struct KeyHint: View {
  let label: String
  let key: String

  var body: some View {
    HStack(spacing: 6) {
      Text(label)
        .foregroundStyle(.secondary)
      Text(key)
        .font(.system(size: 11, weight: .medium))
        .padding(.horizontal, 6)
        .padding(.vertical, 1)
        .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
    }
    .fixedSize()
  }
}

private struct CancelHint: View {
  let model: DictationHUDModel

  var body: some View {
    if model.isCancelable { KeyHint(label: "Cancel", key: "esc") }
  }
}

/// A button drawn by hand: the panel is never key, and the system draws its
/// main buttons grey in a window that isn't.
private struct CardButtonStyle: ButtonStyle {
  let isPrimary: Bool

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .fontWeight(isPrimary ? .medium : .regular)
      .foregroundStyle(isPrimary ? Color.white : Color.primary)
      .padding(.horizontal, 12)
      .frame(height: 28)
      .background(
        isPrimary ? Color.accentColor : Color.primary.opacity(0.08),
        in: RoundedRectangle(cornerRadius: 7)
      )
      .contentShape(RoundedRectangle(cornerRadius: 7))
      .opacity(configuration.isPressed ? 0.7 : 1)
  }
}

/// Drawn by hand, for the same reason as `CardButtonStyle`.
private struct TimeGauge: View {
  let share: Double

  var body: some View {
    Capsule()
      .fill(Color.primary.opacity(0.1))
      .overlay(alignment: .leading) {
        GeometryReader { proxy in
          Capsule()
            .fill(Color.red)
            .frame(width: proxy.size.width * min(max(share, 0), 1))
        }
      }
      .frame(height: 4)
      .accessibilityElement()
      .accessibilityLabel("Time used")
      .accessibilityValue(Text(min(max(share, 0), 1), format: .percent.precision(.fractionLength(0))))
  }
}

private struct Waveform: View {
  let levels: [Float]
  let color: Color
  var height: CGFloat = 24

  var body: some View {
    HStack(spacing: 3) {
      ForEach(levels.indices, id: \.self) { index in
        Capsule()
          .fill(color)
          .frame(width: 3, height: 4 + (height - 4) * CGFloat(levels[index]))
      }
    }
    .frame(height: height)
    .accessibilityHidden(true)
  }
}

/// Grey until the microphone is live, since red says speak.
private struct LevelMeter: View {
  let level: Float
  let isLive: Bool

  private static let weights: [CGFloat] = [0.6, 1, 0.6]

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

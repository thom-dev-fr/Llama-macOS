import AppKit

/// Stands in the menu for the Dictation section until dictation can be used,
/// so the feature can be found: a click opens its Settings, which say what's
/// missing too.
final class DictationSetupRow: ItemView {
  private let open: () -> Void

  init(subtitle: String, open: @escaping () -> Void) {
    self.open = open
    super.init(frame: .zero)

    // The grammar of the Browse models row: a symbol in a model row's circle,
    // a label over a caption, a glyph for what the click does.
    let icon = IconView()
    icon.image = NSImage(systemSymbolName: "mic", accessibilityDescription: nil)
    icon.inactiveTintColor = Theme.Colors.modelIconTint

    let title = Theme.primaryLabel("Dictate in any app")
    let caption = Theme.tertiaryLabel(subtitle)
    let text = NSStackView(views: [title, caption])
    text.orientation = .vertical
    text.alignment = .leading
    text.spacing = Layout.textLineSpacing

    let chevron = NSImageView()
    Theme.configure(chevron, symbol: "chevron.right", color: .tertiaryLabelColor, pointSize: 11)
    chevron.setContentHuggingPriority(.required, for: .horizontal)

    let stack = NSStackView(views: [icon, text, .flexibleSpacer(), chevron])
    stack.alignment = .centerY
    stack.spacing = 6
    contentView.addSubview(stack)
    stack.pinToSuperview()

    NSLayoutConstraint.activate([
      widthAnchor.constraint(equalToConstant: Layout.menuWidth),
      heightAnchor.constraint(equalToConstant: 40),
    ])
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityLabel("Dictate in any app")
    setAccessibilityHelp(subtitle)
    addGesture(action: #selector(click))
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  /// What stands between the user and dictating, the first thing first.
  static func subtitle(engineSupported: Bool, hasShortcut: Bool, hasModel: Bool) -> String {
    if !engineSupported { return "Needs llama.cpp \(DictationModel.minEngine.tag) or newer" }
    if !hasModel { return "Needs a speech model" }
    if !hasShortcut { return "Set a shortcut to start" }
    return "Set up dictation"
  }

  @objc private func click() {
    open()
  }
}

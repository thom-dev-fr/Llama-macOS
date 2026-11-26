import AppKit

/// The text of the last dictation, to copy or to insert again: pasted where
/// nothing takes text it's otherwise gone, as the clipboard has been restored
/// by then.
final class LastDictationView: ItemView {
  private let text: String
  private let copy: (String) -> Void
  private let insert: (String) -> Void
  private let card = NSView()
  private let copyLabel = Theme.primaryLabel("Copy")

  override var highlightEnabled: Bool { false }

  /// `copy` and `insert` are given `text`: what the card shows, whatever was
  /// dictated since.
  init(
    text: String, copy: @escaping (String) -> Void = Clipboard.copy,
    insert: @escaping (String) -> Void
  ) {
    self.text = text
    self.copy = copy
    self.insert = insert
    super.init(frame: .zero)

    let icon = NSImageView()
    Theme.configure(icon, symbol: "mic", color: Theme.Colors.textSecondary, pointSize: 11)
    let heading = NSStackView(views: [icon, Theme.tertiaryLabel("Last dictation")])
    heading.spacing = 4

    let body = Theme.primaryLabel(text)
    body.usesSingleLineMode = false
    body.cell?.wraps = true
    body.cell?.isScrollable = false
    body.lineBreakMode = .byWordWrapping
    body.maximumNumberOfLines = 3
    body.cell?.truncatesLastVisibleLine = true
    body.preferredMaxLayoutWidth = Layout.menuWidth - 2 * (Layout.outerHorizontalPadding + 5 + 12)

    let copy = LastDictationButton(label: copyLabel)
    addGesture(to: copy, action: #selector(copyLast))
    let buttons = NSStackView(views: [copy])
    buttons.spacing = 8
    buttons.distribution = .fillEqually
    // Without the permission to paste, inserting would only copy.
    if DictationPermissions.canInsert {
      let insert = LastDictationButton(label: Theme.primaryLabel("Insert"))
      addGesture(to: insert, action: #selector(insertLast))
      buttons.addArrangedSubview(insert)
    }

    let stack = NSStackView(views: [heading, body, buttons])
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 8
    card.wantsLayer = true
    card.addSubview(stack)
    stack.pinToSuperview(top: 10, leading: 12, trailing: 12, bottom: 12)
    addSubview(card)
    card.pinToSuperview(
      top: 2, leading: Layout.outerHorizontalPadding + 5,
      trailing: Layout.outerHorizontalPadding + 5, bottom: 2)

    NSLayoutConstraint.activate([
      widthAnchor.constraint(equalToConstant: Layout.menuWidth),
      buttons.widthAnchor.constraint(equalTo: stack.widthAnchor),
    ])
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func updateLayer() {
    card.layer?.cornerRadius = 10
    card.layer?.setBackgroundColor(Theme.Colors.subtleBackground, in: self)
  }

  override var wantsUpdateLayer: Bool { true }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsDisplay = true
  }

  @objc func copyLast() {
    copy(text)
    copyLabel.stringValue = "Copied"
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
      self?.copyLabel.stringValue = "Copy"
    }
  }

  @objc func insertLast() {
    dismissMenu()
    // Once the menu is gone, which is when the run loop leaves the mode it
    // tracks the mouse in: until then the menu gets the keystrokes.
    RunLoop.main.perform(inModes: [.default]) { [insert, text] in
      MainActor.assumeIsolated { insert(text) }
    }
  }
}

/// A button that keeps its looks in a menu, where the system's grey out when
/// the app isn't in front.
private final class LastDictationButton: NSView {
  init(label: NSTextField) {
    super.init(frame: .zero)
    wantsLayer = true
    translatesAutoresizingMaskIntoConstraints = false
    label.translatesAutoresizingMaskIntoConstraints = false
    addSubview(label)
    NSLayoutConstraint.activate([
      heightAnchor.constraint(equalToConstant: 26),
      label.centerXAnchor.constraint(equalTo: centerXAnchor),
      label.centerYAnchor.constraint(equalTo: centerYAnchor),
    ])
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityLabel(label.stringValue)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override var wantsUpdateLayer: Bool { true }

  override func updateLayer() {
    layer?.cornerRadius = 6
    layer?.setBackgroundColor(Theme.Colors.subtleBackground, in: self)
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsDisplay = true
  }
}

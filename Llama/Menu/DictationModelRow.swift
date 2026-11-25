import AppKit

/// A model in the menu's Dictation section: picks it as the Dictation Model.
final class DictationModelRow: ItemView {
  private let modelId: String

  init(model: Model, isSelected: Bool, showTags: Bool) {
    modelId = model.id
    super.init(frame: .zero)

    let radio = NSImageView()
    Theme.configure(
      radio, symbol: isSelected ? "largecircle.fill.circle" : "circle",
      color: isSelected ? .controlAccentColor : Theme.Colors.modelIconTint)
    radio.widthAnchor.constraint(equalToConstant: 20).isActive = true

    let title = Theme.primaryLabel(ModelIdParser.plainName(model.id, showTags: showTags))
    let subtitle = Theme.tertiaryLabel(Self.subtitle(for: model))
    for label in [title, subtitle] {
      label.lineBreakMode = .byTruncatingTail
      label.maximumNumberOfLines = 1
      label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }
    let text = NSStackView(views: [title, subtitle])
    text.orientation = .vertical
    text.alignment = .leading
    text.spacing = Layout.textLineSpacing

    let stack = NSStackView(views: [radio, text, .flexibleSpacer()])
    stack.spacing = 6
    contentView.addSubview(stack)
    stack.pinToSuperview()

    NSLayoutConstraint.activate([
      widthAnchor.constraint(equalToConstant: Layout.menuWidth),
      heightAnchor.constraint(equalToConstant: 40),
    ])
    setAccessibilityElement(true)
    setAccessibilityRole(.radioButton)
    setAccessibilityLabel(title.stringValue)
    setAccessibilityValue(isSelected)
    addGesture(action: #selector(pick))
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  /// What sets the models apart when dictating.
  private static func subtitle(for model: Model) -> String {
    if DictationModel.route(for: model) == .live { return "Writes as you speak" }
    return DictationModel.takesVocabulary(model)
      ? "Writes when you finish, takes a vocabulary" : "Writes when you finish"
  }

  /// The menu rebuilds on the change. A dictation under way keeps its model.
  @objc private func pick() {
    UserSettings.dictationModelId = modelId
  }
}

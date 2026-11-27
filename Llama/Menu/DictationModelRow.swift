import AppKit

/// The menu's Dictation Model, one row whatever the number of models: they're
/// picked in its submenu, grouped by when they write.
final class DictationModelRow: ItemView, NSMenuDelegate {
  /// Kept here: a menu item holds its target weakly.
  private let picker: DictationModelPicker
  /// While the submenu is open the mouse is in it, not on this row, which
  /// stays highlighted as the row a submenu came from does.
  private var submenuIsOpen = false

  init(selected: Model?, showTags: Bool) {
    picker = DictationModelPicker()
    super.init(frame: .zero)

    let icon = NSImageView()
    Theme.configure(icon, symbol: "mic", color: Theme.Colors.modelIconTint)
    icon.widthAnchor.constraint(equalToConstant: 20).isActive = true

    let title = Theme.primaryLabel("Model")
    title.setContentHuggingPriority(.required, for: .horizontal)
    let name = selected.map { ModelIdParser.plainName($0.id, showTags: showTags) } ?? "None"
    let value = Theme.secondaryLabel(name)
    value.lineBreakMode = .byTruncatingTail
    value.maximumNumberOfLines = 1
    value.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    let chevron = NSImageView()
    Theme.configure(chevron, symbol: "chevron.right", pointSize: 10)
    chevron.setContentHuggingPriority(.required, for: .horizontal)

    let stack = NSStackView(views: [icon, title, .flexibleSpacer(), value, chevron])
    stack.spacing = 6
    contentView.addSubview(stack)
    stack.pinToSuperview()

    NSLayoutConstraint.activate([
      widthAnchor.constraint(equalToConstant: Layout.menuWidth),
      heightAnchor.constraint(equalToConstant: 28),
    ])
    setAccessibilityElement(true)
    setAccessibilityRole(.popUpButton)
    setAccessibilityLabel("Dictation Model")
    setAccessibilityValue(name)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  /// The row as a menu item, its submenu listing `models`. Unlike the menu's
  /// other rows it's enabled: a disabled item doesn't open its submenu.
  static func item(
    models: [Model], selectedId: String?, openSettings: @escaping () -> Void
  ) -> NSMenuItem {
    let showTags = { (model: Model) in
      let key = ModelIdParser.displayKey(model.id)
      return models.filter { ModelIdParser.displayKey($0.id) == key }.count > 1
    }
    let selected = models.first { $0.id == selectedId }
    let row = DictationModelRow(selected: selected, showTags: selected.map(showTags) ?? false)
    row.picker.openSettings = openSettings

    let submenu = NSMenu()
    submenu.autoenablesItems = false
    for item in submenuItems(models: models, selectedId: selectedId, showTags: showTags) {
      item.target = row.picker
      submenu.addItem(item)
    }
    submenu.delegate = row

    let item = NSMenuItem()
    item.view = row
    item.submenu = submenu
    return item
  }

  /// Live Models first, then those that write once the user is done; each
  /// says if it takes a vocabulary, and the last item opens Settings.
  static func submenuItems(
    models: [Model], selectedId: String?, showTags: (Model) -> Bool
  ) -> [NSMenuItem] {
    let live = models.filter { DictationModel.route(for: $0) == .live }
    let after = models.filter { DictationModel.route(for: $0) != .live }
    var items: [NSMenuItem] = []
    for (title, group) in [("Writes as you speak", live), ("Writes when you finish", after)]
    where !group.isEmpty {
      if !items.isEmpty { items.append(.separator()) }
      items.append(.sectionHeader(title: title))
      for model in group {
        let item = NSMenuItem(
          title: ModelIdParser.plainName(model.id, showTags: showTags(model)),
          action: #selector(DictationModelPicker.pick(_:)), keyEquivalent: "")
        item.representedObject = model.id
        item.state = model.id == selectedId ? .on : .off
        if DictationModel.takesVocabulary(model) {
          item.badge = NSMenuItemBadge(string: "Vocabulary")
        }
        items.append(item)
      }
    }
    items.append(.separator())
    items.append(
      NSMenuItem(
        title: "Dictation Settings…", action: #selector(DictationModelPicker.openSettings(_:)),
        keyEquivalent: ""))
    return items
  }

  override func setHighlight(_ highlighted: Bool) {
    super.setHighlight(highlighted || submenuIsOpen)
  }

  func menuWillOpen(_ menu: NSMenu) {
    submenuIsOpen = true
    setHighlight(true)
  }

  func menuDidClose(_ menu: NSMenu) {
    submenuIsOpen = false
    let mouse = window.map { convert($0.mouseLocationOutsideOfEventStream, from: nil) }
    setHighlight(mouse.map { bounds.contains($0) } ?? false)
  }
}

/// What the submenu's items do.
final class DictationModelPicker: NSObject {
  var openSettings: () -> Void = {}

  /// The menu rebuilds on the change. A dictation under way keeps its model.
  @objc func pick(_ sender: NSMenuItem) {
    UserSettings.dictationModelId = sender.representedObject as? String
  }

  @objc func openSettings(_ sender: NSMenuItem) {
    openSettings()
  }
}

/// The Dictation section's header: its name, and its shortcut as key caps.
final class DictationHeaderView: ItemView {
  override var highlightEnabled: Bool { false }

  init(keys: [String]) {
    super.init(frame: .zero)

    let title = Theme.secondaryLabel("Dictation")
    title.textColor = Theme.Colors.textPrimary

    let caps = NSStackView(views: keys.map(KeyCap.init(key:)))
    caps.spacing = 3
    caps.setHuggingPriority(.required, for: .horizontal)

    let stack = NSStackView(views: [title, .flexibleSpacer(), caps])
    stack.alignment = .centerY
    contentView.addSubview(stack)
    stack.pinToSuperview()

    widthAnchor.constraint(equalToConstant: Layout.menuWidth).isActive = true
    setAccessibilityElement(true)
    setAccessibilityRole(.staticText)
    setAccessibilityLabel("Dictation, \(keys.joined())")
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// One key of a shortcut, drawn as a key.
private final class KeyCap: NSView {
  init(key: String) {
    super.init(frame: .zero)
    wantsLayer = true
    translatesAutoresizingMaskIntoConstraints = false
    let label = Theme.secondaryLabel(key)
    label.font = .systemFont(ofSize: 11, weight: .medium)
    label.textColor = Theme.Colors.textPrimary
    label.translatesAutoresizingMaskIntoConstraints = false
    addSubview(label)
    // As wide as its key and no wider, but never narrower than tall: a
    // single glyph gets a square cap.
    let snug = widthAnchor.constraint(equalTo: label.widthAnchor, constant: 10)
    snug.priority = .defaultHigh
    NSLayoutConstraint.activate([
      heightAnchor.constraint(equalToConstant: 18),
      widthAnchor.constraint(greaterThanOrEqualToConstant: 18),
      snug,
      label.centerYAnchor.constraint(equalTo: centerYAnchor),
      label.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 5),
      label.centerXAnchor.constraint(equalTo: centerXAnchor),
    ])
    setContentHuggingPriority(.required, for: .horizontal)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override var wantsUpdateLayer: Bool { true }

  override func updateLayer() {
    layer?.cornerRadius = 4
    layer?.borderWidth = 1
    layer?.setBackgroundColor(Theme.Colors.subtleBackground, in: self)
    layer?.setBorderColor(Theme.Colors.border, in: self)
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsDisplay = true
  }
}

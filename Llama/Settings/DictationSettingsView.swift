import SwiftUI

/// The Dictation tab -- speaking instead of typing, in any app.
///
/// Each row is a view of its own, holding its own setting: typing in one
/// doesn't redraw the others.
struct DictationSettingsView: View {
  @State private var modelId = UserSettings.dictationModelId
  @State private var models = DictationChoice.dictation(DictationModel.eligible)
  @State private var isEngineSupported = DictationModel.isEngineSupported

  var body: some View {
    let selected = models.first { $0.id == modelId }
    Form {
      Section {
        ShortcutSettingRow()
      }

      Section {
        ModelSettingRow(models: models, modelId: $modelId, isEngineSupported: isEngineSupported)
        if !models.isEmpty { LanguageSettingRow(detectsLanguage: selected?.detectsLanguage ?? false) }
        if selected?.takesVocabulary == true { VocabularySettingRow() }
      }

      PermissionsSettingsSection()
    }
    .formStyle(.grouped)
    .onChange(of: modelId) { _, newValue in
      UserSettings.dictationModelId = newValue
    }
    // Installs and deletes happen while this tab is open (the menu stays
    // usable), and both change what can be picked.
    .onReceive(NotificationCenter.default.publisher(for: .LBModelDownloadedListDidChange)) { _ in
      models = DictationChoice.dictation(DictationModel.eligible)
    }
    .onReceive(NotificationCenter.default.publisher(for: .LBDictationModelDidChange)) { _ in
      modelId = UserSettings.dictationModelId
    }
    .onReceive(NotificationCenter.default.publisher(for: .LBServerStateDidChange)) { _ in
      isEngineSupported = DictationModel.isEngineSupported
    }
  }
}

/// A model as the tab offers it: what's read from it worked out once, when the
/// installed models change, rather than each time a row is drawn.
struct DictationChoice: Identifiable, Equatable {
  let id: String
  let name: String
  var detectsLanguage = false
  var takesVocabulary = false

  /// Named as the menu names them: with their tags where two share a name.
  static func dictation(_ models: [Model]) -> [DictationChoice] {
    let colliding = ModelIdParser.collidingDisplayKeys(in: models.map(\.id))
    return models.map { model in
      DictationChoice(
        id: model.id,
        name: ModelIdParser.plainName(
          model.id, showTags: colliding.contains(ModelIdParser.displayKey(model.id))),
        detectsLanguage: DictationModel.route(for: model) == .live,
        takesVocabulary: DictationModel.takesVocabulary(model))
    }
  }
}

// MARK: - Shortcut

private struct ShortcutSettingRow: View {
  @State private var shortcut = UserSettings.dictationShortcut
  @State private var caution = DictationController.shared.shortcutCaution

  var body: some View {
    SettingRow(
      title: "Shortcut",
      description: "Hold it while you speak, or tap it to start and again to stop. Esc cancels.",
      caution: caution
    ) {
      HStack(spacing: 6) {
        // Resetting means clearing: no shortcut is the default.
        if shortcut != nil {
          RestoreDefaultButton { shortcut = nil }
        }
        ShortcutRecorder(combo: $shortcut)
      }
    }
    .onChange(of: shortcut) { _, newValue in
      // The setter makes the controller re-register the hotkey immediately.
      UserSettings.dictationShortcut = newValue
    }
    // Whether the shortcut works is only known once it's registered: right
    // after it's picked, or later, when Quick prompt lets go of it.
    .onReceive(
      NotificationCenter.default.publisher(for: .LBDictationShortcutRegistrationDidChange)
    ) { _ in
      caution = DictationController.shared.shortcutCaution
    }
  }
}

// MARK: - Model

private struct ModelSettingRow: View {
  let models: [DictationChoice]
  @Binding var modelId: String?
  let isEngineSupported: Bool

  var body: some View {
    SettingRow(
      title: "Model", description: description,
      caution: isEngineSupported
        ? nil : "Dictation needs llama.cpp \(DictationModel.minEngine.tag) or newer."
    ) {
      if models.isEmpty {
        Button("Browse models") {
          NSWorkspace.shared.open(Catalog.browseURL)
        }
      } else {
        Picker("Model", selection: $modelId) {
          Text("None").tag(String?.none)
          ForEach(models) { model in
            Text(model.name).tag(String?.some(model.id))
          }
          // Keeps a pick that isn't installed as an entry of its own: without
          // it the picker would be blank, which reads as unset.
          if let modelId, !models.contains(where: { $0.id == modelId }) {
            Text("\(ModelIdParser.plainName(modelId, showTags: true)) (not installed)")
              .tag(String?.some(modelId))
          }
        }
        .labelsHidden()
        .fixedSize()
      }
    }
  }

  private var description: String {
    if models.isEmpty {
      return "None of the installed models can be used for dictation. Models that can include LFM3 Audio, Gemma 4 E2B and Voxtral Realtime."
    }
    return "The model that turns your speech into text. Loads when you start dictating."
  }
}

// MARK: - Language

private struct LanguageSettingRow: View {
  let detectsLanguage: Bool
  @State private var language = UserSettings.dictationLanguage

  /// In English, like the rest of the app, and the Mac's own language first:
  /// it's the likeliest pick. Worked out once -- the names take a `Locale`
  /// each.
  private static let choices: [(code: String, name: String)] = {
    let named = DictationModel.languages
      .map { (code: $0, name: DictationModel.name(ofLanguage: $0) ?? $0) }
      .sorted { $0.name < $1.name }
    guard
      let own = Locale.preferredLanguages.first
        .flatMap({ Locale(identifier: $0).language.languageCode?.identifier }),
      let first = named.first(where: { $0.code == own })
    else { return named }
    return [first] + named.filter { $0.code != own }
  }()

  var body: some View {
    SettingRow(
      title: "Language",
      description: detectsLanguage
        ? "This model detects the language itself."
        : "Picking one helps with short phrases, where there's little to detect it from."
    ) {
      Picker("Language", selection: $language) {
        Text("Automatic").tag(String?.none)
        Divider()
        ForEach(Self.choices, id: \.code) { choice in
          Text(choice.name).tag(String?.some(choice.code))
        }
      }
      .labelsHidden()
      .fixedSize()
      .disabled(detectsLanguage)
      .onChange(of: language) { _, newValue in
        UserSettings.dictationLanguage = newValue
      }
    }
  }
}

// MARK: - Vocabulary

/// Shown only for a model that takes one, unlike the language: that one can
/// look ignored, while nobody misses a setting they never filled in.
private struct VocabularySettingRow: View {
  @State private var vocabulary = UserSettings.dictationVocabulary.joined(separator: ", ")

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      SettingRow(
        title: "Vocabulary",
        description: "Names and terms to spell right, separated by commas."
      ) { EmptyView() }

      TextField("Vocabulary", text: $vocabulary, prompt: Text("Hugging Face, Qwen3"), axis: .vertical)
        .labelsHidden()
        .lineLimit(2...5)
        .textFieldStyle(.roundedBorder)
        .onChange(of: vocabulary) { _, newValue in
          UserSettings.dictationVocabulary =
            newValue
            .components(separatedBy: CharacterSet(charactersIn: ",\n"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        }
    }
  }
}

// MARK: - Permissions

private struct PermissionsSettingsSection: View {
  @State private var canRecord = DictationPermissions.canRecord
  @State private var canInsert = DictationPermissions.canInsert
  @State private var canReadClipboard = DictationPermissions.canReadClipboard

  var body: some View {
    Section {
      PermissionRow(
        title: "Microphone",
        description: "Records your voice while you dictate, and only then. Nothing is saved to disk.",
        isGranted: canRecord,
        grant: DictationPermissions.requestMicrophone
      )
      // Permissions are granted in System Settings, with this window in the
      // background. Nothing announces the change, so look while it's on
      // screen. On one row: a modifier on several views is applied to each.
      .task {
        while !Task.isCancelled {
          canRecord = DictationPermissions.canRecord
          canInsert = DictationPermissions.canInsert
          canReadClipboard = DictationPermissions.canReadClipboard
          try? await Task.sleep(for: .seconds(1))
        }
      }
      PermissionRow(
        title: "Accessibility",
        description: "Pastes the text where you're typing. Without it, the text is copied for you to paste.",
        isGranted: canInsert,
        grant: DictationPermissions.requestAccessibility
      )
      PermissionRow(
        title: "Clipboard",
        description: "Puts back what you had copied once the text is pasted. macOS calls it Paste from Other Apps: choose Always Allow.",
        isGranted: canReadClipboard,
        grant: DictationPermissions.requestClipboard
      )
    }
  }
}

private struct PermissionRow: View {
  let title: String
  let description: String
  let isGranted: Bool
  let grant: () -> Void

  var body: some View {
    SettingRow(title: title, description: description) {
      if isGranted {
        Label("Allowed", systemImage: "checkmark.circle.fill")
          .foregroundStyle(.secondary)
      } else {
        Button("Allow…", action: grant)
          .accessibilityLabel("Allow \(title)")
      }
    }
  }
}

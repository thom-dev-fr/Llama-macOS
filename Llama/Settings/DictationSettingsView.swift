import SwiftUI

/// The Dictation tab -- speaking instead of typing, in any app.
///
/// Each row is a view of its own, holding its own setting: typing in one
/// doesn't redraw the others.
struct DictationSettingsView: View {
  @State private var modelId = UserSettings.dictationModelId
  @State private var models = DictationChoice.dictation(DictationModel.eligible)
  @State private var rewriters = DictationChoice.rewriters(DictationModel.rewriters)
  @State private var isEngineSupported = DictationModel.isEngineSupported

  var body: some View {
    let selected = models.first { $0.id == modelId }
    Form {
      Section {
        ShortcutSettingRow()
      }

      Section {
        ModelSettingRow(
          models: models, modelId: $modelId, isEngineSupported: isEngineSupported,
          selected: selected)
        if !models.isEmpty { LanguageSettingRow(detectsLanguage: selected?.detectsLanguage ?? false) }
        if selected?.takesVocabulary == true { VocabularySettingRow() }
      }

      #if DEBUG
        if let selected {
          RewriteSettingsSection(model: selected, rewriters: rewriters)
        }
      #endif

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
      rewriters = DictationChoice.rewriters(DictationModel.rewriters)
    }
    .onReceive(NotificationCenter.default.publisher(for: .LBDictationModelDidChange)) { _ in
      modelId = UserSettings.dictationModelId
    }
    // Also after a model's context changes, which reloads the server.
    .onReceive(NotificationCenter.default.publisher(for: .LBServerStateDidChange)) { _ in
      isEngineSupported = DictationModel.isEngineSupported
      models = DictationChoice.dictation(DictationModel.eligible)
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
  var rewrites = false
  /// How long a recording can be. Nil for a model that takes a long one in
  /// pieces.
  var recordingLimit: DictationModel.RecordingLimit?
  /// Whether its page in the menu has a context picker.
  var picksContext = false

  /// Named as the menu names them: with their tags where two share a name.
  @MainActor static func dictation(_ models: [Model]) -> [DictationChoice] {
    let counts = Dictionary(models.map { (ModelIdParser.displayKey($0.id), 1) }, uniquingKeysWith: +)
    return models.map { model in
      DictationChoice(
        id: model.id,
        name: ModelIdParser.plainName(
          model.id, showTags: counts[ModelIdParser.displayKey(model.id), default: 0] > 1),
        detectsLanguage: DictationModel.route(for: model) == .live,
        takesVocabulary: DictationModel.takesVocabulary(model),
        rewrites: DictationModel.rewrites(model),
        recordingLimit: DictationModel.pieceLength(for: model) == nil
          ? DictationModel.recordingLimit(for: model) : nil,
        picksContext: model.kind == .chat
          && UserModelOverrides.overriddenCtxSize(for: model.id) == nil)
    }
  }

  static func rewriters(_ models: [Model]) -> [DictationChoice] {
    models.map { DictationChoice(id: $0.id, name: ModelIdParser.plainName($0.id, showTags: false)) }
  }
}

// MARK: - Shortcut

private struct ShortcutSettingRow: View {
  @State private var shortcut = UserSettings.dictationShortcut
  @State private var caution = DictationController.shared.shortcutCaution

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      SettingRow(
        title: "Shortcut",
        description: "Hold it while you speak, or tap it to start and again to stop. Esc cancels."
      ) {
        HStack(spacing: 6) {
          // Resetting means clearing: no shortcut is the default.
          if shortcut != nil {
            RestoreDefaultButton { shortcut = nil }
          }
          ShortcutRecorder(combo: $shortcut)
        }
      }

      if let caution {
        SettingCaution(text: caution)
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
  let selected: DictationChoice?

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      SettingRow(title: "Model", description: description) {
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

      if !isEngineSupported {
        SettingCaution(
          text: "Dictation needs llama.cpp \(DictationModel.minEngine.tag) or newer.")
      }
    }
  }

  private var description: String {
    if models.isEmpty {
      return "None of the installed models can be used for dictation. Models that can include LFM3 Audio, Gemma 4 E2B and Voxtral Realtime."
    }
    let about = "The model that turns your speech into text. Loads when you start dictating."
    guard let selected else { return about }
    guard let limit = selected.recordingLimit else {
      return about + " A long dictation goes to it in pieces, cut where you pause."
    }
    let duration = Duration.seconds(limit.duration)
      .formatted(.units(allowed: [.minutes, .seconds], width: .wide))
    guard limit.isSetByContext else {
      return about + " Records up to \(duration), the longest it's known to transcribe whole."
    }
    return about + " Records up to \(duration), what fits in its context"
      + (selected.picksContext ? ": a larger one, on its page in the menu, makes room for more." : ".")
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

// MARK: - Rewrite

#if DEBUG
  /// Held back from release builds -- see `UserSettings.dictationRewrites`.
  private struct RewriteSettingsSection: View {
    let model: DictationChoice
    let rewriters: [DictationChoice]
    @State private var rewrites = UserSettings.dictationRewrites
    @State private var rewriteModelId = UserSettings.dictationRewriteModelId
    @State private var preloadsRewriter = UserSettings.dictationPreloadsRewriter

    var body: some View {
      let picked = rewriters.first { $0.id == rewriteModelId }
      Section {
        SettingRow(
          title: "Rewrite",
          description: "Cleans up what you said: drops hesitations, keeps only your corrections. Takes about as long again."
        ) {
          Toggle("Rewrite", isOn: $rewrites)
            .labelsHidden()
            .tint(.orange)
            .onChange(of: rewrites) { _, newValue in
              UserSettings.dictationRewrites = newValue
            }
        }

        if rewrites {
          VStack(alignment: .leading, spacing: 6) {
            SettingRow(
              title: "Rewrite with",
              description: "Another model loads beside the dictation model, if memory allows. Else the one used least recently is unloaded."
            ) {
              Picker("Rewrite with", selection: $rewriteModelId) {
                Text(model.rewrites ? "The dictation model" : "None")
                  .tag(String?.none)
                Divider()
                ForEach(rewriters.filter { $0.id != model.id }) { rewriter in
                  Text(rewriter.name).tag(String?.some(rewriter.id))
                }
                if let rewriteModelId, picked == nil {
                  Text("\(ModelIdParser.plainName(rewriteModelId, showTags: true)) (not installed)")
                    .tag(String?.some(rewriteModelId))
                }
              }
              .labelsHidden()
              .fixedSize()
              .onChange(of: rewriteModelId) { _, newValue in
                UserSettings.dictationRewriteModelId = newValue
              }
            }

            if rewriteModelId == nil, !model.rewrites {
              SettingCaution(text: "This dictation model can't rewrite: pick a model to rewrite with.")
            }
          }

          if let picked, picked.id != model.id {
            SettingRow(
              title: "Load it when you start",
              description: "Saves the wait for it at the end, but holds its memory from the start of each dictation."
            ) {
              Toggle("Load it when you start", isOn: $preloadsRewriter)
                .labelsHidden()
                .onChange(of: preloadsRewriter) { _, newValue in
                  UserSettings.dictationPreloadsRewriter = newValue
                }
            }
          }

          RewriteInstructionsRow()
        }
      }
    }
  }

  /// Its own view, as it changes with every key typed.
  private struct RewriteInstructionsRow: View {
    @State private var prompt = UserSettings.dictationRewritePrompt ?? Rewriter.defaultInstructions

    var body: some View {
      VStack(alignment: .leading, spacing: 6) {
        HStack {
          Text("Instructions")
          Spacer()
          if prompt != Rewriter.defaultInstructions {
            RestoreDefaultButton { prompt = Rewriter.defaultInstructions }
          }
        }
        TextEditor(text: $prompt)
          .font(.system(size: 12))
          .frame(height: 80)
          .accessibilityLabel("Instructions")
          .onChange(of: prompt) { _, newValue in
            let isDefault =
              newValue == Rewriter.defaultInstructions
              || newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            UserSettings.dictationRewritePrompt = isDefault ? nil : newValue
          }

        if prompt != Rewriter.defaultInstructions {
          SettingCaution(text: "With your own instructions, the result isn't checked against what you said.")
        }
      }
    }
  }
#endif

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

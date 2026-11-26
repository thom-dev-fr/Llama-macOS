import SwiftUI

/// The Dictation tab -- speaking instead of typing, in any app.
struct DictationSettingsView: View {
  @State private var shortcut = UserSettings.dictationShortcut
  @State private var shortcutCaution = DictationController.shared.shortcutCaution
  @State private var modelId = UserSettings.dictationModelId
  @State private var language = UserSettings.dictationLanguage
  @State private var vocabulary = UserSettings.dictationVocabulary.joined(separator: ", ")
  @State private var rewrites = UserSettings.dictationRewrites
  @State private var rewritePrompt =
    UserSettings.dictationRewritePrompt ?? Rewriter.defaultInstructions
  @State private var rewriteModelId = UserSettings.dictationRewriteModelId
  @State private var preloadsRewriter = UserSettings.dictationPreloadsRewriter
  @State private var rewriters = DictationModel.rewriters
  @State private var models = DictationModel.eligible
  @State private var isEngineSupported = DictationModel.isEngineSupported
  @State private var canRecord = DictationPermissions.canRecord
  @State private var canInsert = DictationPermissions.canInsert

  private var selectedModel: Model? { models.first { $0.id == modelId } }

  var body: some View {
    Form {
      Section {
        VStack(alignment: .leading, spacing: 6) {
          SettingRow(
            title: "Shortcut",
            description: "Hold it while you speak, or tap it to start and again to stop. Esc cancels."
          ) {
            HStack(spacing: 6) {
              // Resetting means clearing: no shortcut is the default.
              if shortcut != nil {
                RestoreDefaultButton { save(shortcut: nil) }
              }
              ShortcutRecorder(
                combo: Binding(get: { shortcut }, set: { save(shortcut: $0) }))
            }
          }

          if let caution = shortcutCaution {
            SettingCaution(text: caution)
          }
        }
      }

      Section {
        modelRow
        if !models.isEmpty { languageRow }
        if let selectedModel, DictationModel.takesVocabulary(selectedModel) { vocabularyRow }
      }

      #if DEBUG
        if let selectedModel { rewriteSection(for: selectedModel) }
      #endif

      Section {
        permissionRow(
          title: "Microphone",
          description: "Records your voice while you dictate, and only then. Nothing is saved to disk.",
          isGranted: canRecord,
          grant: DictationPermissions.requestMicrophone
        )
        permissionRow(
          title: "Accessibility",
          description: "Pastes the text where you're typing. Without it, the text is copied for you to paste.",
          isGranted: canInsert,
          grant: DictationPermissions.requestAccessibility
        )
      }
    }
    .formStyle(.grouped)
    // Installs and deletes happen while this tab is open (the menu stays
    // usable), and both change what can be picked.
    .onReceive(NotificationCenter.default.publisher(for: .LBModelDownloadedListDidChange)) { _ in
      models = DictationModel.eligible
      rewriters = DictationModel.rewriters
    }
    // Whether the shortcut works is only known once it's registered: right
    // after it's picked, or later, when Quick prompt lets go of it.
    .onReceive(
      NotificationCenter.default.publisher(for: .LBDictationShortcutRegistrationDidChange)
    ) { _ in
      shortcutCaution = DictationController.shared.shortcutCaution
    }
    .onReceive(NotificationCenter.default.publisher(for: .LBDictationModelDidChange)) { _ in
      modelId = UserSettings.dictationModelId
    }
    .onReceive(NotificationCenter.default.publisher(for: .LBServerStateDidChange)) { _ in
      isEngineSupported = DictationModel.isEngineSupported
    }
    // Permissions are granted in System Settings, with this window in the
    // background. Nothing announces the change, so look while it's on screen.
    .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
      canRecord = DictationPermissions.canRecord
      canInsert = DictationPermissions.canInsert
    }
  }

  // MARK: - Model

  @ViewBuilder private var modelRow: some View {
    VStack(alignment: .leading, spacing: 6) {
      SettingRow(title: "Model", description: modelDescription) {
        if models.isEmpty {
          Button("Browse models") {
            NSWorkspace.shared.open(Catalog.browseURL)
          }
        } else {
          Picker("", selection: $modelId) {
            Text("None").tag(String?.none)
            ForEach(models, id: \.id) { model in
              Text(ModelIdParser.plainName(model.id, showTags: needsTags(model.id)))
                .tag(String?.some(model.id))
            }
            // Keeps a pick that isn't installed as an entry of its own: without
            // it the picker would be blank, which reads as unset.
            if let modelId, selectedModel == nil {
              Text("\(ModelIdParser.plainName(modelId, showTags: true)) (not installed)")
                .tag(String?.some(modelId))
            }
          }
          .labelsHidden()
          .fixedSize()
          .onChange(of: modelId) { _, newValue in
            UserSettings.dictationModelId = newValue
          }
        }
      }

      if !isEngineSupported {
        SettingCaution(
          text: "Dictation needs llama.cpp \(DictationModel.minEngine.tag) or newer.")
      }
    }
  }

  private var modelDescription: String {
    if models.isEmpty {
      return "None of the installed models can be used for dictation. Models that can include LFM3 Audio, Gemma 4 E2B and Voxtral Realtime."
    }
    return "The model that turns your speech into text. Loads when you start dictating."
  }

  /// Whether `id` would look identical to another choice without its tags --
  /// the same rule the menu uses.
  private func needsTags(_ id: String) -> Bool {
    let key = ModelIdParser.displayKey(id)
    return models.filter { ModelIdParser.displayKey($0.id) == key }.count > 1
  }

  // MARK: - Language

  /// Whether the model works out the language by itself, whatever is picked.
  private var detectsLanguage: Bool {
    selectedModel.map { DictationModel.route(for: $0) == .live } ?? false
  }

  private var languageRow: some View {
    SettingRow(
      title: "Language",
      description: detectsLanguage
        ? "This model detects the language itself."
        : "Picking one helps with short phrases, where there's little to detect it from."
    ) {
      Picker("", selection: $language) {
        Text("Automatic").tag(String?.none)
        Divider()
        // The Mac's own language first: it's the likeliest pick.
        ForEach(languageChoices, id: \.self) { code in
          Text(Self.name(ofLanguage: code)).tag(String?.some(code))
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

  private var languageChoices: [String] {
    let sorted = DictationModel.languages.sorted {
      Self.name(ofLanguage: $0) < Self.name(ofLanguage: $1)
    }
    guard
      let own = Locale.preferredLanguages.first
        .flatMap({ Locale(identifier: $0).language.languageCode?.identifier }),
      sorted.contains(own)
    else { return sorted }
    return [own] + sorted.filter { $0 != own }
  }

  /// In English, like the rest of the app.
  private static func name(ofLanguage code: String) -> String {
    DictationModel.name(ofLanguage: code) ?? code
  }

  // MARK: - Vocabulary

  /// Shown only for a model that takes one, unlike the language: that one can
  /// look ignored, while nobody misses a setting they never filled in.
  private var vocabularyRow: some View {
    VStack(alignment: .leading, spacing: 6) {
      SettingRow(
        title: "Vocabulary",
        description: "Names and terms to spell right, separated by commas."
      ) { EmptyView() }

      TextField("", text: $vocabulary, prompt: Text("Hugging Face, Qwen3"), axis: .vertical)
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

  // MARK: - Rewrite

  #if DEBUG
    /// Held back from release builds -- see `UserSettings.dictationRewrites`.
    private func rewriteSection(for model: Model) -> some View {
      Section {
        SettingRow(
          title: "Rewrite",
          description: "Cleans up what you said: drops hesitations, keeps only your corrections. Takes about as long again."
        ) {
          Toggle("", isOn: $rewrites)
            .labelsHidden()
            .tint(.orange)
            .onChange(of: rewrites) { _, newValue in
              UserSettings.dictationRewrites = newValue
            }
        }

        if rewrites {
          rewriteModelRow(for: model)

          VStack(alignment: .leading, spacing: 6) {
            HStack {
              Text("Instructions")
              Spacer()
              if rewritePrompt != Rewriter.defaultInstructions {
                RestoreDefaultButton { rewritePrompt = Rewriter.defaultInstructions }
              }
            }
            TextEditor(text: $rewritePrompt)
              .font(.system(size: 12))
              .frame(height: 80)
              .onChange(of: rewritePrompt) { _, newValue in
                let isDefault =
                  newValue == Rewriter.defaultInstructions
                  || newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                UserSettings.dictationRewritePrompt = isDefault ? nil : newValue
              }

            if rewritePrompt != Rewriter.defaultInstructions {
              SettingCaution(text: "With your own instructions, the result isn't checked against what you said.")
            }
          }
        }
      }
    }
  #endif

  #if DEBUG
    /// Which model rewrites: the dictation model itself when it can, or any
    /// chat model that follows instructions about text.
    @ViewBuilder private func rewriteModelRow(for model: Model) -> some View {
      let picked = rewriters.first { $0.id == rewriteModelId }
      VStack(alignment: .leading, spacing: 6) {
        SettingRow(
          title: "Rewrite with",
          description: "Another model loads beside the dictation model, if memory allows. Else the one used least recently is unloaded."
        ) {
          Picker("", selection: $rewriteModelId) {
            Text(DictationModel.rewrites(model) ? "The dictation model" : "None")
              .tag(String?.none)
            Divider()
            ForEach(rewriters.filter { $0.id != model.id }, id: \.id) { rewriter in
              Text(ModelIdParser.plainName(rewriter.id, showTags: false))
                .tag(String?.some(rewriter.id))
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

        if rewriteModelId == nil, !DictationModel.rewrites(model) {
          SettingCaution(text: "This dictation model can't rewrite: pick a model to rewrite with.")
        }
      }

      if let picked, picked.id != model.id {
        SettingRow(
          title: "Load it when you start",
          description: "Saves the wait for it at the end, but holds its memory from the start of each dictation."
        ) {
          Toggle("", isOn: $preloadsRewriter)
            .labelsHidden()
            .onChange(of: preloadsRewriter) { _, newValue in
              UserSettings.dictationPreloadsRewriter = newValue
            }
        }
      }
    }
  #endif

  // MARK: - Shortcut

  private func save(shortcut newValue: GlobalHotkey.Combo?) {
    // The setter makes the controller re-register the hotkey immediately.
    UserSettings.dictationShortcut = newValue
    shortcut = newValue
  }

  // MARK: - Permissions

  private func permissionRow(
    title: String, description: String, isGranted: Bool, grant: @escaping () -> Void
  ) -> some View {
    SettingRow(title: title, description: description) {
      if isGranted {
        Label("Allowed", systemImage: "checkmark.circle.fill")
          .foregroundStyle(.secondary)
      } else {
        Button("Allow…", action: grant)
      }
    }
  }
}

import SwiftUI

/// The Transformations tab -- the instructions offered on text selected in any
/// app, in the order the picker lists them, and the ways to reach them.
struct TransformationsSettingsView: View {
  var refresh: SettingsRefresh
  @State private var models = GlobalInputController.chatModels
  /// The Transformation being edited, or a new one being added.
  @State private var editing: Transformation?
  @State private var isAdding = false

  var body: some View {
    let _ = refresh.tick
    let transformations = Transformation.all
    Form {
      Section {
        Text(
          "Select text in any app, then right-click and choose Services > Transform with Llama\u{2026}, or press the shortcut. The result shows under the text: Apply replaces the text with it. Text goes in and out without its formatting."
        )
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)

        SettingRow(
          title: "Shortcut",
          description: "Opens the Transformations on the text selected in the app in front."
        ) {
          HStack(spacing: 6) {
            if UserSettings.transformationShortcut != nil {
              RestoreDefaultButton {
                UserSettings.transformationShortcut = nil
                refresh.bump()
              }
            }
            ShortcutRecorder(
              combo: Binding(
                get: { UserSettings.transformationShortcut },
                set: {
                  UserSettings.transformationShortcut = $0
                  refresh.bump()
                }))
          }
        }

        SettingRow(
          title: "Accessibility",
          description: AccessibilityPermission.isGranted
            ? "Allowed: Llama can read the selected text and replace it."
            : "Needed to read the selected text with the shortcut, and to replace it."
        ) {
          if !AccessibilityPermission.isGranted {
            Button("Allow\u{2026}") { AccessibilityPermission.request() }
          }
        }
      }

      Section {
        if transformations.isEmpty {
          Text(
            models.isEmpty ? "Install a chat model to add Transformations." : "No Transformations."
          )
          .foregroundStyle(.secondary)
        }
        List {
          ForEach(transformations) { transformation in
            row(transformation)
          }
          .onMove { from, to in
            var reordered = transformations
            reordered.move(fromOffsets: from, toOffset: to)
            save(reordered)
          }
        }
        .frame(height: CGFloat(max(transformations.count, 1)) * 30)
        .scrollDisabled(true)
      } header: {
        Text("Transformations")
      } footer: {
        HStack(alignment: .firstTextBaseline) {
          Text("Drag to reorder: the first nine are numbered in the picker.")
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
          Spacer()
          Button("Add Transformation\u{2026}") {
            isAdding = true
            editing = Transformation(
              name: "", prompt: TransformationPrompt.defaultPrompt(),
              modelId: UserSettings.lastTransformationModelId.flatMap { id in
                models.contains { $0.id == id } ? id : nil
              } ?? GlobalInputController.preferredChatModelId() ?? "")
          }
          .controlSize(.small)
          .disabled(models.isEmpty)
        }
      }
    }
    .formStyle(.grouped)
    .onReceive(NotificationCenter.default.publisher(for: .LBModelDownloadedListDidChange)) { _ in
      models = GlobalInputController.chatModels
    }
    // The permission is granted in System Settings, while this window waits.
    .onReceive(
      NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
    ) { _ in refresh.bump() }
    .sheet(item: $editing) { transformation in
      TransformationEditor(
        transformation: transformation, isNew: isAdding, models: models,
        onSave: { edited in
          var all = Transformation.all
          if let index = all.firstIndex(where: { $0.id == edited.id }) {
            all[index] = edited
          } else {
            all.append(edited)
          }
          save(all)
        },
        onDelete: { deleted in save(Transformation.all.filter { $0.id != deleted.id }) })
    }
  }

  private func row(_ transformation: Transformation) -> some View {
    let isInstalled = models.contains { $0.id == transformation.modelId }
    return HStack {
      Text(transformation.name)
      Spacer()
      Text(
        isInstalled
          ? ModelIdParser.plainName(transformation.modelId, showTags: false)
          : "Missing model"
      )
      .font(.system(size: 11))
      .foregroundStyle(isInstalled ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
      .lineLimit(1)
      Button("Edit\u{2026}") {
        isAdding = false
        editing = transformation
      }
      .controlSize(.small)
    }
    .frame(height: 22)
  }

  private func save(_ transformations: [Transformation]) {
    Transformation.all = transformations
    refresh.bump()
  }
}

/// Sheet for adding or editing a Transformation.
private struct TransformationEditor: View {
  let isNew: Bool
  let models: [Model]
  let onSave: (Transformation) -> Void
  let onDelete: (Transformation) -> Void

  @Environment(\.dismiss) private var dismiss
  @State private var transformation: Transformation
  /// Where the cursor is in the Prompt: a Variable goes there.
  @State private var selection: SwiftUI.TextSelection?
  @FocusState private var isEditingPrompt: Bool
  @State private var isConfirmingRestore = false

  init(
    transformation: Transformation, isNew: Bool, models: [Model],
    onSave: @escaping (Transformation) -> Void, onDelete: @escaping (Transformation) -> Void
  ) {
    self.isNew = isNew
    self.models = models
    self.onSave = onSave
    self.onDelete = onDelete
    _transformation = State(initialValue: transformation)
  }

  private var canSave: Bool {
    !transformation.name.trimmingCharacters(in: .whitespaces).isEmpty
      && !transformation.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && !transformation.modelId.isEmpty
  }

  var body: some View {
    let unknownVariables = TransformationPrompt.unknownVariables(in: transformation.prompt)
    SettingsSheet(
      title: isNew ? "Add Transformation" : "Edit Transformation",
      subtitle: "The model follows the Prompt, and writes what replaces the selected text.",
      width: 560
    ) {
      Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 10) {
        GridRow {
          Text("Name")
            .gridColumnAlignment(.trailing)
          TextField("", text: $transformation.name, prompt: Text("Make Shorter"))
            .textFieldStyle(.roundedBorder)
        }
        GridRow {
          Text("Model")
          ModelPicker(models: models, selection: $transformation.modelId)
        }
        GridRow(alignment: .top) {
          Text("Prompt")
          TextEditor(text: $transformation.prompt, selection: $selection)
            .font(.system(size: 12))
            .focused($isEditingPrompt)
            .frame(height: 240)
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.quaternary))
        }
        GridRow {
          Color.clear.frame(width: 1, height: 1)
          VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
              Text("Insert:")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
              ForEach(TransformationPrompt.Variable.allCases, id: \.self) { variable in
                Button(variable.title) { insert(variable.token) }
                  .controlSize(.small)
                  .help("Inserts \(variable.token) at the cursor.")
              }
              Spacer()
              Button("Restore Default Prompt\u{2026}") { isConfirmingRestore = true }
                .controlSize(.small)
                .disabled(transformation.prompt == TransformationPrompt.defaultPrompt())
            }
            if !unknownVariables.isEmpty {
              Text(
                "Unknown \(unknownVariables.count == 1 ? "variable" : "variables"): \(unknownVariables.map { "{{\($0)}}" }.joined(separator: ", ")). It's sent as it's written."
              )
              .font(.system(size: 11))
              .foregroundStyle(.orange)
              .fixedSize(horizontal: false, vertical: true)
            }
            Text(
              "\(TransformationPrompt.Variable.language.token) is the language of the selected text. The selected text isn't part of the Prompt: the model gets it on its own, between <text> and </text>."
            )
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
          }
        }
      }
      .onAppear {
        guard isNew else { return }
        isEditingPrompt = true
        placeCursorInInstructions()
      }
      .alert("Restore the default Prompt?", isPresented: $isConfirmingRestore) {
        Button("Cancel", role: .cancel) {}
        Button("Restore", role: .destructive) {
          transformation.prompt = TransformationPrompt.defaultPrompt()
          isEditingPrompt = true
          placeCursorInInstructions()
        }
      } message: {
        Text("The Prompt is replaced by the default one, with no instructions.")
      }
    } footer: {
      if !isNew {
        Button("Delete", role: .destructive) {
          onDelete(transformation)
          dismiss()
        }
      }
      Spacer()
      Button("Cancel") { dismiss() }
        .keyboardShortcut(.cancelAction)
      Button(isNew ? "Add" : "Save") {
        transformation.name = transformation.name.trimmingCharacters(in: .whitespaces)
        onSave(transformation)
        dismiss()
      }
      .keyboardShortcut(.defaultAction)
      .disabled(!canSave)
    }
  }

  /// Puts `token` at the cursor, in place of what's selected, then the cursor
  /// after it; at the end of the Prompt when it has no cursor.
  private func insert(_ token: String) {
    var prompt = transformation.prompt
    let whole = prompt.startIndex..<prompt.endIndex
    var range = prompt.endIndex..<prompt.endIndex
    switch selection?.indices {
    case .selection(let selected): range = selected.clamped(to: whole)
    case .multiSelection(let selected): range = selected.ranges.first?.clamped(to: whole) ?? range
    default: break
    }
    let offset = prompt.distance(from: prompt.startIndex, to: range.lowerBound)
    prompt.replaceSubrange(range, with: token)
    transformation.prompt = prompt
    selection = SwiftUI.TextSelection(
      insertionPoint: prompt.index(prompt.startIndex, offsetBy: offset + token.count))
    isEditingPrompt = true
  }

  /// The cursor on the line the instructions go on, in the default Prompt.
  private func placeCursorInInstructions() {
    guard let heading = transformation.prompt.range(of: TransformationPrompt.instructionsHeading)
    else { return }
    selection = SwiftUI.TextSelection(insertionPoint: heading.upperBound)
  }
}

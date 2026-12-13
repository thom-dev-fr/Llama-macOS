import Foundation

/// One use of the picker: the selection it was opened on, what the user picks
/// to run on it, and what the model writes. The panel's view draws it; the
/// controller drives it.
@Observable
@MainActor
final class TransformationSession {
  enum Phase: Equatable {
    case picking
    /// Opened with nothing selected.
    case noSelection
    /// Opened by the shortcut, which can't read the selection without it.
    case needsAccessibility
    /// No chat model is installed to run anything with.
    case noModels
    case running
    case done
    case failed(String)
  }

  /// What's run on the selection: a Transformation, or an instruction typed
  /// in the picker.
  struct Run: Equatable {
    let name: String
    let prompt: String
    let modelId: String
  }

  enum Choice: Equatable {
    case transformation(Transformation)
    case instruction(String)
  }

  let selection: TextSelection?
  var phase: Phase
  var query = "" {
    // Only when it changes: the search field sets it again, unchanged, as
    // Return is pressed -- before the highlighted row is chosen.
    didSet { if query != oldValue { highlight = 0 } }
  }
  var highlight = 0
  let transformations: [Transformation]
  /// Installed chat models: a Transformation whose model isn't one of them
  /// can't run until the user picks another.
  let installedModelIds: Set<String>
  /// The model an instruction typed in the picker runs with.
  let instructionModelId: String?
  private(set) var run: Run?
  var output = ""
  /// Whether the selection the result is for isn't selected any more, so
  /// pasting would land somewhere else.
  var selectionChanged = false
  /// Whether Apply was asked for without the permission to paste.
  var needsAccessibilityToApply = false
  /// Why the last Apply pasted nothing, the result kept for another try.
  var applyFailure: String?

  init(
    selection: TextSelection?, phase: Phase, transformations: [Transformation],
    installedModelIds: Set<String>, instructionModelId: String?
  ) {
    self.selection = selection
    self.phase = phase
    self.transformations = transformations
    self.installedModelIds = installedModelIds
    self.instructionModelId = instructionModelId
  }

  /// The rows the picker lists: the Transformations whose name matches what's
  /// typed, then what's typed as an instruction of its own.
  var choices: [Choice] {
    let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !query.isEmpty else { return transformations.map(Choice.transformation) }
    let matches = transformations.filter { $0.name.localizedStandardContains(query) }
    let instruction = instructionModelId == nil ? [] : [Choice.instruction(query)]
    return matches.map(Choice.transformation) + instruction
  }

  func canRun(_ choice: Choice) -> Bool {
    switch choice {
    case .transformation(let transformation):
      installedModelIds.contains(transformation.modelId)
    case .instruction:
      instructionModelId != nil
    }
  }

  /// What running `choice` runs, or `nil` when it can't run.
  func run(for choice: Choice) -> Run? {
    guard canRun(choice) else { return nil }
    switch choice {
    case .transformation(let transformation):
      return Run(
        name: transformation.name, prompt: transformation.prompt, modelId: transformation.modelId)
    case .instruction(let instruction):
      guard let modelId = instructionModelId else { return nil }
      return Run(
        name: instruction, prompt: TransformationPrompt.defaultPrompt(instructions: instruction),
        modelId: modelId)
    }
  }

  /// A digit typed in the empty search field picks the row it numbers.
  /// Returns that row, or `nil` when `newQuery` isn't one digit from 1 to 9
  /// typed in an empty field.
  func numberedChoice(typing newQuery: String, after oldQuery: String) -> Choice? {
    guard oldQuery.isEmpty, newQuery.count == 1, let number = Int(newQuery), number >= 1
    else { return nil }
    let choices = transformations.map(Choice.transformation)
    return choices.indices.contains(number - 1) ? choices[number - 1] : nil
  }

  func start(_ run: Run) {
    self.run = run
    output = ""
    selectionChanged = false
    needsAccessibilityToApply = false
    applyFailure = nil
    phase = .running
  }

  /// The text to put in place of the selection.
  var result: String {
    TransformationPrompt.result(output, replacing: selection?.text ?? "")
  }
}

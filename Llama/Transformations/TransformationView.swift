import SwiftUI

/// The panel's content: the picker, then the result as the model writes it.
struct TransformationView: View {
  struct Actions {
    let choose: (TransformationSession.Choice) -> Void
    let apply: () -> Void
    let copy: () -> Void
    let retry: () -> Void
    let back: () -> Void
    let close: () -> Void
    let allowAccessibility: () -> Void
  }

  @Bindable var session: TransformationSession
  let hostWindow: NSWindow
  let actions: Actions
  let onHeightChange: (CGFloat) -> Void

  @FocusState private var searchFocused: Bool

  private static let rowHeight: CGFloat = 30
  private static let maxRows = 8

  var body: some View {
    content
      .padding(10)
      .frame(width: 440, alignment: .topLeading)
      .fixedSize(horizontal: false, vertical: true)
      .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
      .onGeometryChange(for: CGFloat.self) {
        $0.size.height
      } action: {
        onHeightChange($0)
      }
      .frame(maxHeight: .infinity, alignment: .top)
  }

  @ViewBuilder private var content: some View {
    switch session.phase {
    case .picking: picker
    case .noSelection: message("No text is selected.")
    case .needsAccessibility: accessibilityRequest
    case .noModels: message("Install a chat model to transform text with it.")
    case .running, .done: result
    case .failed(let error): failure(error)
    }
  }

  // MARK: - Picker

  private var picker: some View {
    VStack(alignment: .leading, spacing: 8) {
      if let text = session.selection?.text {
        Text(TransformationPrompt.core(of: text))
          .font(.system(size: 11))
          .foregroundStyle(.secondary)
          .lineLimit(2)
          .truncationMode(.tail)
          .padding(.horizontal, 6)
      }
      TextField("Search, or type an instruction\u{2026}", text: $session.query)
        .textFieldStyle(.plain)
        .font(.system(size: 15))
        .padding(.horizontal, 6)
        .focused($searchFocused)
        .onSubmit(chooseHighlighted)
        .onChange(of: session.query) { old, new in
          if let choice = session.numberedChoice(typing: new, after: old) {
            session.query = ""
            actions.choose(choice)
          }
        }
      Divider()
      choiceList
    }
    .onKeyPress(.upArrow) { moveHighlight(-1) }
    .onKeyPress(.downArrow) { moveHighlight(1) }
    .onAppear { DispatchQueue.main.async { focusSearchIfKey() } }
    .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) {
      if ($0.object as? NSWindow) === hostWindow { focusSearchIfKey() }
    }
  }

  private var choiceList: some View {
    let choices = session.choices
    return ScrollViewReader { proxy in
      ScrollView {
        VStack(spacing: 1) {
          ForEach(Array(choices.enumerated()), id: \.offset) { index, choice in
            row(choice, index: index)
              .id(index)
          }
          if choices.isEmpty {
            Text(
              session.transformations.isEmpty
                ? "No Transformations yet: add some in Settings, or type an instruction."
                : "Nothing matches."
            )
            .font(.system(size: 12))
            .foregroundStyle(.tertiary)
            .frame(maxWidth: .infinity, minHeight: Self.rowHeight)
          }
        }
      }
      .frame(height: listHeight(choices.count))
      .onChange(of: session.highlight) { proxy.scrollTo(session.highlight, anchor: nil) }
    }
  }

  private func row(_ choice: TransformationSession.Choice, index: Int) -> some View {
    let canRun = session.canRun(choice)
    return HStack(spacing: 8) {
      switch choice {
      case .transformation(let transformation):
        let number = session.query.isEmpty && index < 9 ? "\(index + 1)" : ""
        Text(number)
          .font(.system(size: 11, design: .monospaced))
          .foregroundStyle(.tertiary)
          .frame(width: 12)
        Text(transformation.name)
          .lineLimit(1)
        Spacer()
        Text(canRun ? Self.modelName(transformation.modelId) : "Missing model")
          .font(.system(size: 11))
          .foregroundStyle(canRun ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.orange))
          .lineLimit(1)
      case .instruction(let instruction):
        Image(systemName: "return")
          .font(.system(size: 10))
          .foregroundStyle(.tertiary)
          .frame(width: 12)
        Text("\u{201C}\(instruction)\u{201D}")
          .lineLimit(1)
        Spacer()
        if let modelId = session.instructionModelId {
          Text(Self.modelName(modelId))
            .font(.system(size: 11))
            .foregroundStyle(.tertiary)
            .lineLimit(1)
        }
      }
    }
    .font(.system(size: 13))
    .opacity(canRun ? 1 : 0.5)
    .padding(.horizontal, 6)
    .frame(height: Self.rowHeight)
    .background(
      RoundedRectangle(cornerRadius: 6)
        .fill(
          index == session.highlight ? AnyShapeStyle(.tint.opacity(0.16)) : AnyShapeStyle(.clear))
    )
    .contentShape(Rectangle())
    .onTapGesture { actions.choose(choice) }
  }

  private func listHeight(_ count: Int) -> CGFloat {
    let rows = max(1, min(count, Self.maxRows))
    return CGFloat(rows) * Self.rowHeight + CGFloat(rows - 1)
  }

  private func moveHighlight(_ delta: Int) -> KeyPress.Result {
    let count = session.choices.count
    guard count > 0 else { return .handled }
    session.highlight = (session.highlight + delta + count) % count
    return .handled
  }

  private func chooseHighlighted() {
    let choices = session.choices
    guard choices.indices.contains(session.highlight) else { return }
    actions.choose(choices[session.highlight])
  }

  /// Focus only takes once the panel is key (see `CaptureView`).
  private func focusSearchIfKey() {
    guard session.phase == .picking, hostWindow.isKeyWindow else { return }
    searchFocused = true
  }

  // MARK: - Result

  private var result: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 6) {
        Text(session.run?.name ?? "")
          .font(.system(size: 12, weight: .semibold))
          .lineLimit(1)
        if let modelId = session.run?.modelId {
          Text(Self.modelName(modelId))
            .font(.system(size: 11))
            .foregroundStyle(.tertiary)
            .lineLimit(1)
        }
        Spacer()
        if session.phase == .running {
          ProgressView().controlSize(.small)
        }
      }
      .padding(.horizontal, 4)

      ScrollView {
        Text(session.output.isEmpty ? "Waiting for the model\u{2026}" : session.output)
          .font(.system(size: 13))
          .foregroundStyle(session.output.isEmpty ? .secondary : .primary)
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(8)
      }
      .frame(maxHeight: 280)
      .fixedSize(horizontal: false, vertical: true)
      .background(RoundedRectangle(cornerRadius: 8).fill(.background.opacity(0.5)))

      resultButtons
    }
  }

  @ViewBuilder private var resultButtons: some View {
    HStack(spacing: 8) {
      Button("Back", action: actions.back)
        .keyboardShortcut(.delete, modifiers: [])
        .help("Pick another Transformation (⌫)")
      if session.phase == .done {
        Button("Retry", action: actions.retry)
          .keyboardShortcut("r", modifiers: .command)
      }
      Spacer()
      if session.phase == .done {
        if let note = applyNote {
          Text(note)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .lineLimit(2)
        }
        Button("Copy", action: actions.copy)
          .keyboardShortcut("c", modifiers: .command)
        Button("Apply", action: actions.apply)
          .keyboardShortcut(.defaultAction)
          .disabled(session.selectionChanged)
      } else {
        Button("Cancel", action: actions.close)
      }
    }
    .controlSize(.regular)
  }

  private var applyNote: String? {
    if session.needsAccessibilityToApply {
      return "Allow Llama in Accessibility to replace the text."
    }
    if session.selectionChanged { return "The selection changed." }
    return session.applyFailure
  }

  private func failure(_ error: String) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      Label(error, systemImage: "exclamationmark.triangle.fill")
        .font(.system(size: 13))
        .symbolRenderingMode(.multicolor)
        .padding(.horizontal, 4)
      HStack {
        Button("Back", action: actions.back)
          .keyboardShortcut(.delete, modifiers: [])
        Spacer()
        Button("Retry", action: actions.retry)
          .keyboardShortcut(.defaultAction)
      }
    }
  }

  // MARK: - Messages

  private func message(_ text: String) -> some View {
    Text(text)
      .font(.system(size: 13))
      .foregroundStyle(.secondary)
      .padding(6)
  }

  private var accessibilityRequest: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("To read the text selected in other apps, Llama needs Accessibility.")
        .font(.system(size: 13))
        .padding(.horizontal, 4)
      HStack {
        Spacer()
        Button("Cancel", action: actions.close)
        Button("Allow\u{2026}") {
          actions.allowAccessibility()
          actions.close()
        }
        .keyboardShortcut(.defaultAction)
      }
    }
  }

  private static func modelName(_ id: String) -> String {
    let parsed = ModelIdParser.parse(id)
    return [parsed.qualifiedName, parsed.params].compactMap { $0 }.joined(separator: " ")
  }
}

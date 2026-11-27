import AVFoundation
import AppKit
import Carbon.HIToolbox
import os.log

/// Owns dictation: the system-wide hotkey, the recording, and what becomes of
/// the text.
///
/// One shortcut covers both ways of dictating. Held down, it records until
/// it's released; tapped, it records until it's tapped again. Escape drops the
/// recording at any point before the text arrives.
@MainActor
final class DictationController {
  static let shared = DictationController(
    server: .managed, recorder: AudioRecorder(),
    pickModel: { DictationModel.isEngineSupported ? DictationModel.selected : nil },
    inserter: .shared)

  enum State {
    case idle
    /// With the model picked when it began: the pick can change meanwhile.
    case recording(Model, handsFree: Bool)
    /// The recording is over and its text is on the way.
    case transcribing(Model)
    /// The text couldn't be had, or there seemed to be none. The recording is
    /// kept for a retry.
    case failed(Recording, Model)
  }

  /// A press shorter than this is a tap, which leaves the recording running.
  /// Timed between the key's own events.
  private static let tapLimit: TimeInterval = 0.3
  /// How long to go on recording past the end: the user lets go on their last
  /// syllable, and audio arrives in buffers (see `AudioRecorder.stop`).
  private static let tail: Duration = .milliseconds(200)
  /// The longest recording. What a model can take depends on its context --
  /// 4k tokens by default, about two and a half minutes for the hungriest --
  /// and the wait for the text grows with it.
  static let maxDuration: TimeInterval = 120
  private static let countdown: TimeInterval = 10
  /// The shortest speech a model that writes once it's done is trusted with as
  /// it's recorded. The silence around it can't be cut then, and Gemma writes
  /// "1.7" for a lone word in a lot of it; LFM3 makes up text over silence.
  /// Cut to size it's understood, and as fast.
  private static let minStreamed: TimeInterval = 3
  /// How long the microphone may take to open before the HUD says it's waiting.
  private static let slowMicrophone: TimeInterval = 0.4

  private let logger = Logger(subsystem: Logging.subsystem, category: "Dictation")
  let hud = DictationHUD()
  private let recorder: AudioRecorder
  /// Where the audio goes, only once it's up.
  private let server: DictationServer
  /// The model a new dictation is to use, nil when there's none to.
  private let pickModel: () -> Model?
  /// Puts the text where the user is typing.
  private let inserter: TextInserter
  private(set) var state = State.idle

  private var hotkey: GlobalHotkey?
  /// Live only during a dictation, so Escape belongs to the app in front the
  /// rest of the time.
  private var escapeHotkeys: [GlobalHotkey] = []
  private var modelStatusObserver: NSObjectProtocol?

  /// When the shortcut last went down, in seconds since boot.
  private var pressedAt: TimeInterval = 0
  private var startedAt = Date.distantPast
  private var limitTimer: Timer?
  private var transcription: Task<Void, Never>?
  /// The recording being transcribed. Kept for a retry until its text is
  /// there, then let go: it's what a dictation holds the most of -- 2 million
  /// samples for the longest -- and a Rewrite can take seconds more.
  private var pending: Recording?
  /// What hears a recording in progress, with a model that can.
  private var session: RealtimeTranscriber?
  /// Waits for the user to allow pasting, in System Settings.
  private var accessWait: Task<Void, Never>?

  /// The text of the last dictation, for when it was pasted where nothing takes
  /// text -- which can't be told from here. In memory only, until the next one.
  private(set) var lastText: String? {
    didSet { NotificationCenter.default.post(name: .LBLastDictationDidChange, object: self) }
  }

  init(
    server: DictationServer, recorder: AudioRecorder, pickModel: @escaping () -> Model?,
    inserter: TextInserter
  ) {
    self.server = server
    self.recorder = recorder
    self.pickModel = pickModel
    self.inserter = inserter
    recorder.onChunk = { [weak self] in self?.didRecord($0) }
    recorder.onFailure = { [weak self] in self?.recordingDidFail($0) }
  }

  func start() {
    registerHotkey()
    modelStatusObserver = NotificationCenter.default.addObserver(
      forName: .LBServerStateDidChange, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.updateStep() }
    }
  }

  /// (Re)register the hotkey from the current setting, as
  /// `GlobalInputController.registerHotkey` does.
  func registerHotkey() {
    hotkey = nil
    defer {
      NotificationCenter.default.post(name: .LBDictationShortcutRegistrationDidChange, object: self)
    }
    guard let combo = UserSettings.dictationShortcut else { return }
    // Straight calls rather than a hop through a Task: Carbon delivers these on
    // the main thread, and a press and its release must be handled in order.
    hotkey = GlobalHotkey(
      combo: combo,
      onRelease: { [weak self] time in
        MainActor.assumeIsolated { self?.shortcutReleased(at: time) }
      },
      handler: { [weak self] time in
        MainActor.assumeIsolated { self?.shortcutPressed(at: time) }
      }
    )
    if hotkey == nil {
      logger.error(
        "Failed to register dictation hotkey (\(combo.displayString, privacy: .public)) -- may be in use"
      )
    }
  }

  /// Registers the hotkey again if it couldn't be had, once the quick prompt
  /// has let go of the combo this one was after.
  func registerHotkeyIfMissing() {
    guard hotkey == nil else { return }
    registerHotkey()
  }

  /// Whether the shortcut works. It doesn't when something else has it.
  var isShortcutRegistered: Bool { hotkey != nil }

  /// Why the shortcut doesn't work, if it doesn't, as Settings and the menu
  /// say it. A combo can only be registered once, so the second to ask for it
  /// is silently without one.
  var shortcutCaution: String? {
    guard let shortcut = UserSettings.dictationShortcut else { return nil }
    if shortcut == UserSettings.globalInputShortcut {
      return "Quick prompt uses this shortcut too, so only one of them works."
    }
    return isShortcutRegistered ? nil : "Something else uses this shortcut, so it doesn't work."
  }

  // MARK: - Shortcut

  /// `time` is when the key went down. Starting to record blocks the main
  /// thread -- for 0.4 s the first time after launch -- so a release can be
  /// handled late: only the key's own times tell how long it was held.
  func shortcutPressed(at time: TimeInterval) {
    pressedAt = time
    switch state {
    case .idle, .failed: begin()
    case .recording(let model, _): finish(with: model)
    case .transcribing: break
    }
  }

  func shortcutReleased(at time: TimeInterval) {
    guard case .recording(let model, handsFree: false) = state else { return }
    if time - pressedAt < Self.tapLimit {
      state = .recording(model, handsFree: true)
      hud.model.isHandsFree = true
    } else {
      finish(with: model)
    }
  }

  // MARK: - Recording

  private func begin() {
    // Starting over drops a recording kept for a retry.
    state = .idle
    hideHUD()

    guard let model = pickModel() else {
      if !DictationModel.isEngineSupported {
        hud.show(Self.engineMessage, for: .seconds(8))
      } else {
        // Nothing is picked by default: the right model depends on languages
        // and memory, and silently loading one would be a surprise.
        SettingsWindowController.shared.showSettings(tab: .dictation)
      }
      return
    }
    switch recorder.permission {
    case .authorized:
      break
    case .notDetermined:
      offerMicrophone()
      return
    default:
      reportMicrophoneOff()
      return
    }

    do {
      try recorder.start()
    } catch {
      logger.error("Could not record: \(error.localizedDescription, privacy: .public)")
      hud.show(
        .init(
          title: error.localizedDescription,
          // Any other error comes from the system, which doesn't say what to do.
          help: error is AudioRecorder.RecorderError
            ? "Connect one, then use the shortcut again." : nil),
        for: .seconds(4))
      return
    }
    state = .recording(model, handsFree: false)
    startedAt = Date()
    registerEscape()
    hud.showListening(isCancelable: canCancel, modelName: Self.name(of: model))
    let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.checkLimit() }
    }
    // Also while the app's menu is open, as recording goes on.
    RunLoop.main.add(timer, forMode: .common)
    limitTimer = timer

    // Recording doesn't wait for the model: it loads while the user speaks.
    // So does the one that rewrites, if the user wants it: the router keeps it
    // beside it while memory allows, and else unloads the least recently used
    // to fit. Without it, it loads once the Transcription is there.
    server.prepare(model.id)
    if UserSettings.dictationRewrites, UserSettings.dictationPreloadsRewriter,
      let rewriter = DictationModel.rewriter(for: model), rewriter.id != model.id
    {
      server.prepare(rewriter.id)
    }
    switch DictationModel.route(for: model) {
    case .live:
      session = startSession(with: model, request: .live)
    case .prompted where DictationModel.hearsWhileRecording(model):
      session = startSession(
        with: model,
        request: .prompted(
          instruction: Transcriber.instruction(
            language: UserSettings.dictationLanguage,
            vocabulary: UserSettings.dictationVocabulary)))
    case .batch where DictationModel.hearsWhileRecording(model):
      session = startSession(
        with: model, request: .transcription(language: UserSettings.dictationLanguage))
    case .prompted, .batch, nil:
      break
    }
  }

  private func startSession(
    with model: Model, request: RealtimeTranscriber.Request
  ) -> RealtimeTranscriber {
    let session = RealtimeTranscriber(
      modelId: model.id, request: request, server: server
    ) { [weak self] text in
      self?.hud.model.liveText = text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    session.connect()
    return session
  }

  private func didRecord(_ samples: [Int16]) {
    // Not only while recording: the tail is part of the dictation too.
    session?.append(samples)
    guard case .recording = state, recorder.isLive else { return }
    if !hud.model.isMicrophoneLive {
      hud.model.isMicrophoneLive = true
      // The limit is on what's recorded, not on the wait for it.
      startedAt = Date()
    }
    hud.model.append(level: Recording.meterLevel(samples[...]))
  }

  private func checkLimit() {
    guard case .recording(let model, _) = state else { return }
    let elapsed = Date().timeIntervalSince(startedAt)
    if recorder.isLive {
      hud.model.duration = elapsed
    } else if elapsed > Self.slowMicrophone {
      hud.model.inputName = recorder.inputName
      hud.model.isMicrophoneSlow = true
    }
    let left = Self.maxDuration - elapsed
    if left <= 0 {
      finish(with: model)
    } else if left <= Self.countdown {
      hud.model.secondsLeft = Int(left.rounded(.up))
    }
  }

  private func recordingDidFail(_ error: Error) {
    guard case .recording(let model, _) = state else { return }
    endRecording()
    session?.cancel()
    session = nil
    fail("The microphone was disconnected", recording: recorder.stop(), model: model)
  }

  /// Ends the recording and turns it into text.
  private func finish(with model: Model) {
    endRecording()
    state = .transcribing(model)
    hud.model.step = hud.model.liveText.isEmpty ? Self.loadingStep(for: model) : .finishing
    hud.showTranscribing()
    transcription = Task { [weak self] in
      try? await Task.sleep(for: Self.tail)
      guard let self, !Task.isCancelled else { return }
      self.pending = self.recorder.stop()
      await self.transcribe(with: model)
    }
  }

  private func endRecording() {
    limitTimer?.invalidate()
    limitTimer = nil
  }

  /// Drops the dictation, whatever stage it's at.
  func cancel() {
    endRecording()
    transcription?.cancel()
    transcription = nil
    pending = nil
    session?.cancel()
    session = nil
    _ = recorder.stop()
    finishDictation()
    hideHUD()
  }

  private func hideHUD() {
    accessWait?.cancel()
    accessWait = nil
    hud.hide()
  }

  private func finishDictation() {
    state = .idle
    escapeHotkeys = []
  }

  private func registerEscape() {
    // Also with the shortcut's own modifiers, which are down while it's held.
    let modifiers = Set([0, UserSettings.dictationShortcut?.modifiers ?? 0])
    escapeHotkeys = modifiers.compactMap {
      GlobalHotkey(
        combo: GlobalHotkey.Combo(keyCode: kVK_Escape, modifiers: $0),
        handler: { [weak self] _ in MainActor.assumeIsolated { self?.cancel() } }
      )
    }
    if escapeHotkeys.isEmpty {
      logger.error("Failed to register Escape -- dictation can't be canceled with it")
    }
  }

  private var canCancel: Bool { !escapeHotkeys.isEmpty }

  // MARK: - Progress

  private static func name(of model: Model) -> String {
    ModelIdParser.plainName(model.id, showTags: false)
  }

  private static func loadingStep(for model: Model) -> DictationHUDModel.Step {
    LlamaServer.shared.isActive(model: model) ? .transcribing : .loadingModel
  }

  /// The model's status is polled, so this is up to a second late.
  private func updateStep() {
    guard case .transcribing(let model) = state, hud.model.step == .loadingModel else { return }
    hud.model.step = Self.loadingStep(for: model)
  }

  // MARK: - Text

  /// Turns `pending` into text, and the text into what's inserted.
  private func transcribe(with model: Model, isRetry: Bool = false) async {
    guard var text = await transcription(with: model, isRetry: isRetry) else { return }
    pending = nil
    if DictationModel.takesVocabulary(model),
      Transcriber.isVocabularyEcho(text, vocabulary: UserSettings.dictationVocabulary)
    {
      text = ""
    }
    if !text.isEmpty, UserSettings.dictationRewrites,
      let rewriter = DictationModel.rewriter(for: model)
    {
      hud.model.step = .rewriting
      text = await Rewriter.rewrite(
        text, modelId: rewriter.id, instructions: UserSettings.dictationRewritePrompt,
        server: server)
      guard !Task.isCancelled else { return }
    }
    deliver(text)
  }

  /// The Transcription of `pending`, or nil when there's none to go on with:
  /// nothing was heard, the server failed, or the dictation was dropped. Says
  /// so where it has to. The recording is only held here, for this to return
  /// before a Rewrite.
  private func transcription(with model: Model, isRetry: Bool) async -> String? {
    guard let recording = pending else { return nil }
    let session = session
    self.session = nil
    // The level can be wrong about speech: a retry is the user saying there is
    // some, and so is text they have watched appear.
    var speech = recording.trimmedToSpeech(leniently: isRetry)
    if speech == nil, let session, !session.text.isEmpty { speech = recording.afterOpening }
    guard let speech else {
      session?.cancel()
      pending = nil
      reportNothingHeard(in: recording, model: model, isRetry: isRetry)
      return nil
    }
    do {
      let text = try await text(of: speech, with: model, session: session)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      return Task.isCancelled ? nil : text
    } catch {
      guard !Task.isCancelled else { return nil }
      logger.error("Transcription failed: \(error.localizedDescription, privacy: .public)")
      pending = nil
      fail(Self.message(for: error), recording: recording, model: model)
      return nil
    }
  }

  private func text(
    of speech: Recording, with model: Model, session: RealtimeTranscriber?
  ) async throws -> String {
    switch DictationModel.route(for: model) {
    case .live:
      // A retry has no session under way; the recording goes in all at once.
      let running = session ?? startSession(with: model, request: .live)
      if session == nil { running.append(speech.samples) }
      return try await Self.finish(running)
    case .prompted:
      return try await heardText(of: speech, session: session) {
        try await Transcriber.transcribeByPrompt(
          speech, modelId: model.id, language: UserSettings.dictationLanguage,
          vocabulary: UserSettings.dictationVocabulary, server: self.server)
      }
    case .batch, nil:
      return try await heardText(of: speech, session: session) {
        try await Transcriber.transcribe(
          speech, modelId: model.id, language: UserSettings.dictationLanguage,
          vocabulary: DictationModel.takesVocabulary(model) ? UserSettings.dictationVocabulary : [],
          server: self.server)
      }
    }
  }

  /// What a model that writes once it's done makes of `speech`: from the
  /// session that heard it, or else from the recording, sent by `sending`.
  private func heardText(
    of speech: Recording, session: RealtimeTranscriber?,
    orElse sending: () async throws -> String
  ) async throws -> String {
    if let session {
      if speech.duration < Self.minStreamed {
        session.cancel()
      } else {
        do {
          return try await Self.finish(session, maxTokens: Transcriber.maxTokens(for: speech))
        } catch {
          try Task.checkCancellation()
          // Asked over HTTP instead, it would wait for the server all over again.
          if DictationServer.isUnavailable(error) { throw error }
          logger.error(
            "Realtime session failed, sending the recording: \(error.localizedDescription, privacy: .public)"
          )
          // The recording is written from the start.
          hud.model.liveText = ""
        }
      }
    }
    return try await sending()
  }

  private static func finish(
    _ session: RealtimeTranscriber, maxTokens: Int? = nil
  ) async throws -> String {
    try await withTaskCancellationHandler {
      try await session.finish(maxTokens: maxTokens)
    } onCancel: {
      Task { @MainActor in session.cancel() }
    }
  }

  /// Says so, and offers to transcribe anyway when there's something there.
  private func reportNothingHeard(in recording: Recording, model: Model, isRetry: Bool) {
    finishDictation()
    guard !isRetry, recording.trimmedToSpeech(leniently: true) != nil else {
      showNothingHeard()
      return
    }
    state = .failed(recording, model)
    // Until it's answered, as a failure: once gone, the recording couldn't be
    // reached. And no word of the shortcut, which would drop it.
    hud.show(
      .init(
        title: "Nothing heard", kept: .init(recording),
        actions: [
          .init(title: "Dismiss") { [weak self] in self?.cancel() },
          .init(title: "Transcribe anyway") { [weak self] in self?.retry() },
        ]))
  }

  private func showNothingHeard() {
    hud.show(
      .init(
        title: "Nothing heard",
        help: UserSettings.dictationShortcut.map { "Use \($0.displayString) to try again." }),
      for: .seconds(3))
  }

  private func deliver(_ text: String) {
    finishDictation()
    guard !text.isEmpty else {
      showNothingHeard()
      return
    }
    lastText = text
    hideHUD()
    insert(text)
  }

  /// Puts `text`, a dictation the menu showed, where the user is typing. The
  /// one shown, not the last: another may have ended since.
  func insertAgain(_ text: String) {
    insert(text)
  }

  private func insert(_ text: String) {
    let outcome = inserter.insert(text)
    // From the menu, a dictation may be under way: what it shows matters more.
    guard case .idle = state else { return }
    switch outcome {
    case .pasted:
      break
    case .pastedOverClipboard:
      hud.show(
        .init(
          title: "Your clipboard now holds this text",
          help: "What you had copied couldn't be kept."),
        for: .seconds(4))
    case .copied:
      hud.show(
        .init(
          symbol: .success, title: "Copied", text: text,
          actions: [
            .init(title: "Dismiss") { [weak self] in self?.hideHUD() },
            .init(title: "Paste automatically…") { [weak self] in self?.offerAccessibility(text) },
          ]),
        for: .seconds(12))
    case .clipboardKept:
      // Until answered: the text is only on the card, and in the menu.
      hud.show(
        .init(
          symbol: .warning, title: "Not pasted",
          help: "What you had copied was taking too long to save, so it's left as it was.",
          text: text,
          actions: [
            .init(title: "Dismiss") { [weak self] in self?.hideHUD() },
            .init(title: "Copy") { [weak self] in
              self?.inserter.copy(text)
              self?.hud.show(
                .init(symbol: .success, title: "Copied", help: "Press ⌘V to paste it."),
                for: .seconds(4))
            },
          ]))
    }
  }

  private func fail(_ message: String, recording: Recording, model: Model) {
    finishDictation()
    state = .failed(recording, model)
    hud.show(
      .init(
        symbol: .warning, title: message, kept: .init(recording),
        actions: [
          .init(title: "Dismiss") { [weak self] in self?.cancel() },
          .init(title: "Retry") { [weak self] in self?.retry() },
        ]))
  }

  func retry() {
    guard case .failed(let recording, let model) = state else { return }
    // Out of the state, so the attempt is what holds it.
    pending = recording
    state = .transcribing(model)
    registerEscape()
    hud.model.step = Self.loadingStep(for: model)
    hud.showTranscribing(recording, isCancelable: canCancel, modelName: Self.name(of: model))
    server.prepare(model.id)
    transcription = Task { [weak self] in
      await self?.transcribe(with: model, isRetry: true)
    }
  }

  // MARK: - Permissions

  /// Asks for the microphone the first time it's needed, saying why before
  /// macOS does. The dictation itself waits for the next press: the user has
  /// let go of the shortcut by the time they answer.
  private func offerMicrophone() {
    hud.show(
      .init(
        title: "Let Llama use the microphone",
        help: "macOS will ask. Your voice is turned into text on this Mac and never saved.",
        actions: [
          .init(title: "Not now") { [weak self] in self?.hideHUD() },
          .init(title: "Continue") { [weak self] in
            self?.hideHUD()
            Task { await self?.requestMicrophone() }
          },
        ]))
  }

  private func requestMicrophone() async {
    guard await AVCaptureDevice.requestAccess(for: .audio), case .idle = state else { return }
    hud.show(
      .init(
        symbol: .success, title: "Ready to dictate",
        help: UserSettings.dictationShortcut.map {
          "Hold \($0.displayString) while you speak, or tap it to start and again to stop."
        }),
      for: .seconds(6))
  }

  private func reportMicrophoneOff() {
    hud.show(
      .init(
        symbol: .microphoneOff, title: "Llama can't use the microphone",
        help: "Allow it in System Settings, then use the shortcut again.",
        actions: [
          .init(title: "Dismiss") { [weak self] in self?.hideHUD() },
          .init(title: "Open Settings") { [weak self] in
            self?.hideHUD()
            DictationPermissions.openMicrophoneSettings()
          },
        ]))
  }

  /// Asks to be allowed to paste, and stays until the user has answered:
  /// macOS's own words for it don't say what it's for. `text` is on the
  /// clipboard meanwhile.
  private func offerAccessibility(_ text: String) {
    DictationPermissions.requestAccessibility()
    hud.show(
      .init(
        symbol: .success, title: "Copied",
        help: "Waiting for access. Turn on Llama in Accessibility. macOS calls it "
          + "“controlling this computer”; Llama only presses ⌘V.",
        text: text,
        actions: [.init(title: "I'll press ⌘V myself") { [weak self] in self?.hideHUD() }]))
    accessWait?.cancel()
    // Nothing announces the change, and the app isn't in front when it's made.
    accessWait = Task { [weak self] in
      while !DictationPermissions.canInsert {
        try? await Task.sleep(for: .seconds(1))
        guard !Task.isCancelled else { return }
      }
      self?.hud.show(
        .init(
          symbol: .success, title: "Access allowed",
          help: "The next dictation is pasted for you."),
        for: .seconds(4))
    }
  }

  // MARK: - Messages

  /// What's wrong with the engine, and what to do about it as far as it can be
  /// told from where it comes from (see `LoadFailureView`).
  private static var engineMessage: DictationHUDModel.Message {
    let install = LlamaInstallManager.shared
    guard install.currentVersion != nil else {
      return .init(title: "llama.cpp isn't ready", help: "Try again in a moment.")
    }
    let howTo =
      switch install.currentOrigin {
      case .managed: "Restart Llama to update it."
      case .brew: "Update it with “brew upgrade llama.cpp”, then restart Llama."
      case .external: "Update it, then restart Llama."
      }
    return .init(
      title: "Dictation needs llama.cpp \(DictationModel.minEngine.tag) or newer", help: howTo)
  }

  private static func message(for error: Error) -> String {
    switch (error as? URLError)?.code {
    case .cannotConnectToHost: "The server isn't running"
    case .timedOut: "The model took too long to answer"
    default: error.localizedDescription
    }
  }
}

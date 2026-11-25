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
  static let shared = DictationController()

  private enum State {
    case idle
    /// With the model picked when it began: the pick can change meanwhile.
    case recording(Model, handsFree: Bool)
    /// The recording is over and its text is on the way.
    case transcribing
    /// The text couldn't be had, or there seemed to be none. The recording is
    /// kept for a retry.
    case failed(Recording, Model)
  }

  /// A press shorter than this is a tap, which leaves the recording running.
  private static let tapLimit: TimeInterval = 0.3
  /// How long to go on recording past the end: the user lets go on their last
  /// syllable, and audio arrives in buffers (see `AudioRecorder.stop`).
  private static let tail: Duration = .milliseconds(200)
  /// The longest recording. What a model can take depends on its context --
  /// 4k tokens by default, about two and a half minutes for the hungriest --
  /// and the wait for the text grows with it.
  private static let maxDuration: TimeInterval = 120
  private static let countdown: TimeInterval = 10
  /// How long the microphone may take to open before the HUD says it's waiting.
  private static let slowMicrophone: TimeInterval = 0.4

  private let logger = Logger(subsystem: Logging.subsystem, category: "Dictation")
  private let hud = DictationHUD()
  private let recorder = AudioRecorder()
  private var state = State.idle

  private var hotkey: GlobalHotkey?
  /// Live only during a dictation, so Escape belongs to the app in front the
  /// rest of the time.
  private var escapeHotkeys: [GlobalHotkey] = []

  private var pressedAt = Date.distantPast
  private var startedAt = Date.distantPast
  private var limitTimer: Timer?
  private var transcription: Task<Void, Never>?
  /// The session of a recording in progress with a Live Model.
  private var live: LiveTranscriber?

  /// The text of the last dictation, for when it was pasted where nothing takes
  /// text -- which can't be told from here. In memory only, until the next one.
  private(set) var lastText: String?

  func start() {
    registerHotkey()
    recorder.onChunk = { [weak self] in self?.didRecord($0) }
    recorder.onFailure = { [weak self] in self?.recordingDidFail($0) }
  }

  /// (Re)register the hotkey from the current setting, as
  /// `GlobalInputController.registerHotkey` does.
  func registerHotkey() {
    hotkey = nil
    guard let combo = UserSettings.dictationShortcut else { return }
    // Straight calls rather than a hop through a Task: Carbon delivers these on
    // the main thread, and a press and its release must be handled in order.
    hotkey = GlobalHotkey(
      combo: combo,
      onRelease: { [weak self] in MainActor.assumeIsolated { self?.shortcutReleased() } },
      handler: { [weak self] in MainActor.assumeIsolated { self?.shortcutPressed() } }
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

  // MARK: - Shortcut

  private func shortcutPressed() {
    switch state {
    case .idle, .failed: begin()
    case .recording(let model, _): finish(with: model)
    case .transcribing: break
    }
    // Timed from here, not from before: starting to record blocks the main
    // thread -- for 0.4 s the first time after launch -- and a release that came
    // meanwhile is only handled now. Counting that time made a tap a hold.
    pressedAt = Date()
  }

  private func shortcutReleased() {
    guard case .recording(let model, handsFree: false) = state else { return }
    if Date().timeIntervalSince(pressedAt) < Self.tapLimit {
      state = .recording(model, handsFree: true)
    } else {
      finish(with: model)
    }
  }

  // MARK: - Recording

  private func begin() {
    // Starting over drops a recording kept for a retry.
    state = .idle
    hud.hide()

    guard DictationModel.isEngineSupported else {
      hud.showNotice("Dictation needs llama.cpp \(DictationModel.minEngine.tag) or newer")
      return
    }
    // Nothing is picked by default: the right model depends on languages and
    // memory, and silently loading one would be a surprise.
    guard let model = DictationModel.selected else {
      SettingsWindowController.shared.showSettings(tab: .dictation)
      return
    }
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .authorized:
      break
    case .notDetermined:
      // Asked the first time it's needed. The user has let go of the shortcut
      // by the time they answer, so the dictation itself waits for the next
      // press.
      AVCaptureDevice.requestAccess(for: .audio) { _ in }
      return
    default:
      hud.showNotice(
        "Llama can't use the microphone",
        actions: [
          .init(title: "Open Settings") { [weak self] in
            self?.hud.hide()
            DictationPermissions.openMicrophoneSettings()
          }
        ])
      return
    }

    do {
      try recorder.start()
    } catch {
      logger.error("Could not record: \(error.localizedDescription, privacy: .public)")
      hud.showNotice(error.localizedDescription)
      return
    }
    state = .recording(model, handsFree: false)
    startedAt = Date()
    hud.showListening()
    registerEscape()
    let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.checkLimit() }
    }
    // Also while the app's menu is open, as recording goes on.
    RunLoop.main.add(timer, forMode: .common)
    limitTimer = timer

    // Recording doesn't wait for the model: it loads while the user speaks.
    LlamaServer.shared.prepareModel(id: model.id)
    if DictationModel.route(for: model) == .live {
      live = startLive(with: model)
    }
  }

  private func startLive(with model: Model) -> LiveTranscriber {
    let live = LiveTranscriber(modelId: model.id) { [weak self] text in
      self?.hud.model.liveText = text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    Task { [weak self] in
      try? await self?.waitForServer()
      live.connect()
    }
    return live
  }

  private func didRecord(_ samples: [Int16]) {
    // Not only while recording: the tail is part of the dictation too.
    live?.append(samples)
    guard case .recording = state, recorder.isLive else { return }
    if !hud.model.isMicrophoneLive {
      hud.model.isMicrophoneLive = true
      // The limit is on what's recorded, not on the wait for it.
      startedAt = Date()
    }
    // -50 dB to -15 dB, the range speech moves in, across the meter.
    let decibels = 20 * log10(max(Recording.rms(samples[...]), 0.000_01))
    hud.model.level = min(max((decibels + 50) / 35, 0), 1)
  }

  private func checkLimit() {
    guard case .recording(let model, _) = state else { return }
    let elapsed = Date().timeIntervalSince(startedAt)
    if !recorder.isLive, elapsed > Self.slowMicrophone {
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
    live?.cancel()
    live = nil
    fail("The microphone was disconnected", recording: recorder.stop(), model: model)
  }

  /// Ends the recording and turns it into text.
  private func finish(with model: Model) {
    endRecording()
    state = .transcribing
    hud.showTranscribing()
    transcription = Task { [weak self] in
      try? await Task.sleep(for: Self.tail)
      guard let self, !Task.isCancelled else { return }
      await self.transcribe(self.recorder.stop(), with: model)
    }
  }

  private func endRecording() {
    limitTimer?.invalidate()
    limitTimer = nil
  }

  /// Drops the dictation, whatever stage it's at.
  private func cancel() {
    endRecording()
    transcription?.cancel()
    transcription = nil
    live?.cancel()
    live = nil
    _ = recorder.stop()
    finishDictation()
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
        handler: { [weak self] in MainActor.assumeIsolated { self?.cancel() } }
      )
    }
    if escapeHotkeys.isEmpty {
      logger.error("Failed to register Escape -- dictation can't be canceled with it")
    }
  }

  // MARK: - Text

  private func transcribe(
    _ recording: Recording, with model: Model, isRetry: Bool = false
  ) async {
    let live = live
    self.live = nil
    // The level can be wrong about speech: a retry is the user saying there is
    // some, and so is text they have watched appear.
    var speech = recording.trimmedToSpeech(leniently: isRetry)
    if speech == nil, let live, !live.text.isEmpty { speech = recording }
    guard let speech else {
      live?.cancel()
      reportNothingHeard(in: recording, model: model, isRetry: isRetry)
      return
    }
    do {
      let text = try await text(of: speech, with: model, live: live)
      guard !Task.isCancelled else { return }
      deliver(text.trimmingCharacters(in: .whitespacesAndNewlines))
    } catch {
      guard !Task.isCancelled else { return }
      logger.error("Transcription failed: \(error.localizedDescription, privacy: .public)")
      fail(Self.message(for: error), recording: recording, model: model)
    }
  }

  private func text(
    of speech: Recording, with model: Model, live: LiveTranscriber?
  ) async throws -> String {
    switch DictationModel.route(for: model) {
    case .live:
      // A retry has no session under way; the recording goes in all at once.
      let session = live ?? startLive(with: model)
      if live == nil { session.append(speech.samples) }
      return try await withTaskCancellationHandler {
        try await session.finish()
      } onCancel: {
        Task { @MainActor in session.cancel() }
      }
    case .prompted:
      try await waitForServer()
      let text = try await Transcriber.transcribeByPrompt(
        speech, modelId: model.id, language: UserSettings.dictationLanguage,
        vocabulary: UserSettings.dictationVocabulary)
      guard UserSettings.dictationRewrites, DictationModel.rewrites(model) else { return text }
      return await Rewriter.rewrite(
        text, modelId: model.id, instructions: UserSettings.dictationRewritePrompt)
    case .batch, nil:
      try await waitForServer()
      return try await Transcriber.transcribe(
        speech, modelId: model.id, language: UserSettings.dictationLanguage)
    }
  }

  /// Waits out a server that's starting -- dictating right after launch, or
  /// right after a setting restarted it. One that isn't starting is left to
  /// fail at the request.
  private func waitForServer() async throws {
    let deadline = Date().addingTimeInterval(30)
    while LlamaServer.shared.isLoading, Date() < deadline {
      try await Task.sleep(for: .milliseconds(200))
    }
  }

  /// Says so, and offers to transcribe anyway when there's something there.
  private func reportNothingHeard(in recording: Recording, model: Model, isRetry: Bool) {
    finishDictation()
    guard !isRetry, recording.trimmedToSpeech(leniently: true) != nil else {
      hud.showNotice("Nothing heard")
      return
    }
    state = .failed(recording, model)
    hud.showNotice(
      "Nothing heard", actions: [.init(title: "Transcribe anyway") { [weak self] in self?.retry() }]
    )
  }

  private func deliver(_ text: String) {
    finishDictation()
    guard !text.isEmpty else {
      hud.showNotice("Nothing heard")
      return
    }
    lastText = text
    if TextInserter.insert(text) {
      hud.hide()
    } else {
      hud.showNotice(
        "Copied, press ⌘V",
        actions: [
          .init(title: "Paste automatically…") { [weak self] in
            self?.hud.hide()
            DictationPermissions.requestAccessibility()
          }
        ])
    }
  }

  private func fail(_ message: String, recording: Recording, model: Model) {
    finishDictation()
    state = .failed(recording, model)
    hud.showFailure(
      message,
      actions: [
        .init(title: "Retry") { [weak self] in self?.retry() },
        .init(title: "Dismiss") { [weak self] in self?.cancel() },
      ])
  }

  private func retry() {
    guard case .failed(let recording, let model) = state else { return }
    state = .transcribing
    hud.showTranscribing()
    registerEscape()
    LlamaServer.shared.prepareModel(id: model.id)
    transcription = Task { [weak self] in
      await self?.transcribe(recording, with: model, isRetry: true)
    }
  }

  private static func message(for error: Error) -> String {
    switch (error as? URLError)?.code {
    case .cannotConnectToHost: "The server isn't running"
    case .timedOut: "The model took too long to answer"
    default: error.localizedDescription
    }
  }
}

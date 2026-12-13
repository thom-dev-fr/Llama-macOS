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
    case transcribing(Model)
    case failed(Recording, Model)
  }

  private static let tapLimit: TimeInterval = 0.3
  /// How long to go on recording past the end: the user lets go on their last
  /// syllable, and audio arrives in buffers (see `AudioRecorder.stop`).
  private static let tail: Duration = .milliseconds(200)
  /// The shortest speech a model that writes once it's done is trusted with as
  /// it's recorded. The silence around it can't be cut then, and Gemma writes
  /// "1.7" for a lone word in a lot of it; LFM3 makes up text over silence.
  /// Cut to size it's understood, and as fast.
  private static let minStreamed: TimeInterval = 3
  private static let slowMicrophone: TimeInterval = 0.4

  private let logger = Logger(subsystem: Logging.subsystem, category: "Dictation")
  let hud = DictationHUD()
  private let recorder: AudioRecorder
  private let server: DictationServer
  private let pickModel: () -> Model?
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
  /// How long a piece of this dictation is at most, once it's too long for
  /// the model in one request (`DictationModel.pieceLength(for:)`): it goes in
  /// pieces, cut where the user pauses and transcribed one after the other
  /// while they go on speaking.
  private var pieceLength: TimeInterval = .infinity
  private var isInPieces = false
  /// The text of the pieces transcribed so far, in order.
  private var piecesText: [String] = []
  /// Pieces still to transcribe. After a failure, kept for a retry with the
  /// one that failed, first.
  private var waitingPieces: [Piece] = []
  private var pieceTask: Task<Void, Never>?
  private var pieceFailure: Error?
  private var sessionRequest: RealtimeTranscriber.Request?
  private var ticker: Timer?
  private var transcription: Task<Void, Never>?
  /// The recording being transcribed. Kept for a retry until its text is
  /// there, then let go: it's what a dictation holds the most of -- millions
  /// of samples for a long one -- and a Rewrite can take seconds more.
  private var pending: Recording?
  private var session: RealtimeTranscriber?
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

  /// Once another feature has let go of the combo this one was after.
  func registerHotkeyIfMissing() {
    guard hotkey == nil else { return }
    registerHotkey()
  }

  var isShortcutRegistered: Bool { hotkey != nil }

  /// A combo can only be registered once, so the second to ask for it is
  /// silently without one.
  var shortcutCaution: String? {
    guard let shortcut = UserSettings.dictationShortcut else { return nil }
    if shortcut == UserSettings.globalInputShortcut {
      return "Quick prompt uses this shortcut too, so only one of them works."
    }
    if shortcut == UserSettings.transformationShortcut {
      return "Transformations use this shortcut too, so only one of them works."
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
    pieceLength = DictationModel.pieceLength(for: model)
    resetPieces()
    registerEscape()
    hud.showListening(isCancelable: canCancel, modelName: Self.name(of: model))
    let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.tick() }
    }
    // Also while the app's menu is open, as recording goes on.
    RunLoop.main.add(timer, forMode: .common)
    ticker = timer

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
    sessionRequest = Self.sessionRequest(for: model)
    session = sessionRequest.map { startSession(with: model, request: $0) }
  }

  /// How `model` is asked over `/v1/realtime`, if it hears the recording as
  /// it's made.
  private static func sessionRequest(for model: Model) -> RealtimeTranscriber.Request? {
    switch DictationModel.route(for: model) {
    case .live:
      .live
    case .prompted where DictationModel.hearsWhileRecording(model):
      .prompted(
        instruction: Transcriber.instruction(
          language: UserSettings.dictationLanguage,
          vocabulary: UserSettings.dictationVocabulary))
    case .batch where DictationModel.hearsWhileRecording(model):
      .transcription(language: UserSettings.dictationLanguage)
    case .prompted, .batch, nil:
      nil
    }
  }

  /// One that isn't connected yet gathers the audio, to send once it is.
  private func startSession(
    with model: Model, request: RealtimeTranscriber.Request, connects: Bool = true
  ) -> RealtimeTranscriber {
    let session = RealtimeTranscriber(
      modelId: model.id, request: request, server: server
    ) { [weak self] text in
      guard let self else { return }
      // After what the pieces before it wrote.
      let current = text.trimmingCharacters(in: .whitespacesAndNewlines)
      hud.model.liveText = (piecesText + [current]).filter { !$0.isEmpty }
        .joined(separator: " ")
    }
    if connects { session.connect() }
    return session
  }

  private func didRecord(_ samples: [Int16]) {
    // Not only while recording: the tail is part of the dictation too.
    session?.append(samples)
    guard case .recording = state, recorder.isLive else { return }
    if !hud.model.isMicrophoneLive {
      hud.model.isMicrophoneLive = true
      // The time is what's recorded, not the wait for it.
      startedAt = Date()
    }
    hud.model.append(level: Recording.meterLevel(samples[...]))
  }

  /// Four times a second while recording; tests call it as audio comes in.
  func tick() {
    guard case .recording(let model, _) = state else { return }
    let elapsed = Date().timeIntervalSince(startedAt)
    if recorder.isLive {
      hud.model.duration = elapsed
    } else if elapsed > Self.slowMicrophone {
      hud.model.inputName = recorder.inputName
      hud.model.isMicrophoneSlow = true
    }
    guard recorder.isLive else { return }
    if session != nil, DictationModel.route(for: model) == .live {
      let heard = recorder.recording.openDuration
      if heard >= pieceLength || (heard >= pieceLength / 2 && recorder.recording.endsInPause) {
        handOverSession(model: model)
      }
    } else {
      while recorder.recording.openDuration >= pieceLength {
        cutPiece(of: pieceLength, model: model)
      }
    }
  }

  private func recordingDidFail(_ error: Error) {
    guard case .recording(let model, _) = state else { return }
    // Pieces are under way: what was said is transcribed, as if the user had
    // stopped.
    if isInPieces {
      finish(with: model)
      return
    }
    endRecording()
    session?.cancel()
    session = nil
    fail("The microphone was disconnected", recording: recorder.stop(), model: model)
  }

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
    ticker?.invalidate()
    ticker = nil
  }

  func cancel() {
    endRecording()
    transcription?.cancel()
    transcription = nil
    pending = nil
    session?.cancel()
    session = nil
    resetPieces()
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

  /// Nil when there's nothing to go on with, the failure already shown. The
  /// recording is only held here, so it's let go before a Rewrite.
  private func transcription(with model: Model, isRetry: Bool) async -> String? {
    // The pieces cut while recording go first.
    await drainPieces()
    guard !Task.isCancelled, let recording = pending else { return nil }
    if recording.openDuration > pieceLength { isInPieces = true }
    if isInPieces {
      // The session that heard the end, or, for a retry, pieces of what's left.
      let last =
        session.map { [Piece(recording: recording, session: $0)] }
        ?? pieces(of: recording).map { Piece(recording: $0, session: nil) }
      session = nil
      return await textInPieces(of: last, with: model, isRetry: isRetry)
    }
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
      if Transcriber.ServerError.isTooLong(error) {
        logger.info("Too long for the model in one request, sending it in two")
        isInPieces = true
        let (first, second) = speech.halves
        return await textInPieces(
          of: [Piece(recording: first, session: nil), Piece(recording: second, session: nil)],
          with: model, isRetry: isRetry)
      }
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

  // MARK: - Pieces

  /// A piece of a long dictation, with the session that heard it, if the
  /// model hears the recording as it's made.
  private struct Piece {
    let recording: Recording
    let session: RealtimeTranscriber?
  }

  /// The piece is cut where the user paused, in the second half of what's
  /// been heard, and sent over HTTP. A model that only writes once it's done
  /// lets go of its session then: handed over from one to the next like a
  /// Live Model's, Gemma 4 E2B's sessions wrote 92% of the words of 5 min of
  /// speech, where its pieces sent over HTTP wrote 98% -- maybe as
  /// `/v1/realtime` has no temperature of its own, and leaves Gemma at 1.
  private func cutPiece(of length: TimeInterval, model: Model) {
    let samples = Int(length * Double(Recording.sampleRate))
    let piece = recorder.takePiece(
      upTo: recorder.recording.pieceEnd(from: samples / 2, to: samples))
    if session != nil {
      session?.cancel()
      session = nil
      hud.model.liveText = piecesText.joined(separator: " ")
    }
    isInPieces = true
    waitingPieces.append(Piece(recording: piece, session: nil))
    sendNextPiece(with: model)
  }

  /// A Live Model's session has heard everything so far, so its piece ends
  /// now -- in a pause, unless the user doesn't make one -- and goes with it,
  /// to finish writing. Another session hears what comes next. It's
  /// connected once the one before is done, as both may not fit in the
  /// model's context: the audio waits until then. Asked to write in turn on
  /// one session, llama.cpp loses the audio sent meanwhile (b12652).
  private func handOverSession(model: Model) {
    guard let sessionRequest else { return }
    let piece = recorder.takePiece(upTo: recorder.recording.samples.count)
    isInPieces = true
    waitingPieces.append(Piece(recording: piece, session: session))
    session = startSession(with: model, request: sessionRequest, connects: false)
    sendNextPiece(with: model)
  }

  /// One at a time: the server's context is shared by all the requests to a
  /// model, so two at once could each find too little of it.
  private func sendNextPiece(with model: Model, isRetry: Bool = false) {
    guard pieceTask == nil, pieceFailure == nil, !waitingPieces.isEmpty else { return }
    let piece = waitingPieces.removeFirst()
    piece.session?.connect()
    pieceTask = Task { [weak self] in
      guard let self else { return }
      let outcome: Result<String, Error>
      do {
        outcome = .success(
          try await self.text(
            ofPiece: piece.recording, session: piece.session, with: model, isRetry: isRetry))
      } catch {
        outcome = .failure(error)
      }
      // `cancel()` has let go of the pieces already.
      guard !Task.isCancelled else { return }
      switch outcome {
      case .success(let text):
        if !text.isEmpty { piecesText.append(text) }
        hud.model.liveText = piecesText.joined(separator: " ")
      case .failure(let error):
        logger.error(
          "A piece couldn't be transcribed: \(error.localizedDescription, privacy: .public)")
        pieceFailure = error
        // Its audio is kept, for a retry, and so is what comes after it:
        // no more sessions hear it, and nothing more is sent.
        waitingPieces.insert(Piece(recording: piece.recording, session: nil), at: 0)
        for waiting in waitingPieces { waiting.session?.cancel() }
        waitingPieces = waitingPieces.map { Piece(recording: $0.recording, session: nil) }
        session?.cancel()
        session = nil
      }
      pieceTask = nil
      // The session hearing the user now, once none before it is left.
      if waitingPieces.isEmpty { session?.connect() }
      sendNextPiece(with: model, isRetry: isRetry)
    }
  }

  private func drainPieces() async {
    while let task = pieceTask, !Task.isCancelled { await task.value }
  }

  /// The text of one piece, "" when there's no speech in it. Split in two and
  /// tried again when it's more than the model can take after all -- less
  /// context than it's set to, or the model lost track -- down to an eighth.
  private func text(
    ofPiece piece: Recording, session: RealtimeTranscriber?, with model: Model, isRetry: Bool,
    splits: Int = 3
  ) async throws -> String {
    var speech = piece.trimmedToSpeech(leniently: isRetry)
    // Text the user has watched appear says there was some.
    if speech == nil, let session, !session.text.isEmpty { speech = piece.afterOpening }
    guard let speech else {
      session?.cancel()
      return ""
    }
    do {
      let text = try await text(of: speech, with: model, session: session)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      if DictationModel.takesVocabulary(model),
        Transcriber.isVocabularyEcho(text, vocabulary: UserSettings.dictationVocabulary)
      {
        return ""
      }
      return text
    } catch let error where splits > 0 && Transcriber.ServerError.isTooLong(error) {
      try Task.checkCancellation()
      logger.info("A piece was too long for the model, sending it in two")
      let (first, second) = speech.halves
      let texts = [
        try await text(
          ofPiece: first, session: nil, with: model, isRetry: isRetry, splits: splits - 1),
        try await text(
          ofPiece: second, session: nil, with: model, isRetry: isRetry, splits: splits - 1),
      ]
      return texts.filter { !$0.isEmpty }.joined(separator: " ")
    }
  }

  /// The last pieces of a dictation, once the user is done -- or all of it
  /// again, for a retry: the text of every piece, or nil once a failure is
  /// shown. What's still to transcribe is kept for a retry then, and what
  /// was transcribed goes to the menu, so that nothing said is lost.
  private func textInPieces(
    of pieces: [Piece], with model: Model, isRetry: Bool
  ) async -> String? {
    pending = nil
    waitingPieces += pieces
    sendNextPiece(with: model, isRetry: isRetry)
    await drainPieces()
    guard !Task.isCancelled else { return nil }
    let text = piecesText.joined(separator: " ")
    guard let error = pieceFailure else { return text }
    if !text.isEmpty { lastText = text }
    let rest = Recording(samples: waitingPieces.flatMap(\.recording.samples))
    waitingPieces = []
    fail(Self.message(for: error), recording: rest, model: model)
    return nil
  }

  private func pieces(of recording: Recording) -> [Recording] {
    var rest = recording.afterOpening
    guard pieceLength.isFinite else { return [rest] }
    let length = Int(pieceLength * Double(Recording.sampleRate))
    var pieces: [Recording] = []
    while rest.samples.count > length {
      let end = rest.pieceEnd(from: length / 2, to: length)
      pieces.append(Recording(samples: Array(rest.samples[..<end])))
      rest = Recording(samples: Array(rest.samples[end...]))
    }
    return pieces + [rest]
  }

  private func resetPieces() {
    pieceTask?.cancel()
    pieceTask = nil
    for piece in waitingPieces { piece.session?.cancel() }
    isInPieces = false
    piecesText = []
    waitingPieces = []
    pieceFailure = nil
  }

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

  /// The dictation the menu showed, not `lastText`: another may have ended since.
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
    case .pastedWithoutAccess:
      hud.show(
        .init(
          title: "Your clipboard now holds this text",
          help: "Llama may only put back what you had copied with Paste from Other Apps allowed.",
          actions: [
            .init(title: "Dismiss") { [weak self] in self?.hideHUD() },
            .init(title: "Allow…") { [weak self] in self?.offerClipboard() },
          ]),
        for: .seconds(8))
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
    pieceFailure = nil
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

  /// macOS's own words for it don't say what it's for. System Settings says a
  /// change may only take once the app is quit.
  private func offerClipboard() {
    DictationPermissions.requestClipboard()
    hud.show(
      .init(
        title: "Choose Always Allow for Llama",
        help: "In Paste from Other Apps. Llama reads the clipboard only to put back what you had "
          + "copied, once your dictation is pasted. You may have to reopen Llama."),
      for: .seconds(12))
  }

  /// Stays until the user has answered: macOS's own words for it don't say
  /// what it's for.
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

  /// Same advice as `LoadFailureView`.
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

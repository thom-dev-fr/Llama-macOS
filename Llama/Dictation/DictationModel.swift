import Foundation

/// What dictation can ask of an installed model, from its audio projector.
///
/// A fixed list rather than "every model that takes audio", because taking
/// audio doesn't make a model transcribe it: nothing in a model's header or in
/// the server's `/props` says it won't answer a dictated question instead of
/// writing it down, or drift into another language -- or how it has to be asked
/// not to. A family belongs here once it has been tried; those that haven't
/// say so.
enum DictationModel {
  /// How the server turns a recording into text for a given model.
  enum Route: Equatable {
    /// A model the server knows how to ask to transcribe. It hears the
    /// recording through `/v1/realtime` as it's made when it can (see
    /// `hearsWhileRecording`), and writes once that's complete; or all at once
    /// through `POST /v1/audio/transcriptions`.
    case batch
    /// `/v1/realtime`, while the user speaks -- a Live Model.
    case live
    /// A chat model that listens, asked to transcribe. It hears the recording
    /// through `/v1/realtime` as it's made when it can (see
    /// `hearsWhileRecording`), and writes once that's complete; or all at once
    /// through `POST /v1/chat/completions`.
    case prompted
  }

  /// The oldest engine dictation runs on -- the build it was tested with.
  /// Newer than `LlamaBinaries.floorVersion`, so a Homebrew engine the app
  /// otherwise accepts can be too old for it.
  static let minEngine = LlamaVersion(parsing: "b12652")!

  /// Whether the engine in use can run dictation. False until its version is
  /// known, like `Catalog.Suggestion.runs(on:)`.
  @MainActor static var isEngineSupported: Bool {
    guard let engine = LlamaInstallManager.shared.currentVersion else { return false }
    return engine >= minEngine
  }

  /// The route for `model`, or nil when it can't be used for dictation.
  static func route(for model: Model) -> Route? {
    switch model.scannedAudioProjector {
    // LFM3-Audio and LFM3-Omni. LFM3-Audio could also go live (its GGUF
    // carries an `asr` template), but that path takes no language: it put a
    // French question, and "Traduis cette phrase en anglais", into English.
    case "lfm3a": .batch
    case "voxtral_rt": .live
    // Gemma 4: E2B and E4B (`gemma4a`), 12B (`gemma4ua`, the "unified"
    // towers). Not `.batch`: asked the server's way, it answers what's said.
    // 12B not tried yet.
    case "gemma4a", "gemma4ua": .prompted
    // Qwen3-ASR, the most faithful tried: 3% of words wrong where Gemma 4 E2B
    // gets 17%. Qwen3-Omni has the same audio tower but chats, and also sees
    // images: it isn't one.
    case "qwen3a" where !model.hasVisionSupport: .batch
    // Granite Speech 4.1: 19% of words wrong, no capitals, and English for a
    // word or two of French.
    case "granite_speech": .batch
    // Not tried yet. LFM2-Audio and LFM2.5-Audio, which the server asks its own
    // way ("Perform ASR."), and Nemotron Transcribe, made only to transcribe.
    case "lfm2a", "nemotron_transcribe": .batch
    default: nil
    }
  }

  /// Whether `model` can hear the recording as it's made, and write it out
  /// once it's complete: there's less left to do then. llama.cpp streams audio
  /// into few of its encoders (`mtmd_support_audio_stream`); the others get
  /// the recording once it's complete. Not Live Models, which write as they
  /// hear.
  static func hearsWhileRecording(_ model: Model) -> Bool {
    switch route(for: model) {
    case .prompted: model.scannedAudioProjector == "gemma4a"
    // LFM3 writes as faithfully either way (synthetic French voice, 45 s: the
    // same text), 0.2 s sooner on 10 s of speech and 0.8 s on 45 s.
    case .batch: model.scannedAudioProjector == "lfm3a"
    case .live, nil: false
    }
  }

  /// Whether `model` can be given a vocabulary: those that spell more of its
  /// words right with it, and don't write it out over speech. LFM3 takes one,
  /// but writes it out at the start of the text. Over silence, all those tried
  /// write it out (see `Transcriber.isVocabularyEcho`).
  static func takesVocabulary(_ model: Model) -> Bool {
    switch route(for: model) {
    case .prompted: true
    // Spelled right with one: Qwen3-ASR 37 rare words out of 42 instead of 22,
    // Granite Speech 24 instead of 7.
    case .batch: ["qwen3a", "granite_speech"].contains(model.scannedAudioProjector)
    case .live, nil: false
    }
  }

  /// Whether `model` can rewrite what it transcribes: it chats, so it can be
  /// told how. LFM3 chats too, but doesn't follow instructions about text.
  static func rewrites(_ model: Model) -> Bool {
    route(for: model) == .prompted
  }

  /// Installed models that can rewrite a Transcription, whichever model made
  /// it: rewriting works from the text. Chat models, but not those dictation
  /// knows to only transcribe or not follow instructions about text (LFM3,
  /// Qwen3-ASR, Granite Speech). Tried: Gemma 4 E2B after Qwen3-ASR removed
  /// every hesitation and kept only the corrections; Qwen3.5 2B left some.
  @MainActor static var rewriters: [Model] {
    ModelManager.shared.downloadedModels.filter {
      $0.kind == .chat && (route(for: $0) == nil || rewrites($0))
    }
  }

  /// The model that rewrites what `model` transcribes: the one picked in
  /// Settings, else `model` itself when it can. Nil when the pick isn't
  /// installed any more.
  @MainActor static func rewriter(for model: Model) -> Model? {
    guard let id = UserSettings.dictationRewriteModelId else {
      return rewrites(model) ? model : nil
    }
    return rewriters.first { $0.id == id }
  }

  /// Installed models the user can pick for dictation, in the menu's order.
  @MainActor static var eligible: [Model] {
    ModelManager.shared.downloadedModels.filter { route(for: $0) != nil }
  }

  /// The model picked in Settings, if it's still installed and eligible.
  @MainActor static var selected: Model? {
    guard let id = UserSettings.dictationModelId else { return nil }
    return eligible.first { $0.id == id }
  }

  /// Languages offered as a fixed choice, as ISO 639-1 codes -- those the batch
  /// models list. A Live Model detects the language itself.
  static let languages = [
    "ar", "da", "de", "el", "en", "es", "fi", "fr", "he", "it", "ja", "ko", "nl", "pl", "pt",
    "sv", "tr", "zh",
  ]

  /// A language's English name.
  static func name(ofLanguage code: String) -> String? {
    Locale(identifier: "en").localizedString(forLanguageCode: code)
  }
}

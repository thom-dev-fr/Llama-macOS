import Foundation
import Testing

@testable import Llama

extension AppTests {
  /// How long a recording may be: what the model's context holds, and no
  /// longer than the model transcribes whole.
  struct RecordingLimitTests {
    private func limit(
      _ model: Model, context: Int, vocabulary: [String] = []
    ) -> DictationModel.RecordingLimit {
      DictationModel.recordingLimit(for: model, context: context, vocabulary: vocabulary)
    }

    /// The tokens a request for `seconds` of audio takes at most: the audio
    /// at the rate measured, an instruction as long as Gemma's with the
    /// vocabulary, and all the model may write.
    private func tokens(_ model: Model, seconds: TimeInterval, vocabulary: [String] = []) -> Double {
      let instruction = Double(
        Transcriber.instruction(language: "fr", vocabulary: vocabulary).utf8.count) / 2
      let audio = DictationModel.audioTokensPerSecond(model) * seconds
      guard DictationModel.route(for: model) != .live else { return instruction + audio }
      return instruction + audio
        + Double(Transcriber.writingAllowance) + Transcriber.writingPerSecond * seconds
    }

    @Test(arguments: [Models.gemmaE2B, Models.qwenASR, Models.voxtral, Models.lfm3Audio])
    func `What's allowed fits in the context`(model: Model) {
      for context in [2_048, 4_096, 16_384] {
        let vocabulary = ["Hugging Face", "Qwen3", "llama.cpp", "Voxtral"]
        let allowed = limit(model, context: context, vocabulary: vocabulary).duration
        #expect(tokens(model, seconds: allowed, vocabulary: vocabulary) <= Double(context))
      }
    }

    @Test func `A larger context makes room for more`() {
      let small = limit(Models.gemmaE2B, context: 4_096)
      let large = limit(Models.gemmaE2B, context: 16_384)
      #expect(small.isSetByContext && large.isSetByContext)
      #expect(small.duration < 120, "Gemma's audio is dear: 25 tokens a second")
      #expect(large.duration > 4 * 60)
    }

    @Test func `No longer than the model transcribes whole`() {
      let lfm3 = limit(Models.lfm3Audio, context: 32_768)
      #expect(lfm3 == .init(duration: 60, isSetByContext: false))
      #expect(limit(Models.gemmaE2B, context: 131_072).duration == 8 * 60)
    }

    @Test func `A Live Model writes into the audio's context`() {
      // Voxtral Realtime: 3,799 tokens for 300 s, text included.
      #expect(limit(Models.voxtral, context: 4_096).duration == 300)
      #expect(limit(Models.qwenASR, context: 4_096).duration < 200, "Room kept for the text")
    }

    @Test func `The vocabulary takes some of the context`() {
      let vocabulary = (1...40).map { "Term number \($0)" }
      let with = limit(Models.qwenASR, context: 4_096, vocabulary: vocabulary)
      #expect(with.duration < limit(Models.qwenASR, context: 4_096).duration)
    }

    @Test func `A context too small still records`() {
      #expect(limit(Models.gemmaE2B, context: 256).duration == 1)
    }

    @Test func `A family not tried is treated as the dearest`() {
      let untried = Models.make("nemotron_transcribe", id: "test/Nemotron:Q4_K_M")
      #expect(DictationModel.audioTokensPerSecond(untried) == 25)
      #expect(limit(untried, context: 131_072).isSetByContext, "Not tried for long either")
    }

    @Test func `The context is no more than the model was trained on`() {
      let short = Model(
        id: "test/Short:Q8_0", ctxWindow: 2_048, fileSize: 0, downloadUrl: URL(string: "file:///")!,
        scannedMediaInputs: .init(image: false, audio: true), scannedAudioProjector: "qwen3a")
      #expect(short.servedContext == 2_048)
      #expect(Models.qwenASR.servedContext == 4_096, "Unprofiled models get 4k")
    }
  }
}

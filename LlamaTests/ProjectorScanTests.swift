import Foundation
import Testing

@testable import Llama

extension AppTests {
  /// The cache scan reads what a projector takes once, and gets every family
  /// dictation knows right from it. On a cache of the test's own, with GGUF
  /// headers and nothing else in the files.
  final class ProjectorScanTests {
    private let cache = FileManager.default.temporaryDirectory
      .appendingPathComponent("llama-tests-\(UUID().uuidString)")

    init() throws {
      try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
    }

    deinit {
      try? FileManager.default.removeItem(at: cache)
    }

    private enum Value {
      case bool(Bool)
      case string(String)
      case uint32(UInt32)
    }

    /// A GGUF v3 header with `values` and no tensors.
    private static func gguf(_ values: [(String, Value)]) -> Data {
      var data = Data()
      func int<T: FixedWidthInteger>(_ value: T) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
      }
      func string(_ value: String) {
        int(UInt64(value.utf8.count))
        data.append(Data(value.utf8))
      }
      data.append(Data("GGUF".utf8))
      int(UInt32(3))
      int(UInt64(0))
      int(UInt64(values.count))
      for (key, value) in values {
        string(key)
        switch value {
        case .bool(let bool):
          int(UInt32(7))
          int(UInt8(bool ? 1 : 0))
        case .string(let text):
          int(UInt32(8))
          string(text)
        case .uint32(let number):
          int(UInt32(4))
          int(number)
        }
      }
      return data
    }

    private func install(_ repo: String, projector: Data) throws {
      let snapshot = cache.appendingPathComponent("models--test--\(repo)/snapshots/0")
      try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
      let main = Self.gguf([
        ("general.architecture", .string("test")), ("test.context_length", .uint32(4096)),
      ])
      try main.write(to: snapshot.appendingPathComponent("\(repo)-Q4_K_M.gguf"))
      try projector.write(to: snapshot.appendingPathComponent("mmproj-F16.gguf"))
    }

    private func projector(vision: Bool, audio: String?, namespaced: Bool = true) -> Data {
      var values: [(String, Value)] = [
        ("clip.has_vision_encoder", .bool(vision)), ("clip.has_audio_encoder", .bool(audio != nil)),
      ]
      if let audio {
        values.append((namespaced ? "clip.audio.projector_type" : "clip.projector_type", .string(audio)))
      }
      if vision { values.append(("clip.vision.projector_type", .string("vision"))) }
      return Self.gguf(values)
    }

    @Test func families() throws {
      try install("LFM3-Audio", projector: projector(vision: false, audio: "lfm3a", namespaced: false))
      try install("Gemma-E2B", projector: projector(vision: true, audio: "gemma4a"))
      try install("Gemma-12B", projector: projector(vision: true, audio: "gemma4ua"))
      try install("Voxtral", projector: projector(vision: false, audio: "voxtral_rt", namespaced: false))
      try install("Qwen3-ASR", projector: projector(vision: false, audio: "qwen3a", namespaced: false))
      try install("Qwen3-Omni", projector: projector(vision: true, audio: "qwen3a"))
      try install("Granite", projector: projector(vision: false, audio: "granite_speech", namespaced: false))
      try install("Cohere", projector: projector(vision: false, audio: "cohere_asr_v2", namespaced: false))
      try install("Vision", projector: projector(vision: true, audio: nil))
      try install("Unreadable", projector: Data("not a GGUF".utf8))

      let models = Dictionary(
        uniqueKeysWithValues: HFCache.scanForSideloaded(cacheDir: cache).map {
          (String($0.entry.id.split(separator: "/")[1].split(separator: ":")[0]), $0.entry)
        })
      #expect(models.count == 10)

      func check(
        _ repo: String, audio: String?, image: Bool, hasAudio: Bool, route: DictationModel.Route?,
        kind: ModelKind = .chat, fileID: String = #fileID, filePath: String = #filePath,
        line: Int = #line, column: Int = #column
      ) {
        let location = SourceLocation(fileID: fileID, filePath: filePath, line: line, column: column)
        guard let model = models[repo] else {
          Issue.record("\(repo) missing", sourceLocation: location)
          return
        }
        #expect(model.scannedAudioProjector == audio, "\(repo)", sourceLocation: location)
        #expect(model.scannedMediaInputs?.image == image, "\(repo)", sourceLocation: location)
        #expect(model.scannedMediaInputs?.audio == hasAudio, "\(repo)", sourceLocation: location)
        #expect(DictationModel.route(for: model) == route, "\(repo)", sourceLocation: location)
        #expect(model.kind == kind, "\(repo)", sourceLocation: location)
      }
      check("LFM3-Audio", audio: "lfm3a", image: false, hasAudio: true, route: .batch)
      check("Gemma-E2B", audio: "gemma4a", image: true, hasAudio: true, route: .prompted)
      check("Gemma-12B", audio: "gemma4ua", image: true, hasAudio: true, route: .prompted)
      check(
        "Voxtral", audio: "voxtral_rt", image: false, hasAudio: true, route: .live,
        kind: .transcription)
      check("Qwen3-ASR", audio: "qwen3a", image: false, hasAudio: true, route: .batch)
      // Sees images too, so it's the chat model and not the ASR one.
      check("Qwen3-Omni", audio: "qwen3a", image: true, hasAudio: true, route: nil)
      check("Granite", audio: "granite_speech", image: false, hasAudio: true, route: .batch)
      check("Cohere", audio: "cohere_asr_v2", image: false, hasAudio: true, route: .batch)
      check("Vision", audio: nil, image: true, hasAudio: false, route: nil)
      // A header that can't be read is taken for images, as before.
      check("Unreadable", audio: nil, image: true, hasAudio: false, route: nil)
    }
  }
}

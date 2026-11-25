import AVFoundation
import os.log

/// Records the system's default microphone as 16 kHz mono PCM16.
///
/// Main-actor state, with the audio thread's work confined to the tap block:
/// it converts each buffer and hands it to the main actor in order.
@MainActor
final class AudioRecorder {
  enum RecorderError: LocalizedError {
    case noMicrophone

    var errorDescription: String? { "No microphone available" }
  }

  /// Called on the main actor with each chunk as it's recorded.
  var onChunk: (([Int16]) -> Void)?
  /// Called when recording can't go on -- the microphone was unplugged with no
  /// other to fall back to. What was recorded so far is kept.
  var onFailure: ((Error) -> Void)?

  private let logger = Logger(subsystem: Logging.subsystem, category: "AudioRecorder")
  private var engine: AVAudioEngine?
  private var configObserver: NSObjectProtocol?
  private(set) var recording = Recording()

  func start() throws {
    recording = Recording()
    try startEngine()
  }

  /// Stops recording and returns what was captured. Audio arrives in buffers
  /// of about 100 ms, and the one being filled is dropped -- callers let the
  /// recorder run a moment past the end (`DictationController.tail`).
  func stop() -> Recording {
    stopEngine()
    return recording
  }

  private func startEngine() throws {
    let engine = AVAudioEngine()
    let input = engine.inputNode
    let inputFormat = input.outputFormat(forBus: 0)
    // With no input device the node reports an empty format, and installing a
    // tap with it raises an exception rather than an error.
    guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
      let outputFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16, sampleRate: Double(Recording.sampleRate), channels: 1,
        interleaved: true),
      let converter = AVAudioConverter(from: inputFormat, to: outputFormat)
    else { throw RecorderError.noMicrophone }

    input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
      guard let samples = Self.convert(buffer, with: converter, to: outputFormat) else { return }
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          // A chunk still in flight when its engine stopped belongs to a
          // recording that has already been handed over.
          guard let self, self.engine === engine else { return }
          self.recording.samples.append(contentsOf: samples)
          self.onChunk?(samples)
        }
      }
    }

    engine.prepare()
    do {
      try engine.start()
    } catch {
      input.removeTap(onBus: 0)
      throw error
    }
    self.engine = engine

    // Posted when the device or its format changes, including routinely: a
    // Bluetooth headset switches profile as its microphone comes on. Carry on
    // with whatever the input is now, and only give up if there isn't one.
    configObserver = NotificationCenter.default.addObserver(
      forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.restartEngine() }
    }
  }

  private func restartEngine() {
    logger.info("Audio input changed while recording, restarting")
    stopEngine()
    do {
      try startEngine()
    } catch {
      logger.error("Could not resume recording: \(error.localizedDescription, privacy: .public)")
      onFailure?(error)
    }
  }

  private func stopEngine() {
    if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
    configObserver = nil
    engine?.inputNode.removeTap(onBus: 0)
    engine?.stop()
    engine = nil
  }

  /// Converts one tap buffer. Runs on the audio thread; the converter carries
  /// the resampler's state between buffers, so it must be the same one for a
  /// whole recording.
  nonisolated private static func convert(
    _ buffer: AVAudioPCMBuffer, with converter: AVAudioConverter, to format: AVAudioFormat
  ) -> [Int16]? {
    let ratio = format.sampleRate / buffer.format.sampleRate
    let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
    guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
      return nil
    }
    var isConsumed = false
    var error: NSError?
    converter.convert(to: output, error: &error) { _, status in
      if isConsumed {
        status.pointee = .noDataNow
        return nil
      }
      isConsumed = true
      status.pointee = .haveData
      return buffer
    }
    guard error == nil, let channel = output.int16ChannelData?[0] else { return nil }
    return Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
  }
}

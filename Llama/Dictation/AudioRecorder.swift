import AVFoundation
import CoreAudio
import os.log

/// Records the system's default microphone as 16 kHz mono PCM16.
///
/// Main-actor state, with the audio thread's work confined to the tap block:
/// it converts each buffer and hands it to the main actor in order.
@MainActor
class AudioRecorder {
  enum RecorderError: LocalizedError {
    case noMicrophone

    var errorDescription: String? { "No microphone available" }
  }

  /// Called on the main actor with each chunk as it's recorded, once the
  /// microphone hears: nothing from before it opened.
  var onChunk: (([Int16]) -> Void)?
  /// Called when recording can't go on -- the microphone was unplugged with no
  /// other to fall back to. What was recorded so far is kept.
  var onFailure: ((Error) -> Void)?

  private let logger = Logger(subsystem: Logging.subsystem, category: "AudioRecorder")
  private var engine: AVAudioEngine?
  private var configObserver: NSObjectProtocol?
  private(set) var recording = Recording()
  private(set) var isLive = false
  /// Follows a Bluetooth microphone as it opens. Nil with any other, which
  /// hears from its first buffer.
  private var opening: MicrophoneOpening?
  private(set) var inputName: String?
  /// How many samples have gone to `onChunk`, or been held back from it.
  private var handedOver = 0

  var permission: AVAuthorizationStatus { AVCaptureDevice.authorizationStatus(for: .audio) }

  func start() throws {
    reset(isBluetooth: Self.isInputBluetooth)
    try startEngine()
  }

  func reset(isBluetooth: Bool) {
    recording = Recording()
    isLive = false
    handedOver = 0
    opening = isBluetooth ? MicrophoneOpening() : nil
  }

  /// Stops recording and hands over what was captured, keeping none of it.
  /// Audio arrives in buffers of about 100 ms, and the one being filled is
  /// dropped -- callers let the recorder run a moment past the end
  /// (`DictationController.tail`).
  func stop() -> Recording {
    stopEngine()
    defer { recording = Recording() }
    return recording
  }

  /// Hands over what's been heard up to `end`, an index into
  /// `recording.samples`, and keeps recording the rest: a piece of a long
  /// dictation, which leaves the recorder holding only what's still to send.
  /// Once the microphone hears, as `openedAt` is settled then.
  func takePiece(upTo end: Int) -> Recording {
    let end = min(max(end, recording.openedAt), recording.samples.count)
    let piece = Recording(samples: Array(recording.samples[recording.openedAt..<end]))
    recording.samples.removeSubrange(0..<end)
    recording.openedAt = 0
    handedOver = max(handedOver - end, 0)
    return piece
  }

  private static var defaultInput: AudioObjectID? {
    var device = AudioObjectID(kAudioObjectUnknown)
    guard
      read(
        kAudioHardwarePropertyDefaultInputDevice,
        of: AudioObjectID(kAudioObjectSystemObject), into: &device)
    else { return nil }
    return device
  }

  private static var defaultInputName: String? {
    guard let device = defaultInput else { return nil }
    var name: Unmanaged<CFString>?
    guard read(kAudioObjectPropertyName, of: device, into: &name) else { return nil }
    return name?.takeRetainedValue() as String?
  }

  private static var isInputBluetooth: Bool {
    var transport = UInt32(0)
    guard let device = defaultInput,
      read(kAudioDevicePropertyTransportType, of: device, into: &transport)
    else { return false }
    return [kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE]
      .contains(transport)
  }

  private static func read<Value>(
    _ selector: AudioObjectPropertySelector, of object: AudioObjectID, into value: inout Value
  ) -> Bool {
    var address = AudioObjectPropertyAddress(
      mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
    var size = UInt32(MemoryLayout<Value>.size)
    return withUnsafeMutablePointer(to: &value) {
      AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0) == noErr
    }
  }

  private func startEngine() throws {
    let engine = AVAudioEngine()
    let input = engine.inputNode
    let inputFormat = input.outputFormat(forBus: 0)
    // With no input device the node reports an empty format, and installing a
    // tap with it raises an exception rather than an error.
    guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
      let monoFormat = AVAudioFormat(
        standardFormatWithSampleRate: inputFormat.sampleRate, channels: 1),
      let outputFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16, sampleRate: Double(Recording.sampleRate), channels: 1,
        interleaved: true),
      let converter = AVAudioConverter(from: monoFormat, to: outputFormat)
    else { throw RecorderError.noMicrophone }

    input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
      guard let mono = Self.mixedDown(buffer, to: monoFormat),
        let samples = Self.convert(mono, with: converter, to: outputFormat)
      else { return }
      let levels = Self.levels(of: mono)
      let duration = Double(mono.frameLength) / mono.format.sampleRate
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          // A chunk still in flight when its engine stopped belongs to a
          // recording that has already been handed over.
          guard let self, self.engine === engine else { return }
          self.receive(samples, levels: levels, duration: duration)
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
    inputName = Self.defaultInputName

    // Posted when the device or its format changes, including routinely: a
    // Bluetooth headset switches profile as its microphone comes on. Carry on
    // with whatever the input is now, and only give up if there isn't one.
    configObserver = NotificationCenter.default.addObserver(
      forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.restartEngine() }
    }

    // Starting blocks for a while, which is also when a headset switches
    // profile: a change during that time stopped the engine before anyone was
    // listening.
    if !engine.isRunning {
      DispatchQueue.main.async { [weak self] in
        MainActor.assumeIsolated {
          guard let self, self.engine === engine else { return }
          self.restartEngine()
        }
      }
    }
  }

  func receive(_ samples: [Int16], levels: [Float], duration: TimeInterval) {
    // The recording keeps it all; what's before the opening is left out
    // wherever it's listened to (see `Recording.openedAt`).
    recording.samples.append(contentsOf: samples)
    if !isLive {
      opening?.hear(levels, interval: Self.levelInterval, duration: duration)
      if let opening, let openedAt = opening.openedAt {
        recording.openedAt = min(
          Int((openedAt * Double(Recording.sampleRate)).rounded()), recording.samples.count)
      } else if opening != nil {
        recording.openedAt = recording.samples.count
      }
      isLive = opening?.isOpen ?? true
    }
    guard isLive else { return }
    let start = max(handedOver, recording.openedAt)
    handedOver = recording.samples.count
    if start < handedOver { onChunk?(Array(recording.samples[start...])) }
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

  private nonisolated static let levelInterval: TimeInterval = 0.025

  /// All of a buffer's channels as one. `AVAudioConverter` doesn't mix: from
  /// stereo it keeps the first channel, and from more it makes silence. A sum
  /// and not an average, which would fade out the one microphone plugged into
  /// an interface with many inputs.
  nonisolated private static func mixedDown(
    _ buffer: AVAudioPCMBuffer, to format: AVAudioFormat
  ) -> AVAudioPCMBuffer? {
    let channelCount = Int(buffer.format.channelCount)
    guard channelCount > 1 else { return buffer }
    guard let channels = buffer.floatChannelData,
      let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: buffer.frameLength),
      let mix = output.floatChannelData?[0]
    else { return nil }
    output.frameLength = buffer.frameLength
    for frame in 0..<Int(buffer.frameLength) {
      var sum: Float = 0
      for channel in 0..<channelCount { sum += channels[channel][frame * buffer.stride] }
      mix[frame] = min(max(sum, -1), 1)
    }
    return output
  }

  /// From the buffer as it comes: PCM16 rounds away the difference
  /// `MicrophoneOpening` goes by.
  nonisolated private static func levels(of buffer: AVAudioPCMBuffer) -> [Float] {
    let size = Int(buffer.format.sampleRate * levelInterval)
    let count = Int(buffer.frameLength)
    guard size > 0, let channel = buffer.floatChannelData?[0] else { return [] }
    return stride(from: 0, to: count, by: size).map { start in
      let end = min(start + size, count)
      var sum: Float = 0
      for index in start..<end { sum += channel[index] * channel[index] }
      return (sum / Float(end - start)).squareRoot()
    }
  }

  /// The converter carries the resampler's state between buffers, so it must
  /// be the same one for a whole recording.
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

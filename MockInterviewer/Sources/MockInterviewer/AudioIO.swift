import AVFoundation
import Foundation
import MockInterviewerCore

enum AudioIOError: LocalizedError {
    case noInputDevice
    case converterUnavailable
    case microphoneDenied

    var errorDescription: String? {
        switch self {
        case .noInputDevice: "No microphone input is available."
        case .converterUnavailable: "The microphone format could not be converted to 24 kHz."
        case .microphoneDenied:
            "Microphone access is off. Enable Mock Interviewer in System Settings → Privacy & Security → Microphone."
        }
    }
}

enum MicrophonePermission {
    static func request() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }
}

/// AVAudioEngine input adapter: converts the default input to 24 kHz mono
/// PCM16 and delivers it on the main queue. Lifecycle decisions live in
/// `MicrophoneController` (core, tested offline).
private final class AVCaptureEngineAdapter: CaptureEngine {
    var onSamples: ((Data, Float) -> Void)?

    let engine = AVAudioEngine()
    private let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: PCM16.sampleRate,
        channels: 1,
        interleaved: false
    )!
    private var tapInstalled = false

    func installTap() throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        // Validate everything before installing, so a throw leaves no tap.
        guard format.sampleRate > 0, format.channelCount > 0 else { throw AudioIOError.noInputDevice }
        guard let converter = AVAudioConverter(from: format, to: targetFormat) else {
            throw AudioIOError.converterUnavailable
        }
        converter.downmix = true
        let frames = AVAudioFrameCount(format.sampleRate / 10) // ~100 ms chunks
        let targetFormat = targetFormat
        input.installTap(onBus: 0, bufferSize: frames, format: format) { [weak self] buffer, _ in
            guard let (data, level) = Self.convert(buffer, converter: converter, to: targetFormat) else { return }
            DispatchQueue.main.async { self?.onSamples?(data, level) }
        }
        tapInstalled = true
    }

    func removeTap() {
        guard tapInstalled else { return }
        engine.inputNode.removeTap(onBus: 0)
        tapInstalled = false
    }

    func startEngine() throws {
        engine.prepare()
        try engine.start()
    }

    func stopEngine() {
        engine.stop()
    }

    private static func convert(
        _ buffer: AVAudioPCMBuffer,
        converter: AVAudioConverter,
        to targetFormat: AVAudioFormat
    ) -> (Data, Float)? {
        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return nil }
        var supplied = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, output.frameLength > 0, let channel = output.floatChannelData?[0] else { return nil }
        let samples = Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
        return (PCM16.encode(samples), PCM16.rmsLevel(samples))
    }
}

/// Microphone on its own engine. Audio and failures arrive on the main queue.
final class MicrophoneCapture {
    var onAudio: ((Data, Float) -> Void)?
    /// Called when the input could not be restarted; capture is stopped.
    var onFailure: ((String) -> Void)? {
        didSet { controller.onFailure = onFailure }
    }

    private let adapter = AVCaptureEngineAdapter()
    private let controller: MicrophoneController
    private var configurationObserver: NSObjectProtocol?

    init() {
        controller = MicrophoneController(engine: adapter)
        adapter.onSamples = { [weak self] data, level in
            guard let self, self.controller.isRunning else { return }
            self.onAudio?(data, level)
        }
    }

    func start() throws {
        try controller.start()
        guard configurationObserver == nil else { return }
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: adapter.engine,
            queue: .main
        ) { [weak self] _ in
            self?.controller.handleConfigurationChange()
        }
    }

    func stop() {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
        }
        configurationObserver = nil
        controller.stop()
    }
}

/// AVAudioEngine output adapter on the default output device.
private final class AVPlaybackEngineAdapter: PlaybackEngine {
    let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: PCM16.sampleRate,
        channels: 1,
        interleaved: false
    )!

    init() {
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
    }

    var isEngineRunning: Bool { engine.isRunning }
    var isPlayerPlaying: Bool { player.isPlaying }
    var outputLatencyMilliseconds: Int { Int((engine.outputNode.presentationLatency * 1_000).rounded()) }

    func startEngine() throws {
        engine.prepare()
        try engine.start()
    }

    func stopEngine() { engine.stop() }

    func playPlayer() {
        guard engine.isRunning else { return }
        player.play()
    }

    func stopPlayer() { player.stop() }

    func schedule(_ samples: [Float], completion: @escaping () -> Void) {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0]
        else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in
            DispatchQueue.main.async(execute: completion)
        }
    }
}

/// Plays interviewer audio through the normal macOS default output device on
/// its own engine, so any system-audio capture (such as PermanentUnderclass)
/// hears it like audio from any other app. Callbacks arrive on the main queue.
final class SpeakerPlayback {
    var onDrained: (() -> Void)? { didSet { controller.onDrained = onDrained } }
    var onPlaybackStarted: ((Int) -> Void)? { didSet { controller.onPlaybackStarted = onPlaybackStarted } }
    var onFailure: ((String) -> Void)? { didSet { controller.onFailure = onFailure } }

    private let adapter = AVPlaybackEngineAdapter()
    private let controller: SpeakerPlaybackController
    private var configurationObserver: NSObjectProtocol?

    init() {
        controller = SpeakerPlaybackController(engine: adapter)
    }

    func start() throws {
        try controller.start()
        guard configurationObserver == nil else { return }
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: adapter.engine,
            queue: .main
        ) { [weak self] _ in
            self?.controller.handleConfigurationChange()
        }
    }

    func enqueue(_ data: Data, itemID: String) {
        controller.enqueue(data, itemID: itemID)
    }

    @discardableResult
    func stopAll(itemID: String?) -> Int {
        controller.stopAll(itemID: itemID)
    }

    func shutdown() {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
        }
        configurationObserver = nil
        controller.shutdown()
    }
}

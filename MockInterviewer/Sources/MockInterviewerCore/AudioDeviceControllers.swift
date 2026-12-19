import Foundation

// Device-independent lifecycle logic for the speaker and microphone. The app
// supplies thin AVAudioEngine adapters; tests supply fakes, so start, stop,
// restart and failure paths are verified offline without audio hardware.

/// Operations the speaker controller needs from an audio engine + player.
public protocol PlaybackEngine: AnyObject {
    var isEngineRunning: Bool { get }
    var isPlayerPlaying: Bool { get }
    /// Output presentation latency of the current device, in milliseconds.
    var outputLatencyMilliseconds: Int { get }
    func startEngine() throws
    func stopEngine()
    /// Starts the player node. Must only be called on a running engine.
    func playPlayer()
    func stopPlayer()
    /// Schedules 24 kHz mono samples. `completion` runs on the main queue
    /// after the buffer has been played back.
    func schedule(_ samples: [Float], completion: @escaping () -> Void)
}

/// Speaker lifecycle: queueing, drain detection, interruption, device restart.
public final class SpeakerPlaybackController {
    public var onDrained: (() -> Void)?
    /// Called when a buffer is queued on an idle player, with the device's
    /// reported output latency (an estimate of when audio becomes audible).
    public var onPlaybackStarted: ((Int) -> Void)?
    /// Called when output could not be restarted. Playback is already stopped.
    public var onFailure: ((String) -> Void)?

    public private(set) var isRunning = false
    private let engine: PlaybackEngine
    private var pendingBuffers = 0
    private var generation = 0
    private var playedMilliseconds: [String: Int] = [:]

    public init(engine: PlaybackEngine) {
        self.engine = engine
    }

    public func start() throws {
        guard !isRunning else { return }
        try engine.startEngine()
        engine.playPlayer()
        isRunning = true
    }

    public func enqueue(_ data: Data, itemID: String) {
        // Never touch the player unless the engine is actually running.
        guard isRunning, engine.isEngineRunning else { return }
        let samples = PCM16.decode(data)
        guard !samples.isEmpty else { return }
        let milliseconds = PCM16.milliseconds(forByteCount: data.count)
        let scheduledGeneration = generation
        let wasIdle = pendingBuffers == 0
        pendingBuffers += 1
        engine.schedule(samples) { [weak self] in
            guard let self, self.generation == scheduledGeneration else { return }
            self.playedMilliseconds[itemID, default: 0] += milliseconds
            self.pendingBuffers -= 1
            if self.pendingBuffers == 0 { self.onDrained?() }
        }
        if !engine.isPlayerPlaying { engine.playPlayer() }
        if wasIdle { onPlaybackStarted?(engine.outputLatencyMilliseconds) }
    }

    /// Stops output immediately, discards queued audio and returns how much
    /// of `itemID` was played. Does not restart the player; the next
    /// `enqueue` starts it again if the engine is running.
    @discardableResult
    public func stopAll(itemID: String?) -> Int {
        generation += 1
        pendingBuffers = 0
        engine.stopPlayer()
        let played = itemID.flatMap { playedMilliseconds[$0] } ?? 0
        playedMilliseconds.removeAll()
        return played
    }

    /// The output device changed and the engine stopped. Queued audio is lost.
    public func handleConfigurationChange() {
        guard isRunning else { return }
        let hadPending = pendingBuffers > 0
        generation += 1
        pendingBuffers = 0
        playedMilliseconds.removeAll()
        engine.stopPlayer()
        do {
            try engine.startEngine()
        } catch {
            shutdown()
            onFailure?(
                "The speaker output could not be restarted after an output device change "
                    + "(\(SecretRedactor.redact(error.localizedDescription)))."
            )
            return
        }
        engine.playPlayer()
        // Report the interrupted turn as finished so it cannot hang.
        if hadPending { onDrained?() }
    }

    public func shutdown() {
        guard isRunning else { return }
        isRunning = false
        stopAll(itemID: nil)
        engine.stopEngine()
    }
}

/// Operations the microphone controller needs from an input engine.
public protocol CaptureEngine: AnyObject {
    /// Validates the input format and installs the tap. Must not leave a tap
    /// installed when it throws.
    func installTap() throws
    /// Removes the tap if installed. Safe to call when none is installed.
    func removeTap()
    func startEngine() throws
    func stopEngine()
}

/// Microphone lifecycle: start, stop, and restart after device changes.
public final class MicrophoneController {
    /// Called when the input could not be restarted. Capture is stopped.
    public var onFailure: ((String) -> Void)?
    public private(set) var isRunning = false
    private let engine: CaptureEngine

    public init(engine: CaptureEngine) {
        self.engine = engine
    }

    public func start() throws {
        guard !isRunning else { return }
        try startCapture()
        isRunning = true
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        engine.removeTap()
        engine.stopEngine()
    }

    /// The input device changed: rebuild the tap for the new format.
    public func handleConfigurationChange() {
        guard isRunning else { return }
        engine.removeTap()
        engine.stopEngine()
        do {
            try startCapture()
        } catch {
            isRunning = false
            onFailure?(
                "The microphone could not be restarted after an input device change "
                    + "(\(SecretRedactor.redact(error.localizedDescription)))."
            )
        }
    }

    /// Installs the tap and starts the engine; on a start failure the
    /// partially installed tap is removed and the engine stopped.
    private func startCapture() throws {
        try engine.installTap()
        do {
            try engine.startEngine()
        } catch {
            engine.removeTap()
            engine.stopEngine()
            throw error
        }
    }
}

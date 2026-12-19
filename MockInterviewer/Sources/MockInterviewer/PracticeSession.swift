import Foundation
import MockInterviewerCore
import OSLog

private let logger = Logger(subsystem: AppNamespace.bundleIdentifier, category: "session")

/// Owns one practice run: provider connection, audio devices, timers, and the
/// deterministic turn controller. Everything is in memory and discarded when
/// the run is closed; nothing is persisted.
@MainActor
final class PracticeSession: ObservableObject {
    @Published private(set) var phase: InterviewPhase = .idle
    @Published private(set) var elapsedSeconds = 0
    @Published private(set) var micLevel: Float = 0
    @Published private(set) var notice: String?
    @Published private(set) var feedback: FeedbackState = .notRequested
    @Published private(set) var canRequestFeedback = false
    @Published private(set) var transcript: [TranscriptEntry] = []
    @Published private(set) var timeline: [TimelineEvent] = []
    @Published private(set) var isWrapUpPending = false

    let plannedDurationSeconds: Int

    private let controller: InterviewTurnController
    private let provider: InterviewVoiceProvider
    private let configuration: ProviderSessionConfiguration
    private let microphone = MicrophoneCapture()
    private let speaker = SpeakerPlayback()

    private var commandContinuation: AsyncStream<ProviderCommand>.Continuation?
    private var tasks: [Task<Void, Never>] = []
    private var timerTasks: [Task<Void, Never>] = []
    private var tickTimer: Timer?
    private var isStarting = false
    private var currentAudioItemID: String?
    private var isShutDown = false

    init(
        provider: InterviewVoiceProvider,
        configuration: ProviderSessionConfiguration,
        plannedDurationSeconds: Int,
        echoTailMilliseconds: Int
    ) {
        self.provider = provider
        self.configuration = configuration
        self.plannedDurationSeconds = plannedDurationSeconds
        self.controller = InterviewTurnController(
            turnMode: configuration.turnMode,
            plannedDurationSeconds: plannedDurationSeconds,
            timing: TurnTiming(echoTailMilliseconds: echoTailMilliseconds)
        )
    }

    // MARK: - Lifecycle

    func start() async {
        guard !isShutDown, !isStarting, controller.phase == .idle else { return }
        isStarting = true
        defer { isStarting = false }

        let granted = await MicrophonePermission.request()
        // End or Close may have happened while the permission prompt was open.
        guard !isShutDown, controller.phase == .idle else { return }
        guard granted else {
            dispatch(.audioDeviceFailed(AudioIOError.microphoneDenied.localizedDescription))
            return
        }

        speaker.onDrained = { [weak self] in self?.dispatch(.playbackDrained) }
        speaker.onPlaybackStarted = { [weak self] latency in
            self?.dispatch(.playbackStarted(outputLatencyMilliseconds: latency))
        }
        speaker.onFailure = { [weak self] message in self?.dispatch(.audioDeviceFailed(message)) }
        microphone.onFailure = { [weak self] message in self?.dispatch(.audioDeviceFailed(message)) }
        microphone.onAudio = { [weak self] data, level in
            guard let self else { return }
            self.micLevel = level
            self.dispatch(.micAudio(data))
        }
        do {
            try speaker.start()
            try microphone.start()
        } catch {
            dispatch(.audioDeviceFailed(error.localizedDescription))
            return
        }

        startCommandPump()
        startEventLoop()
        dispatch(.start)
        tickTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.dispatch(.tick) }
        }

        do {
            try await provider.connect(configuration: configuration)
        } catch {
            // Ignore if the practice was ended or closed while connecting;
            // the provider has already closed its transport.
            guard !isShutDown, controller.phase == .connecting else { return }
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            dispatch(.provider(.error(ProviderErrorInfo(code: "connect_failed", message: message))))
        }
    }

    func finishAnswer() {
        notice = nil
        dispatch(.finishAnswer)
    }
    func endPractice() { dispatch(.endPractice) }
    func requestFeedback() { dispatch(.requestFeedback) }

    /// Releases devices, timers, and the network connection. Idempotent.
    func shutdown() {
        guard !isShutDown else { return }
        isShutDown = true
        stopLocalResources()
        commandContinuation?.finish()
        commandContinuation = nil
        for task in tasks { task.cancel() }
        tasks.removeAll()
        let provider = provider
        Task.detached { await provider.close() }
        logger.info("Practice session shut down")
    }

    /// Stops mic, speaker, the tick timer and pending turn timers.
    private func stopLocalResources() {
        tickTimer?.invalidate()
        tickTimer = nil
        microphone.onAudio = nil
        microphone.onFailure = nil
        microphone.stop()
        speaker.onDrained = nil
        speaker.onPlaybackStarted = nil
        speaker.onFailure = nil
        speaker.shutdown()
        for task in timerTasks { task.cancel() }
        timerTasks.removeAll()
        micLevel = 0
    }

    // MARK: - Controller plumbing

    private func dispatch(_ input: ControllerInput) {
        guard !isShutDown else { return }
        if case .provider(.audioDelta(_, let itemID, _)) = input {
            currentAudioItemID = itemID
        }
        let actions = controller.handle(input)
        for action in actions { perform(action) }
        guard !isShutDown else { return }
        publish()
        applyResourcePolicy()
    }

    /// Releases whatever the current phase no longer needs. While reviewing,
    /// only the connection may stay open (for optional feedback).
    private func applyResourcePolicy() {
        let required = SessionResources.required(phase: controller.phase, isConnectionOpen: controller.isConnectionOpen)
        switch controller.phase {
        case .ended, .failed:
            if !required.microphone && !required.speaker && !required.tickTimer {
                stopLocalResources()
            }
            if !required.connection { shutdown() }
        default:
            break
        }
    }

    private func perform(_ action: ControllerAction) {
        switch action {
        case .send(let command):
            commandContinuation?.yield(command)
        case .play(let audio):
            speaker.enqueue(audio, itemID: currentAudioItemID ?? "")
        case .stopPlayback(let itemID):
            let played = speaker.stopAll(itemID: itemID)
            if let itemID {
                dispatch(.playbackInterrupted(itemID: itemID, playedMilliseconds: played))
            }
        case .schedule(let kind, let token, let milliseconds):
            let task = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(milliseconds) * 1_000_000)
                guard !Task.isCancelled else { return }
                self?.dispatch(.timerFired(kind, token: token))
            }
            timerTasks.removeAll { $0.isCancelled }
            timerTasks.append(task)
        case .closeProvider:
            let provider = provider
            Task.detached { await provider.close() }
        case .notice(let message):
            notice = SecretRedactor.redact(message)
        }
    }

    private func publish() {
        phase = controller.phase
        elapsedSeconds = controller.elapsedSeconds
        feedback = controller.feedback
        canRequestFeedback = controller.canRequestFeedback
        transcript = controller.transcript
        timeline = controller.timeline
        isWrapUpPending = controller.isWrapUpPending
    }

    /// Sends commands strictly in order (commit must precede response.create).
    private func startCommandPump() {
        let (stream, continuation) = AsyncStream<ProviderCommand>.makeStream(bufferingPolicy: .unbounded)
        commandContinuation = continuation
        let provider = provider
        let task = Task { [weak self] in
            for await command in stream {
                do {
                    try await provider.send(command)
                } catch {
                    let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    await MainActor.run {
                        self?.dispatch(.provider(.closed(reason: message)))
                    }
                    return
                }
            }
        }
        tasks.append(task)
    }

    private func startEventLoop() {
        let events = provider.events
        let task = Task { @MainActor [weak self] in
            for await event in events {
                guard let self else { return }
                self.dispatch(.provider(event))
            }
        }
        tasks.append(task)
    }
}

import Foundation

public enum EndReason: Equatable, Sendable {
    case user
    case timeUp
}

public enum InterviewPhase: Equatable, Sendable {
    case idle
    case connecting
    /// A question was requested; waiting for the interviewer's first audio.
    case interviewerThinking
    case interviewerSpeaking
    /// Interviewer audio finished; the mic stays gated for a short tail so the
    /// speaker's echo is not sent back as the candidate's answer.
    case echoSettling
    /// The mic is open and the candidate is answering.
    case listening
    case ended(EndReason)
    case failed(String)

    public var isActivePractice: Bool {
        switch self {
        case .connecting, .interviewerThinking, .interviewerSpeaking, .echoSettling, .listening: true
        case .idle, .ended, .failed: false
        }
    }
}

public enum TimerKind: String, Equatable, Sendable {
    case connectTimeout
    case echoTail
    case patience
}

public enum FeedbackState: Equatable, Sendable {
    case notRequested
    case requested
    case ready(String)
    case failed(String)
}

public struct TranscriptEntry: Equatable, Sendable, Identifiable {
    public enum Speaker: String, Equatable, Sendable {
        case interviewer
        case candidate
    }

    public var id: String { itemID }
    public var speaker: Speaker
    public var itemID: String
    public var text: String
    public var interrupted: Bool
}

public struct TimelineEvent: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case sessionReady = "Session ready"
        case questionRequested = "Interviewer turn requested"
        /// First audio bytes arrived from the provider. Not yet audible.
        case firstProviderAudioReceived = "First interviewer audio received from provider (not yet audible)"
        /// Estimated: time the first buffer was queued on an idle player plus
        /// the output device's reported presentation latency.
        case interviewerAudioReachedOutput = "Interviewer audio reached output device (estimated)"
        /// The player reported that the last queued buffer finished playing.
        case interviewerAudioFinished = "Interviewer audio finished playing (player-reported)"
        case interviewerInterrupted = "Interviewer interrupted by candidate"
        case listeningStarted = "Mic opened for answer"
        case answerFinishedManually = "Answer finished (Space/button)"
        case answerFinishedAutomatically = "Answer finished (auto)"
        case timeUp = "Time up — wrap-up pending"
        case audioDeviceFailed = "Audio device failure"
        case ended = "Practice ended"
    }

    public var kind: Kind
    public var at: Date
}

public enum ControllerInput: Equatable, Sendable {
    case start
    case provider(ProviderEvent)
    /// 24 kHz mono PCM16 from the microphone.
    case micAudio(Data)
    /// Space or the Finish button.
    case finishAnswer
    case endPractice
    case requestFeedback
    /// All scheduled interviewer audio has been played by the speaker.
    case playbackDrained
    /// Playback was stopped early; reports how much of the item was heard.
    case playbackInterrupted(itemID: String, playedMilliseconds: Int)
    /// The first buffer of an interviewer turn was queued on an idle player.
    /// The event is recorded at now + the device's output latency.
    case playbackStarted(outputLatencyMilliseconds: Int)
    /// The microphone or speaker could not be (re)started.
    case audioDeviceFailed(String)
    case timerFired(TimerKind, token: Int)
    case tick
}

public enum ControllerAction: Equatable, Sendable {
    case send(ProviderCommand)
    case play(Data)
    /// Stop speaker output and discard queued audio. When `itemID` is set the
    /// owner must report `.playbackInterrupted` so the item can be truncated.
    case stopPlayback(itemID: String?)
    case schedule(TimerKind, token: Int, afterMilliseconds: Int)
    case closeProvider
    case notice(String)
}

public struct TurnTiming: Equatable, Sendable {
    public var connectTimeoutMilliseconds: Int
    public var echoTailMilliseconds: Int
    public var patienceMilliseconds: Int
    public var minimumCommitMilliseconds: Int
    /// After the planned duration, the session is force-ended once this much
    /// extra time has passed (protects cost and the 60 minute session cap).
    public var overrunGraceSeconds: Int

    public init(
        connectTimeoutMilliseconds: Int = 15_000,
        echoTailMilliseconds: Int = 600,
        patienceMilliseconds: Int = 2_000,
        minimumCommitMilliseconds: Int = 100,
        overrunGraceSeconds: Int = 180
    ) {
        self.connectTimeoutMilliseconds = connectTimeoutMilliseconds
        self.echoTailMilliseconds = echoTailMilliseconds
        self.patienceMilliseconds = patienceMilliseconds
        self.minimumCommitMilliseconds = minimumCommitMilliseconds
        self.overrunGraceSeconds = overrunGraceSeconds
    }
}

/// Deterministic turn-taking state machine. It owns no audio devices, timers
/// or sockets: inputs come from the app/provider, and actions are executed by
/// the owner. This keeps the core behavior testable offline.
public final class InterviewTurnController {
    private enum ResponsePurpose: Equatable {
        case question
        case wrapUp
        case feedback
    }

    public private(set) var phase: InterviewPhase = .idle {
        didSet {
            // Freeze the clock when practice stops so the review shows the
            // practice length, not time spent reading the review.
            if !phase.isActivePractice, stoppedAt == nil, startedAt != nil {
                stoppedAt = clock()
            }
        }
    }
    public private(set) var stoppedAt: Date?
    public private(set) var transcript: [TranscriptEntry] = []
    public private(set) var timeline: [TimelineEvent] = []
    public private(set) var feedback: FeedbackState = .notRequested
    public private(set) var startedAt: Date?
    public private(set) var isWrapUpPending = false
    public private(set) var isConnectionOpen = false
    public private(set) var responsesRequested = 0

    public let turnMode: TurnMode
    public let plannedDurationSeconds: Int
    public let timing: TurnTiming

    private let clock: () -> Date

    private var responseInFlight = false
    private var responsePurpose: ResponsePurpose = .question
    private var currentResponseID: String?
    private var currentResponseDone = false
    private var currentAudioItemID: String?
    private var cancelledResponseIDs: Set<String> = []
    private var interruptedItemIDs: Set<String> = []
    private var playbackQueueEmpty = true
    private var appendedMillisecondsSinceCommit = 0
    private var tokens: [TimerKind: Int] = [:]
    private var feedbackText = ""
    private var playbackStartRecorded = false

    public init(
        turnMode: TurnMode,
        plannedDurationSeconds: Int,
        timing: TurnTiming = TurnTiming(),
        clock: @escaping () -> Date = Date.init
    ) {
        self.turnMode = turnMode
        self.plannedDurationSeconds = plannedDurationSeconds
        self.timing = timing
        self.clock = clock
    }

    // MARK: - Derived state

    public var isMicOpen: Bool { phase == .listening }

    public var elapsedSeconds: Int {
        guard let startedAt else { return 0 }
        return max(0, Int((stoppedAt ?? clock()).timeIntervalSince(startedAt)))
    }

    public var canRequestFeedback: Bool {
        guard case .ended = phase else { return false }
        guard isConnectionOpen, !responseInFlight, cancelledResponseIDs.isEmpty else { return false }
        switch feedback {
        case .notRequested, .failed: return true
        case .requested, .ready: return false
        }
    }

    // MARK: - Input

    @discardableResult
    public func handle(_ input: ControllerInput) -> [ControllerAction] {
        var actions: [ControllerAction] = []
        switch input {
        case .start:
            guard phase == .idle else { break }
            phase = .connecting
            isConnectionOpen = true
            actions.append(schedule(.connectTimeout, after: timing.connectTimeoutMilliseconds))

        case .provider(let event):
            handleProvider(event, into: &actions)

        case .micAudio(let audio):
            // Echo gate: the mic is forwarded only while the candidate answers.
            guard phase == .listening, !audio.isEmpty else { break }
            appendedMillisecondsSinceCommit += PCM16.milliseconds(forByteCount: audio.count)
            actions.append(.send(.appendAudio(audio)))

        case .finishAnswer:
            handleFinish(into: &actions)

        case .endPractice:
            if phase == .idle {
                // Ended before the connection was started (e.g. while the
                // microphone permission prompt is open). `.start` is now ignored.
                phase = .ended(.user)
                record(.ended)
                break
            }
            guard phase.isActivePractice else { break }
            if phase == .connecting {
                phase = .ended(.user)
                record(.ended)
                actions.append(.closeProvider)
                isConnectionOpen = false
                break
            }
            end(.user, into: &actions)

        case .requestFeedback:
            guard canRequestFeedback else { break }
            feedback = .requested
            feedbackText = ""
            requestResponse(
                purpose: .feedback,
                request: ResponseRequest(output: .text, instructions: InterviewerBriefing.feedbackInstructions),
                into: &actions
            )

        case .playbackDrained:
            playbackQueueEmpty = true
            if phase == .interviewerSpeaking, currentResponseDone {
                finishInterviewerTurn(into: &actions)
            }

        case .playbackStarted(let latency):
            guard phase == .interviewerSpeaking, !playbackStartRecorded else { break }
            playbackStartRecorded = true
            timeline.append(TimelineEvent(
                kind: .interviewerAudioReachedOutput,
                at: clock().addingTimeInterval(Double(max(0, latency)) / 1_000)
            ))

        case .audioDeviceFailed(let message):
            guard phase == .idle || phase.isActivePractice else { break }
            if responseInFlight {
                actions.append(.send(.cancelResponse(responseID: currentResponseID)))
            }
            responseInFlight = false
            currentResponseID = nil
            actions.append(.stopPlayback(itemID: nil))
            invalidateAllTimers()
            record(.audioDeviceFailed)
            phase = .failed(
                "Audio device problem: \(SecretRedactor.redact(message)) "
                    + "Check the microphone and output in System Settings → Sound, then start a new practice."
            )
            if isConnectionOpen {
                actions.append(.closeProvider)
                isConnectionOpen = false
            }

        case .playbackInterrupted(let itemID, let played):
            guard isConnectionOpen else { break }
            actions.append(.send(.truncate(itemID: itemID, audioEndMilliseconds: played)))

        case .timerFired(let kind, let token):
            guard tokens[kind, default: 0] == token else { break }
            handleTimer(kind, into: &actions)

        case .tick:
            handleTick(into: &actions)
        }
        return actions
    }

    // MARK: - Provider events

    private func handleProvider(_ event: ProviderEvent, into actions: inout [ControllerAction]) {
        switch event {
        case .sessionReady:
            guard phase == .connecting else { break }
            invalidate(.connectTimeout)
            startedAt = clock()
            record(.sessionReady)
            requestInterviewerTurn(into: &actions)

        case .speechStarted:
            if phase == .listening {
                // The candidate resumed after a pause: keep waiting.
                invalidate(.patience)
            }

        case .speechStopped:
            break

        case .inputCommitted:
            guard phase == .listening else { break }
            appendedMillisecondsSinceCommit = 0
            if turnMode == .patientAuto {
                actions.append(schedule(.patience, after: timing.patienceMilliseconds))
            }

        case .candidateTranscript(let itemID, let text):
            appendTranscript(.candidate, itemID: itemID, text: text)

        case .responseStarted(let responseID):
            if responseInFlight, currentResponseID == nil {
                currentResponseID = responseID
            } else if responseID != currentResponseID, !cancelledResponseIDs.contains(responseID) {
                // A response we did not ask for (duplicate turn): cancel it.
                cancelledResponseIDs.insert(responseID)
                actions.append(.send(.cancelResponse(responseID: responseID)))
            }

        case .audioDelta(let responseID, let itemID, let audio):
            guard isCurrent(responseID), responsePurpose != .feedback else { break }
            guard phase == .interviewerThinking || phase == .interviewerSpeaking else { break }
            if phase == .interviewerThinking {
                phase = .interviewerSpeaking
                record(.firstProviderAudioReceived)
            }
            currentAudioItemID = itemID
            playbackQueueEmpty = false
            actions.append(.play(audio))

        case .interviewerTranscript(let responseID, let itemID, let text):
            let interrupted = cancelledResponseIDs.contains(responseID) || interruptedItemIDs.contains(itemID)
            appendTranscript(.interviewer, itemID: itemID, text: text, interrupted: interrupted)

        case .textDelta(let responseID, let text):
            guard isCurrent(responseID), responsePurpose == .feedback else { break }
            feedbackText += text

        case .responseDone(let responseID, let status, let error):
            if cancelledResponseIDs.remove(responseID) != nil { break }
            guard responseInFlight, currentResponseID == nil || currentResponseID == responseID else { break }
            handleResponseDone(status: status, error: error, into: &actions)

        case .error(let info):
            handleError(info, into: &actions)

        case .closed(let reason):
            guard isConnectionOpen else { break }
            isConnectionOpen = false
            responseInFlight = false
            currentResponseID = nil
            cancelledResponseIDs.removeAll()
            if feedback == .requested {
                feedback = .failed("Connection closed before feedback finished.")
            }
            if phase.isActivePractice {
                let prefix = phase == .connecting
                    ? "Could not connect to the interviewer service. Check the API key and network"
                    : "Connection lost"
                let message = prefix + (reason.map { ": \(SecretRedactor.redact($0))" } ?? ".")
                phase = .failed(message)
                actions.append(.stopPlayback(itemID: nil))
                invalidateAllTimers()
            }
        }
    }

    private func handleResponseDone(
        status: ResponseStatus,
        error: ProviderErrorInfo?,
        into actions: inout [ControllerAction]
    ) {
        let purpose = responsePurpose
        responseInFlight = false
        currentResponseID = nil
        currentResponseDone = true

        if purpose == .feedback {
            if status == .completed, !feedbackText.isEmpty {
                feedback = .ready(feedbackText)
            } else {
                feedback = .failed(error?.message ?? "Feedback was not completed (\(status.rawValue)).")
            }
            return
        }

        guard phase == .interviewerThinking || phase == .interviewerSpeaking else { return }

        if status == .failed || status == .incomplete, phase == .interviewerThinking {
            let message = error?.message ?? "The interviewer response \(status.rawValue)."
            actions.append(.notice("\(message) Press Finish to ask again."))
            openMic(into: &actions)
            return
        }
        if phase == .interviewerThinking {
            // Completed without audio (unexpected). Hand the turn back.
            if purpose == .wrapUp {
                end(.timeUp, into: &actions)
            } else {
                openMic(into: &actions)
            }
            return
        }
        if playbackQueueEmpty {
            finishInterviewerTurn(into: &actions)
        }
    }

    private func handleError(_ info: ProviderErrorInfo, into actions: inout [ControllerAction]) {
        if info.isBenignRace {
            if info.code == "conversation_already_has_active_response",
               responseInFlight, currentResponseID == nil
            {
                // Our request was rejected; another response is finishing.
                responseInFlight = false
                if responsePurpose == .feedback {
                    feedback = .failed("The interviewer was still finishing. Try again in a moment.")
                } else if phase == .interviewerThinking {
                    actions.append(.notice("The interviewer was still finishing. Press Finish to continue."))
                    openMic(into: &actions)
                }
            }
            return
        }

        if phase == .connecting {
            phase = .failed(info.message)
            invalidateAllTimers()
            actions.append(.closeProvider)
            isConnectionOpen = false
            return
        }

        actions.append(.notice(info.message))
        if responseInFlight, currentResponseID == nil {
            // The request itself was rejected.
            responseInFlight = false
            if responsePurpose == .feedback {
                feedback = .failed(info.message)
            } else if phase == .interviewerThinking {
                openMic(into: &actions)
            }
        }
    }

    // MARK: - Candidate actions

    private func handleFinish(into actions: inout [ControllerAction]) {
        switch phase {
        case .listening:
            invalidate(.patience)
            commitIfNeeded(into: &actions)
            record(.answerFinishedManually)
            requestInterviewerTurn(into: &actions)

        case .interviewerSpeaking:
            // Manual override: skip the rest of the interviewer's audio.
            interruptInterviewer(into: &actions)

        case .interviewerThinking:
            if let responseID = currentResponseID {
                cancelledResponseIDs.insert(responseID)
                actions.append(.send(.cancelResponse(responseID: responseID)))
                responseInFlight = false
                currentResponseID = nil
                if responsePurpose == .wrapUp {
                    end(.timeUp, into: &actions)
                } else {
                    openMic(into: &actions)
                }
            }
            // Before response.created there is no ID to cancel safely; ignore
            // the key press so a repeated Space cannot create a duplicate turn.

        case .idle, .connecting, .echoSettling, .ended, .failed:
            break
        }
    }

    private func interruptInterviewer(into actions: inout [ControllerAction]) {
        if responseInFlight, let responseID = currentResponseID {
            cancelledResponseIDs.insert(responseID)
            actions.append(.send(.cancelResponse(responseID: responseID)))
        }
        responseInFlight = false
        currentResponseID = nil
        actions.append(.stopPlayback(itemID: currentAudioItemID))
        playbackQueueEmpty = true
        record(.interviewerInterrupted)
        markLastInterviewerEntryInterrupted()
        if responsePurpose == .wrapUp {
            end(.timeUp, into: &actions)
            return
        }
        phase = .echoSettling
        actions.append(schedule(.echoTail, after: timing.echoTailMilliseconds))
    }

    private func commitIfNeeded(into actions: inout [ControllerAction]) {
        if appendedMillisecondsSinceCommit >= timing.minimumCommitMilliseconds {
            actions.append(.send(.commitInput))
        }
        appendedMillisecondsSinceCommit = 0
    }

    // MARK: - Turn transitions

    private func requestInterviewerTurn(into actions: inout [ControllerAction]) {
        let purpose: ResponsePurpose = isWrapUpPending ? .wrapUp : .question
        let request = ResponseRequest(
            output: .audio,
            instructions: purpose == .wrapUp ? InterviewerBriefing.wrapUpInstructions : nil
        )
        requestResponse(purpose: purpose, request: request, into: &actions)
        if responseInFlight {
            phase = .interviewerThinking
            record(.questionRequested)
        }
    }

    private func requestResponse(
        purpose: ResponsePurpose,
        request: ResponseRequest,
        into actions: inout [ControllerAction]
    ) {
        guard isConnectionOpen, !responseInFlight else { return }
        responseInFlight = true
        responsePurpose = purpose
        currentResponseID = nil
        currentResponseDone = false
        currentAudioItemID = nil
        playbackStartRecorded = false
        responsesRequested += 1
        actions.append(.send(.createResponse(request)))
    }

    private func finishInterviewerTurn(into actions: inout [ControllerAction]) {
        record(.interviewerAudioFinished)
        if responsePurpose == .wrapUp {
            end(.timeUp, into: &actions)
            return
        }
        phase = .echoSettling
        actions.append(schedule(.echoTail, after: timing.echoTailMilliseconds))
    }

    private func openMic(into actions: inout [ControllerAction]) {
        // Drop anything captured before the turn (speaker echo, stale audio).
        actions.append(.send(.clearInput))
        appendedMillisecondsSinceCommit = 0
        invalidate(.patience)
        phase = .listening
        record(.listeningStarted)
    }

    private func end(_ reason: EndReason, into actions: inout [ControllerAction]) {
        if responseInFlight, let responseID = currentResponseID {
            cancelledResponseIDs.insert(responseID)
            actions.append(.send(.cancelResponse(responseID: responseID)))
        } else if responseInFlight {
            // Requested but not yet started: cancel whatever is in progress.
            actions.append(.send(.cancelResponse(responseID: nil)))
        }
        responseInFlight = false
        currentResponseID = nil
        actions.append(.stopPlayback(itemID: nil))
        playbackQueueEmpty = true
        invalidateAllTimers()
        phase = .ended(reason)
        record(.ended)
    }

    // MARK: - Timers

    private func handleTimer(_ kind: TimerKind, into actions: inout [ControllerAction]) {
        switch kind {
        case .connectTimeout:
            guard phase == .connecting else { return }
            phase = .failed("Timed out connecting to the interviewer service.")
            isConnectionOpen = false
            actions.append(.closeProvider)
        case .echoTail:
            guard phase == .echoSettling else { return }
            openMic(into: &actions)
        case .patience:
            guard phase == .listening, turnMode == .patientAuto else { return }
            record(.answerFinishedAutomatically)
            appendedMillisecondsSinceCommit = 0
            requestInterviewerTurn(into: &actions)
        }
    }

    private func handleTick(into actions: inout [ControllerAction]) {
        guard phase.isActivePractice, phase != .connecting, startedAt != nil else { return }
        let elapsed = elapsedSeconds
        if elapsed >= plannedDurationSeconds, !isWrapUpPending {
            isWrapUpPending = true
            record(.timeUp)
            if phase == .listening {
                actions.append(.notice("Time is up. Finish your answer to hear the wrap-up."))
            }
        }
        if elapsed >= plannedDurationSeconds + timing.overrunGraceSeconds {
            end(.timeUp, into: &actions)
        }
    }

    private func schedule(_ kind: TimerKind, after milliseconds: Int) -> ControllerAction {
        let token = tokens[kind, default: 0] + 1
        tokens[kind] = token
        return .schedule(kind, token: token, afterMilliseconds: milliseconds)
    }

    private func invalidate(_ kind: TimerKind) {
        tokens[kind, default: 0] += 1
    }

    private func invalidateAllTimers() {
        for kind in [TimerKind.connectTimeout, .echoTail, .patience] {
            invalidate(kind)
        }
    }

    // MARK: - Helpers

    private func isCurrent(_ responseID: String) -> Bool {
        guard !cancelledResponseIDs.contains(responseID), responseInFlight else { return false }
        if currentResponseID == nil {
            currentResponseID = responseID
            return true
        }
        return currentResponseID == responseID
    }

    private func appendTranscript(
        _ speaker: TranscriptEntry.Speaker,
        itemID: String,
        text: String,
        interrupted: Bool = false
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let index = transcript.firstIndex(where: { $0.itemID == itemID }) {
            transcript[index].text = trimmed
            transcript[index].interrupted = transcript[index].interrupted || interrupted
            return
        }
        transcript.append(TranscriptEntry(speaker: speaker, itemID: itemID, text: trimmed, interrupted: interrupted))
    }

    private func markLastInterviewerEntryInterrupted() {
        guard let itemID = currentAudioItemID else { return }
        interruptedItemIDs.insert(itemID)
        if let index = transcript.firstIndex(where: { $0.itemID == itemID }) {
            transcript[index].interrupted = true
        }
    }

    private func record(_ kind: TimelineEvent.Kind) {
        timeline.append(TimelineEvent(kind: kind, at: clock()))
    }
}

/// Which local resources a practice may hold in a given phase. The app glue
/// applies this after every input so nothing lingers on the review screen.
public struct SessionResources: Equatable, Sendable {
    public var microphone: Bool
    public var speaker: Bool
    public var tickTimer: Bool
    /// Scheduled echo/patience/connect timers.
    public var turnTimers: Bool
    /// The provider connection (kept after End only for optional feedback).
    public var connection: Bool

    public static func required(phase: InterviewPhase, isConnectionOpen: Bool) -> SessionResources {
        switch phase {
        case .idle:
            // Waiting for microphone permission: nothing is running yet.
            return SessionResources(microphone: false, speaker: false, tickTimer: false, turnTimers: false, connection: false)
        case .connecting, .interviewerThinking, .interviewerSpeaking, .echoSettling, .listening:
            return SessionResources(microphone: true, speaker: true, tickTimer: true, turnTimers: true, connection: true)
        case .ended:
            return SessionResources(microphone: false, speaker: false, tickTimer: false, turnTimers: false, connection: isConnectionOpen)
        case .failed:
            return SessionResources(microphone: false, speaker: false, tickTimer: false, turnTimers: false, connection: false)
        }
    }
}

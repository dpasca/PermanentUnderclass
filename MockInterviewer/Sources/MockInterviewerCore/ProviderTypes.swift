import Foundation

/// Provider-neutral seam between the interview turn logic and a speech-to-speech
/// backend. OpenAI Realtime is the first implementation; a Gemini Live provider
/// can implement the same protocol later without touching the turn controller.
public enum ProviderKind: String, CaseIterable, Codable, Sendable, Identifiable {
    case openAIRealtime = "openai-realtime"
    case geminiLive = "gemini-live"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .openAIRealtime: "OpenAI Realtime"
        case .geminiLive: "Gemini Live (not yet available)"
        }
    }

    public var isAvailable: Bool { self == .openAIRealtime }
}

/// How the candidate's answer turn ends.
public enum TurnMode: String, CaseIterable, Codable, Sendable, Identifiable {
    /// The candidate presses Space or the Finish button. Silence never ends a turn.
    case manual
    /// Server-side semantic turn detection with low eagerness, plus a client-side
    /// patience window. Space/Finish still overrides.
    case patientAuto

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .manual: "Manual — I press Space when finished"
        case .patientAuto: "Patient auto — detect when I'm done (Space still works)"
        }
    }
}

public struct ProviderSessionConfiguration: Equatable, Sendable {
    public var model: String
    public var voice: String
    public var instructions: String
    public var turnMode: TurnMode
    public var transcribeCandidate: Bool
    public var noiseReduction: NoiseReduction

    public enum NoiseReduction: String, CaseIterable, Codable, Sendable {
        case off
        case nearField = "near_field"
        case farField = "far_field"
    }

    public init(
        model: String,
        voice: String,
        instructions: String,
        turnMode: TurnMode,
        transcribeCandidate: Bool,
        noiseReduction: NoiseReduction
    ) {
        self.model = model
        self.voice = voice
        self.instructions = instructions
        self.turnMode = turnMode
        self.transcribeCandidate = transcribeCandidate
        self.noiseReduction = noiseReduction
    }
}

public struct ResponseRequest: Equatable, Sendable {
    public enum Output: Equatable, Sendable {
        case audio
        case text
    }

    public var output: Output
    /// Per-response instructions. When nil, the session instructions apply.
    public var instructions: String?

    public init(output: Output = .audio, instructions: String? = nil) {
        self.output = output
        self.instructions = instructions
    }
}

/// Commands the turn controller asks a provider to perform.
public enum ProviderCommand: Equatable, Sendable {
    case appendAudio(Data)
    case commitInput
    case clearInput
    case createResponse(ResponseRequest)
    case cancelResponse(responseID: String?)
    case truncate(itemID: String, audioEndMilliseconds: Int)
}

public enum ResponseStatus: String, Equatable, Sendable {
    case completed
    case cancelled
    case failed
    case incomplete
    case unknown
}

public struct ProviderErrorInfo: Equatable, Sendable, Error {
    public var code: String
    public var message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = SecretRedactor.redact(message)
    }

    /// Errors that are expected races in a manual/automatic turn protocol and
    /// must not end the practice session.
    public var isBenignRace: Bool {
        let benign = [
            "input_audio_buffer_commit_empty",
            "response_cancel_not_active",
            "conversation_already_has_active_response"
        ]
        return benign.contains(code)
    }
}

/// Provider-neutral events consumed by the turn controller.
public enum ProviderEvent: Equatable, Sendable {
    case sessionReady
    case speechStarted
    case speechStopped
    case inputCommitted(itemID: String)
    case candidateTranscript(itemID: String, text: String)
    case responseStarted(responseID: String)
    case audioDelta(responseID: String, itemID: String, audio: Data)
    case interviewerTranscript(responseID: String, itemID: String, text: String)
    case textDelta(responseID: String, text: String)
    case responseDone(responseID: String, status: ResponseStatus, error: ProviderErrorInfo?)
    case error(ProviderErrorInfo)
    case closed(reason: String?)
}

/// The provider seam. Implementations translate commands/events to a concrete
/// network protocol. They never touch audio devices, UI or files.
public protocol InterviewVoiceProvider: AnyObject, Sendable {
    var kind: ProviderKind { get }
    var events: AsyncStream<ProviderEvent> { get }
    func connect(configuration: ProviderSessionConfiguration) async throws
    func send(_ command: ProviderCommand) async throws
    func close() async
}

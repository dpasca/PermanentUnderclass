import Foundation

/// Pure JSON encoding/decoding for the OpenAI Realtime API (GA WebSocket
/// interface, speech-to-speech). Verified against the official docs on
/// 2026-12-19:
/// - https://developers.openai.com/api/docs/guides/realtime-websocket
/// - https://developers.openai.com/api/docs/guides/realtime-conversations
/// - https://developers.openai.com/api/docs/guides/realtime-vad
/// - https://developers.openai.com/api/reference/resources/realtime/client-events
/// - https://developers.openai.com/api/reference/resources/realtime/server-events
public enum OpenAIRealtimeCodec {
    public static let defaultModel = "gpt-realtime-2.1"
    public static let defaultVoice = "marin"
    public static let supportedVoices = [
        "marin", "cedar", "alloy", "ash", "ballad", "coral", "echo", "sage", "shimmer", "verse"
    ]
    /// Input transcription model for committed audio over WebSocket.
    public static let candidateTranscriptionModel = "gpt-transcribe"
    /// The semantic VAD eagerness used for patient automatic turns.
    public static let patientEagerness = "low"

    public static func endpoint(model: String) -> URL {
        var components = URLComponents()
        components.scheme = "wss"
        components.host = "api.openai.com"
        components.path = "/v1/realtime"
        components.queryItems = [URLQueryItem(name: "model", value: model)]
        return components.url!
    }

    // MARK: - Client events

    public static func sessionUpdate(_ configuration: ProviderSessionConfiguration) -> [String: Any] {
        let pcm: [String: Any] = ["type": "audio/pcm", "rate": 24_000]

        var input: [String: Any] = ["format": pcm]
        switch configuration.noiseReduction {
        case .off:
            input["noise_reduction"] = NSNull()
        case .nearField, .farField:
            input["noise_reduction"] = ["type": configuration.noiseReduction.rawValue]
        }
        input["transcription"] = configuration.transcribeCandidate
            ? ["model": candidateTranscriptionModel] as [String: Any]
            : NSNull()
        switch configuration.turnMode {
        case .manual:
            // No server turn detection: silence never ends an answer.
            input["turn_detection"] = NSNull()
        case .patientAuto:
            // Server detects turn ends semantically, but the client decides when
            // to create a response (patience window + duplicate guard) and when
            // to interrupt (never automatically: avoids echo-triggered barge-in).
            input["turn_detection"] = [
                "type": "semantic_vad",
                "eagerness": patientEagerness,
                "create_response": false,
                "interrupt_response": false
            ] as [String: Any]
        }

        return [
            "type": "session.update",
            "session": [
                "type": "realtime",
                "model": configuration.model,
                "instructions": configuration.instructions,
                "output_modalities": ["audio"],
                "audio": [
                    "input": input,
                    "output": [
                        "format": pcm,
                        "voice": configuration.voice
                    ] as [String: Any]
                ] as [String: Any]
            ] as [String: Any]
        ]
    }

    public static func encode(_ command: ProviderCommand) -> [String: Any] {
        switch command {
        case .appendAudio(let data):
            return ["type": "input_audio_buffer.append", "audio": data.base64EncodedString()]
        case .commitInput:
            return ["type": "input_audio_buffer.commit"]
        case .clearInput:
            return ["type": "input_audio_buffer.clear"]
        case .createResponse(let request):
            var response: [String: Any] = [
                "output_modalities": [request.output == .audio ? "audio" : "text"]
            ]
            if let instructions = request.instructions {
                response["instructions"] = instructions
            }
            return ["type": "response.create", "response": response]
        case .cancelResponse(let responseID):
            var event: [String: Any] = ["type": "response.cancel"]
            if let responseID { event["response_id"] = responseID }
            return event
        case .truncate(let itemID, let audioEndMilliseconds):
            return [
                "type": "conversation.item.truncate",
                "item_id": itemID,
                "content_index": 0,
                "audio_end_ms": max(0, audioEndMilliseconds)
            ]
        }
    }

    public static func serialize(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Server events

    /// Decodes one server event. Unknown or irrelevant events return nil.
    public static func decode(_ text: String) -> ProviderEvent? {
        guard
            let data = text.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let type = object["type"] as? String
        else {
            return nil
        }

        switch type {
        case "session.updated":
            return .sessionReady
        case "input_audio_buffer.speech_started":
            return .speechStarted
        case "input_audio_buffer.speech_stopped":
            return .speechStopped
        case "input_audio_buffer.committed":
            guard let itemID = object["item_id"] as? String else { return nil }
            return .inputCommitted(itemID: itemID)
        case "conversation.item.input_audio_transcription.completed":
            guard let itemID = object["item_id"] as? String else { return nil }
            return .candidateTranscript(itemID: itemID, text: object["transcript"] as? String ?? "")
        case "response.created":
            guard
                let response = object["response"] as? [String: Any],
                let id = response["id"] as? String
            else { return nil }
            return .responseStarted(responseID: id)
        case "response.output_audio.delta":
            guard
                let responseID = object["response_id"] as? String,
                let itemID = object["item_id"] as? String,
                let delta = object["delta"] as? String,
                let audio = Data(base64Encoded: delta)
            else { return nil }
            return .audioDelta(responseID: responseID, itemID: itemID, audio: audio)
        case "response.output_audio_transcript.done":
            guard
                let responseID = object["response_id"] as? String,
                let itemID = object["item_id"] as? String
            else { return nil }
            return .interviewerTranscript(
                responseID: responseID,
                itemID: itemID,
                text: object["transcript"] as? String ?? ""
            )
        case "response.output_text.delta":
            guard let responseID = object["response_id"] as? String else { return nil }
            return .textDelta(responseID: responseID, text: object["delta"] as? String ?? "")
        case "response.done":
            guard
                let response = object["response"] as? [String: Any],
                let id = response["id"] as? String
            else { return nil }
            let status = ResponseStatus(rawValue: response["status"] as? String ?? "") ?? .unknown
            var error: ProviderErrorInfo?
            if
                let details = response["status_details"] as? [String: Any],
                let errorObject = details["error"] as? [String: Any]
            {
                error = errorInfo(errorObject)
            }
            return .responseDone(responseID: id, status: status, error: error)
        case "error":
            let errorObject = object["error"] as? [String: Any] ?? [:]
            return .error(errorInfo(errorObject))
        default:
            return nil
        }
    }

    private static func errorInfo(_ object: [String: Any]) -> ProviderErrorInfo {
        ProviderErrorInfo(
            code: object["code"] as? String ?? object["type"] as? String ?? "unknown_error",
            message: object["message"] as? String ?? "The provider reported an error."
        )
    }
}

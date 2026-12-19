import XCTest
@testable import MockInterviewerCore

final class OpenAIRealtimeCodecTests: XCTestCase {
    private func configuration(_ mode: TurnMode, transcribe: Bool = false) -> ProviderSessionConfiguration {
        ProviderSessionConfiguration(
            model: OpenAIRealtimeCodec.defaultModel,
            voice: "marin",
            instructions: "Synthetic instructions",
            turnMode: mode,
            transcribeCandidate: transcribe,
            noiseReduction: .farField
        )
    }

    private func roundTrip(_ object: [String: Any]) throws -> [String: Any] {
        Fixtures.json(try OpenAIRealtimeCodec.serialize(object))
    }

    func testEndpointUsesGARealtimeWebSocketWithModel() {
        XCTAssertEqual(
            OpenAIRealtimeCodec.endpoint(model: "gpt-realtime-2.1").absoluteString,
            "wss://api.openai.com/v1/realtime?model=gpt-realtime-2.1"
        )
    }

    func testManualModeDisablesServerTurnDetection() throws {
        let event = try roundTrip(OpenAIRealtimeCodec.sessionUpdate(configuration(.manual)))
        XCTAssertEqual(event["type"] as? String, "session.update")
        let session = try XCTUnwrap(event["session"] as? [String: Any])
        XCTAssertEqual(session["type"] as? String, "realtime")
        XCTAssertEqual(session["model"] as? String, "gpt-realtime-2.1")
        XCTAssertEqual(session["output_modalities"] as? [String], ["audio"])
        XCTAssertEqual(session["instructions"] as? String, "Synthetic instructions")
        let audio = try XCTUnwrap(session["audio"] as? [String: Any])
        let input = try XCTUnwrap(audio["input"] as? [String: Any])
        XCTAssertTrue(input["turn_detection"] is NSNull, "Manual mode must never end a turn on silence")
        XCTAssertTrue(input["transcription"] is NSNull)
        XCTAssertEqual((input["format"] as? [String: Any])?["type"] as? String, "audio/pcm")
        XCTAssertEqual((input["format"] as? [String: Any])?["rate"] as? Int, 24_000)
        XCTAssertEqual((input["noise_reduction"] as? [String: Any])?["type"] as? String, "far_field")
        let output = try XCTUnwrap(audio["output"] as? [String: Any])
        XCTAssertEqual(output["voice"] as? String, "marin")
        XCTAssertEqual((output["format"] as? [String: Any])?["rate"] as? Int, 24_000)
    }

    func testPatientAutoUsesLowEagernessSemanticVADWithoutServerResponses() throws {
        let event = try roundTrip(OpenAIRealtimeCodec.sessionUpdate(configuration(.patientAuto, transcribe: true)))
        let input = try XCTUnwrap(
            ((event["session"] as? [String: Any])?["audio"] as? [String: Any])?["input"] as? [String: Any]
        )
        let turn = try XCTUnwrap(input["turn_detection"] as? [String: Any])
        XCTAssertEqual(turn["type"] as? String, "semantic_vad")
        XCTAssertEqual(turn["eagerness"] as? String, "low")
        XCTAssertEqual(turn["create_response"] as? Bool, false, "Client owns response creation (duplicate guard)")
        XCTAssertEqual(turn["interrupt_response"] as? Bool, false, "Echo must not barge in on the interviewer")
        XCTAssertEqual((input["transcription"] as? [String: Any])?["model"] as? String, "gpt-transcribe")
    }

    func testCommandsEncodeToDocumentedClientEvents() throws {
        let audio = Data([1, 2, 3, 4])
        XCTAssertEqual(
            try roundTrip(OpenAIRealtimeCodec.encode(.appendAudio(audio)))["audio"] as? String,
            audio.base64EncodedString()
        )
        XCTAssertEqual(try roundTrip(OpenAIRealtimeCodec.encode(.commitInput))["type"] as? String, "input_audio_buffer.commit")
        XCTAssertEqual(try roundTrip(OpenAIRealtimeCodec.encode(.clearInput))["type"] as? String, "input_audio_buffer.clear")

        let cancel = try roundTrip(OpenAIRealtimeCodec.encode(.cancelResponse(responseID: "resp_1")))
        XCTAssertEqual(cancel["type"] as? String, "response.cancel")
        XCTAssertEqual(cancel["response_id"] as? String, "resp_1")
        XCTAssertNil(try roundTrip(OpenAIRealtimeCodec.encode(.cancelResponse(responseID: nil)))["response_id"])

        let truncate = try roundTrip(OpenAIRealtimeCodec.encode(.truncate(itemID: "item_1", audioEndMilliseconds: 1_500)))
        XCTAssertEqual(truncate["type"] as? String, "conversation.item.truncate")
        XCTAssertEqual(truncate["item_id"] as? String, "item_1")
        XCTAssertEqual(truncate["content_index"] as? Int, 0)
        XCTAssertEqual(truncate["audio_end_ms"] as? Int, 1_500)

        let question = try roundTrip(OpenAIRealtimeCodec.encode(.createResponse(ResponseRequest())))
        XCTAssertEqual(question["type"] as? String, "response.create")
        XCTAssertEqual((question["response"] as? [String: Any])?["output_modalities"] as? [String], ["audio"])
        XCTAssertNil((question["response"] as? [String: Any])?["instructions"])

        let feedback = try roundTrip(OpenAIRealtimeCodec.encode(.createResponse(ResponseRequest(output: .text, instructions: "Feedback"))))
        XCTAssertEqual((feedback["response"] as? [String: Any])?["output_modalities"] as? [String], ["text"])
        XCTAssertEqual((feedback["response"] as? [String: Any])?["instructions"] as? String, "Feedback")
    }

    func testDecodesSyntheticSessionFixture() throws {
        let events = try Fixtures.lines("openai-two-question-session.jsonl").compactMap(OpenAIRealtimeCodec.decode)
        XCTAssertEqual(events.first, .sessionReady, "session.created is ignored; session.updated means ready")
        XCTAssertTrue(events.contains(.responseStarted(responseID: "resp_q1")))
        XCTAssertTrue(events.contains(.inputCommitted(itemID: "item_a1")))
        XCTAssertTrue(events.contains(.candidateTranscript(itemID: "item_a1", text: "I rebuilt the synthetic billing pipeline at Example Corp.")))
        XCTAssertTrue(events.contains(.responseDone(responseID: "resp_q2", status: .completed, error: nil)))
        let audio = events.compactMap { event -> Data? in
            if case .audioDelta(_, _, let data) = event { data } else { nil }
        }
        XCTAssertEqual(audio.count, 3)
        XCTAssertEqual(PCM16.milliseconds(forByteCount: audio[0].count), 75)
        // rate_limits.updated, output_audio.done and session.created are ignored.
        XCTAssertEqual(events.count, 12)
    }

    func testDecodesErrorsAndRedactsSecrets() throws {
        let events = try Fixtures.lines("openai-error-events.jsonl").compactMap(OpenAIRealtimeCodec.decode)
        XCTAssertEqual(events.count, 4)
        guard case .error(let benign) = events[0], case .error(let auth) = events[1] else {
            return XCTFail("expected errors")
        }
        XCTAssertTrue(benign.isBenignRace)
        XCTAssertFalse(auth.isBenignRace)
        XCTAssertFalse(auth.message.contains("sk-proj-0000"), auth.message)
        XCTAssertTrue(auth.message.contains("[redacted]"))
        guard case .responseDone(_, .failed, let error?) = events[2] else { return XCTFail("expected failed response") }
        XCTAssertEqual(error.message, "Synthetic server failure.")
        XCTAssertEqual(events[3], .responseDone(responseID: "resp_cancel", status: .cancelled, error: nil))
    }

    func testMalformedAndUnknownEventsAreIgnored() {
        XCTAssertNil(OpenAIRealtimeCodec.decode("not json"))
        XCTAssertNil(OpenAIRealtimeCodec.decode(#"{"type":"response.output_audio.delta","delta":"AAAA"}"#))
        XCTAssertNil(OpenAIRealtimeCodec.decode(#"{"type":"conversation.item.added"}"#))
    }
}

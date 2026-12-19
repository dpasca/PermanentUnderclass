import XCTest
@testable import MockInterviewerCore

final class OpenAIRealtimeProviderTests: XCTestCase {
    private let syntheticKey = "sk-test-000000000000"

    private func configuration(_ mode: TurnMode = .manual) -> ProviderSessionConfiguration {
        ProviderSessionConfiguration(
            model: "gpt-realtime-2.1",
            voice: "cedar",
            instructions: InterviewerBriefing(profile: .genericTechnicalScreener, durationMinutes: 10).instructions,
            turnMode: mode,
            transcribeCandidate: true,
            noiseReduction: .off
        )
    }

    private func collect(_ provider: OpenAIRealtimeProvider, count: Int) async -> [ProviderEvent] {
        var events: [ProviderEvent] = []
        for await event in provider.events {
            events.append(event)
            if events.count == count { break }
        }
        return events
    }

    func testConnectAuthenticatesOnlyInHeaderAndSendsSessionUpdateFirst() async throws {
        let transport = FakeTransport()
        let provider = OpenAIRealtimeProvider(apiKey: syntheticKey, transport: transport)
        try await provider.connect(configuration: configuration())

        XCTAssertEqual(transport.openedURL?.absoluteString, "wss://api.openai.com/v1/realtime?model=gpt-realtime-2.1")
        XCTAssertEqual(transport.openedHeaders, ["Authorization": "Bearer \(syntheticKey)"])
        XCTAssertEqual(Fixtures.json(transport.sent[0])["type"] as? String, "session.update")

        try await provider.send(.commitInput)
        try await provider.send(.createResponse(ResponseRequest()))
        XCTAssertEqual(transport.sent.map { Fixtures.json($0)["type"] as? String }, [
            "session.update", "input_audio_buffer.commit", "response.create"
        ])
        for frame in transport.sent {
            XCTAssertFalse(frame.contains(syntheticKey), "The key never appears in a frame")
        }
        await provider.close()
        XCTAssertTrue(transport.isClosed)
    }

    func testMissingKeyFailsWithoutOpeningSocket() async {
        let transport = FakeTransport()
        let provider = OpenAIRealtimeProvider(apiKey: "", transport: transport)
        do {
            try await provider.connect(configuration: configuration())
            XCTFail("expected failure")
        } catch {
            XCTAssertEqual((error as? ProviderErrorInfo)?.code, "missing_api_key")
        }
        XCTAssertNil(transport.openedURL)
    }

    func testTransportFailureSurfacesRedactedClose() async throws {
        let transport = FakeTransport()
        let provider = OpenAIRealtimeProvider(apiKey: syntheticKey, transport: transport)
        try await provider.connect(configuration: configuration())
        transport.fail(TransportError.closed("401 for Bearer \(syntheticKey)"))
        let events = await collect(provider, count: 1)
        guard case .closed(let reason?) = events.first else { return XCTFail("expected close") }
        XCTAssertFalse(reason.contains("000000000000"), reason)
        do {
            try await provider.send(.commitInput)
            XCTFail("send after close must fail")
        } catch {}
    }

    func testCloseIsIdempotentAndFinishesEvents() async throws {
        let transport = FakeTransport()
        let provider = OpenAIRealtimeProvider(apiKey: syntheticKey, transport: transport)
        try await provider.connect(configuration: configuration())
        await provider.close()
        await provider.close()
        var events: [ProviderEvent] = []
        for await event in provider.events { events.append(event) }
        XCTAssertEqual(events, [.closed(reason: nil)])
    }

    /// End-to-end offline run: synthetic server frames flow through the real
    /// provider and decoder into the turn controller, which produces the
    /// expected client frames.
    func testSyntheticTwoQuestionInterviewThroughProviderAndController() async throws {
        let transport = FakeTransport()
        let provider = OpenAIRealtimeProvider(apiKey: syntheticKey, transport: transport)
        let controller = InterviewTurnController(turnMode: .patientAuto, plannedDurationSeconds: 600)
        try await provider.connect(configuration: configuration(.patientAuto))
        controller.handle(.start)

        let frames = try Fixtures.lines("openai-two-question-session.jsonl")
        transport.deliver(frames)
        let expectedEvents = frames.compactMap(OpenAIRealtimeCodec.decode).count

        var played = 0
        var received = 0
        for await event in provider.events {
            received += 1
            var actions = controller.handle(.provider(event))
            if case .responseDone(let id, _, _) = event, id == "resp_q1" {
                actions += controller.handle(.playbackDrained)
                if let tail = actions.scheduled(.echoTail) {
                    actions += controller.handle(.timerFired(.echoTail, token: tail.token))
                    actions += controller.handle(.micAudio(pcm(milliseconds: 800)))
                }
            }
            if case .inputCommitted = event, let patience = actions.scheduled(.patience) {
                actions += controller.handle(.timerFired(.patience, token: patience.token))
            }
            for action in actions {
                switch action {
                case .send(let command): try await provider.send(command)
                case .play: played += 1
                default: break
                }
            }
            if received == expectedEvents { break }
        }

        XCTAssertEqual(played, 3)
        XCTAssertEqual(controller.responsesRequested, 2)
        XCTAssertEqual(controller.transcript.map(\.speaker), [.interviewer, .candidate, .interviewer])
        let types = transport.sent.compactMap { Fixtures.json($0)["type"] as? String }
        XCTAssertEqual(types.filter { $0 == "response.create" }.count, 2)
        XCTAssertEqual(types.first, "session.update")
        XCTAssertTrue(types.contains("input_audio_buffer.clear"))
        XCTAssertTrue(types.contains("input_audio_buffer.append"))
        await provider.close()
    }
}

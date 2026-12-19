import XCTest
@testable import MockInterviewerCore

final class InterviewTurnControllerTests: XCTestCase {
    private var clock: FakeClock!

    override func setUp() {
        clock = FakeClock()
    }

    private func makeController(
        _ mode: TurnMode = .manual,
        minutes: Int = 20
    ) -> InterviewTurnController {
        InterviewTurnController(
            turnMode: mode,
            plannedDurationSeconds: minutes * 60,
            timing: TurnTiming(echoTailMilliseconds: 600, patienceMilliseconds: 2_000),
            clock: { [clock] in clock!.now }
        )
    }

    /// Drives a controller to the point where the first question has been
    /// spoken and the mic is open.
    private func startAndHearFirstQuestion(_ controller: InterviewTurnController) {
        controller.handle(.start)
        controller.handle(.provider(.sessionReady))
        controller.handle(.provider(.responseStarted(responseID: "resp_q1")))
        controller.handle(.provider(.audioDelta(responseID: "resp_q1", itemID: "item_q1", audio: pcm(milliseconds: 200))))
        controller.handle(.provider(.responseDone(responseID: "resp_q1", status: .completed, error: nil)))
        let drained = controller.handle(.playbackDrained)
        let tail = drained.scheduled(.echoTail)!
        controller.handle(.timerFired(.echoTail, token: tail.token))
        XCTAssertEqual(controller.phase, .listening)
    }

    // MARK: - Manual turns

    func testManualHappyPathAndEchoGate() {
        let controller = makeController()
        let start = controller.handle(.start)
        XCTAssertEqual(controller.phase, .connecting)
        XCTAssertNotNil(start.scheduled(.connectTimeout))

        let ready = controller.handle(.provider(.sessionReady))
        XCTAssertEqual(ready.createResponses, [ResponseRequest()], "Interviewer opens with the first question")
        XCTAssertEqual(controller.phase, .interviewerThinking)

        controller.handle(.provider(.responseStarted(responseID: "resp_q1")))
        let audio = pcm(milliseconds: 100)
        let play = controller.handle(.provider(.audioDelta(responseID: "resp_q1", itemID: "item_q1", audio: audio)))
        XCTAssertEqual(play, [.play(audio)])
        XCTAssertEqual(controller.phase, .interviewerSpeaking)

        // Echo gate: speaker audio picked up by the mic is never sent.
        XCTAssertTrue(controller.handle(.micAudio(pcm(milliseconds: 100))).isEmpty)
        XCTAssertFalse(controller.isMicOpen)

        // Response finished on the server but audio is still playing locally.
        XCTAssertTrue(controller.handle(.provider(.responseDone(responseID: "resp_q1", status: .completed, error: nil))).isEmpty)
        XCTAssertEqual(controller.phase, .interviewerSpeaking)

        let drained = controller.handle(.playbackDrained)
        XCTAssertEqual(controller.phase, .echoSettling)
        let tail = try! XCTUnwrap(drained.scheduled(.echoTail))
        XCTAssertEqual(tail.milliseconds, 600)
        XCTAssertTrue(controller.handle(.micAudio(pcm(milliseconds: 100))).isEmpty, "Still gated during echo tail")

        let open = controller.handle(.timerFired(.echoTail, token: tail.token))
        XCTAssertEqual(open.sentCommands, [.clearInput], "Stale echo is cleared before listening")
        XCTAssertEqual(controller.phase, .listening)

        let chunk = pcm(milliseconds: 100)
        XCTAssertEqual(controller.handle(.micAudio(chunk)), [.send(.appendAudio(chunk))])

        let finish = controller.handle(.finishAnswer)
        XCTAssertEqual(finish.sentCommands, [.commitInput, .createResponse(ResponseRequest())], "Commit must precede response.create")
        XCTAssertEqual(controller.phase, .interviewerThinking)
    }

    func testManualModeWaitsThroughVeryLongThinkingPauses() {
        let controller = makeController(minutes: 30)
        startAndHearFirstQuestion(controller)
        for _ in 0..<240 {
            clock.advance(1)
            controller.handle(.micAudio(pcm(milliseconds: 100)))
            XCTAssertTrue(controller.handle(.tick).isEmpty)
        }
        // Even a server-side pause signal cannot end a manual turn.
        controller.handle(.provider(.speechStopped))
        XCTAssertEqual(controller.phase, .listening)
        XCTAssertEqual(controller.responsesRequested, 1)
    }

    func testFinishWithNegligibleAudioSkipsCommit() {
        let controller = makeController()
        startAndHearFirstQuestion(controller)
        controller.handle(.micAudio(pcm(milliseconds: 40)))
        let finish = controller.handle(.finishAnswer)
        XCTAssertEqual(finish.sentCommands, [.createResponse(ResponseRequest())])
    }

    func testRepeatedSpaceCannotCreateDuplicateTurns() {
        let controller = makeController()
        startAndHearFirstQuestion(controller)
        controller.handle(.micAudio(pcm(milliseconds: 500)))
        XCTAssertEqual(controller.handle(.finishAnswer).createResponses.count, 1)
        // Before response.created there is no response ID: further presses are ignored.
        XCTAssertTrue(controller.handle(.finishAnswer).isEmpty)
        XCTAssertTrue(controller.handle(.finishAnswer).isEmpty)
        XCTAssertEqual(controller.responsesRequested, 2)
    }

    func testUnrequestedDuplicateResponseIsCancelledAndSilenced() {
        let controller = makeController()
        controller.handle(.start)
        controller.handle(.provider(.sessionReady))
        controller.handle(.provider(.responseStarted(responseID: "resp_q1")))
        let duplicate = controller.handle(.provider(.responseStarted(responseID: "resp_dup")))
        XCTAssertEqual(duplicate.sentCommands, [.cancelResponse(responseID: "resp_dup")])
        XCTAssertTrue(controller.handle(.provider(.audioDelta(responseID: "resp_dup", itemID: "item_dup", audio: pcm(milliseconds: 100)))).isEmpty)
        XCTAssertTrue(controller.handle(.provider(.responseDone(responseID: "resp_dup", status: .cancelled, error: nil))).isEmpty)
        XCTAssertEqual(controller.phase, .interviewerThinking, "The real question is still pending")
    }

    func testSpaceDuringInterviewerSpeechInterruptsAndTruncates() {
        let controller = makeController()
        controller.handle(.start)
        controller.handle(.provider(.sessionReady))
        controller.handle(.provider(.responseStarted(responseID: "resp_q1")))
        controller.handle(.provider(.audioDelta(responseID: "resp_q1", itemID: "item_q1", audio: pcm(milliseconds: 300))))

        let interrupt = controller.handle(.finishAnswer)
        XCTAssertEqual(interrupt.sentCommands, [.cancelResponse(responseID: "resp_q1")])
        XCTAssertTrue(interrupt.contains(.stopPlayback(itemID: "item_q1")))
        XCTAssertEqual(controller.phase, .echoSettling)

        let truncate = controller.handle(.playbackInterrupted(itemID: "item_q1", playedMilliseconds: 180))
        XCTAssertEqual(truncate.sentCommands, [.truncate(itemID: "item_q1", audioEndMilliseconds: 180)])

        // Late audio and completion for the cancelled response are ignored.
        XCTAssertTrue(controller.handle(.provider(.audioDelta(responseID: "resp_q1", itemID: "item_q1", audio: pcm(milliseconds: 100)))).isEmpty)
        XCTAssertTrue(controller.handle(.provider(.responseDone(responseID: "resp_q1", status: .cancelled, error: nil))).isEmpty)
        controller.handle(.provider(.interviewerTranscript(responseID: "resp_q1", itemID: "item_q1", text: "Tell me about")))
        XCTAssertEqual(controller.transcript.first?.interrupted, true)

        let tail = interrupt.scheduled(.echoTail)!
        controller.handle(.timerFired(.echoTail, token: tail.token))
        XCTAssertEqual(controller.phase, .listening)
    }

    func testSkipAfterServerFinishedStillTruncatesWithoutCancel() {
        let controller = makeController()
        controller.handle(.start)
        controller.handle(.provider(.sessionReady))
        controller.handle(.provider(.responseStarted(responseID: "resp_q1")))
        controller.handle(.provider(.audioDelta(responseID: "resp_q1", itemID: "item_q1", audio: pcm(milliseconds: 300))))
        controller.handle(.provider(.responseDone(responseID: "resp_q1", status: .completed, error: nil)))
        let skip = controller.handle(.finishAnswer)
        XCTAssertTrue(skip.sentCommands.isEmpty, "Nothing to cancel on the server")
        XCTAssertTrue(skip.contains(.stopPlayback(itemID: "item_q1")))
        XCTAssertEqual(controller.phase, .echoSettling)
    }

    // MARK: - Patient automatic turns

    func testPatientAutoWaitsOutPausesThenAsksOnce() {
        let controller = makeController(.patientAuto)
        startAndHearFirstQuestion(controller)
        controller.handle(.micAudio(pcm(milliseconds: 1_000)))
        controller.handle(.provider(.speechStarted))

        // A thinking pause: the server commits, the patience window starts...
        let first = controller.handle(.provider(.inputCommitted(itemID: "item_a1_part1")))
        XCTAssertTrue(first.createResponses.isEmpty)
        let staleToken = first.scheduled(.patience)!.token

        // ...but the candidate resumes, so the stale timer must do nothing.
        controller.handle(.provider(.speechStarted))
        XCTAssertTrue(controller.handle(.timerFired(.patience, token: staleToken)).isEmpty)
        XCTAssertEqual(controller.phase, .listening)

        let second = controller.handle(.provider(.inputCommitted(itemID: "item_a1_part2")))
        let fire = controller.handle(.timerFired(.patience, token: second.scheduled(.patience)!.token))
        XCTAssertEqual(fire.createResponses.count, 1)
        XCTAssertEqual(controller.phase, .interviewerThinking)
        XCTAssertEqual(controller.timeline.last?.kind, .questionRequested)

        // A late commit (e.g. trailing audio) cannot trigger a second question.
        XCTAssertTrue(controller.handle(.provider(.inputCommitted(itemID: "item_late"))).isEmpty)
    }

    func testManualOverrideInAutoModeCommitsAndInvalidatesPatience() {
        let controller = makeController(.patientAuto)
        startAndHearFirstQuestion(controller)
        let committed = controller.handle(.provider(.inputCommitted(itemID: "item_a1")))
        let token = committed.scheduled(.patience)!.token
        controller.handle(.micAudio(pcm(milliseconds: 400)))

        let finish = controller.handle(.finishAnswer)
        XCTAssertEqual(finish.sentCommands, [.commitInput, .createResponse(ResponseRequest())])
        XCTAssertTrue(controller.handle(.timerFired(.patience, token: token)).isEmpty, "No duplicate turn")
        XCTAssertEqual(controller.responsesRequested, 2)
    }

    func testEmptyCommitRaceIsBenign() {
        let controller = makeController(.patientAuto)
        startAndHearFirstQuestion(controller)
        controller.handle(.micAudio(pcm(milliseconds: 300)))
        controller.handle(.finishAnswer)
        let actions = controller.handle(.provider(.error(ProviderErrorInfo(
            code: "input_audio_buffer_commit_empty",
            message: "buffer too small"
        ))))
        XCTAssertTrue(actions.isEmpty)
        XCTAssertEqual(controller.phase, .interviewerThinking)
    }

    // MARK: - Errors, cancellation and cleanup

    func testConnectTimeoutFailsAndCloses() {
        let controller = makeController()
        let token = controller.handle(.start).scheduled(.connectTimeout)!.token
        let actions = controller.handle(.timerFired(.connectTimeout, token: token))
        XCTAssertEqual(actions, [.closeProvider])
        guard case .failed = controller.phase else { return XCTFail("expected failure") }
        XCTAssertFalse(controller.isConnectionOpen)
    }

    func testConnectTimeoutIsInvalidatedBySessionReady() {
        let controller = makeController()
        let token = controller.handle(.start).scheduled(.connectTimeout)!.token
        controller.handle(.provider(.sessionReady))
        XCTAssertTrue(controller.handle(.timerFired(.connectTimeout, token: token)).isEmpty)
        XCTAssertEqual(controller.phase, .interviewerThinking)
    }

    func testAuthErrorDuringConnectFailsWithRedactedMessage() {
        let controller = makeController()
        controller.handle(.start)
        let actions = controller.handle(.provider(.error(ProviderErrorInfo(
            code: "invalid_api_key",
            message: "Incorrect API key provided: sk-proj-0000000000000000"
        ))))
        XCTAssertEqual(actions, [.closeProvider])
        guard case .failed(let message) = controller.phase else { return XCTFail("expected failure") }
        XCTAssertFalse(message.contains("sk-proj-0000"))
    }

    func testRejectedOrFailedResponseHandsTurnBackToCandidate() {
        let controller = makeController()
        startAndHearFirstQuestion(controller)
        controller.handle(.finishAnswer)
        let rejected = controller.handle(.provider(.error(ProviderErrorInfo(code: "server_error", message: "Synthetic outage"))))
        XCTAssertTrue(rejected.contains(.notice("Synthetic outage")))
        XCTAssertEqual(controller.phase, .listening)

        controller.handle(.finishAnswer)
        controller.handle(.provider(.responseStarted(responseID: "resp_bad")))
        let failed = controller.handle(.provider(.responseDone(
            responseID: "resp_bad",
            status: .failed,
            error: ProviderErrorInfo(code: "server_error", message: "Synthetic failure.")
        )))
        XCTAssertTrue(failed.contains(.notice("Synthetic failure. Press Finish to ask again.")))
        XCTAssertEqual(controller.phase, .listening)
        XCTAssertEqual(controller.handle(.finishAnswer).createResponses.count, 1, "Retry works")
    }

    func testConnectionLossStopsEverything() {
        let controller = makeController()
        startAndHearFirstQuestion(controller)
        let actions = controller.handle(.provider(.closed(reason: "Bearer sk-000000000000 rejected")))
        XCTAssertEqual(actions, [.stopPlayback(itemID: nil)])
        guard case .failed(let message) = controller.phase else { return XCTFail("expected failure") }
        XCTAssertFalse(message.contains("sk-0000"))
        XCTAssertTrue(controller.handle(.micAudio(pcm(milliseconds: 100))).isEmpty)
        XCTAssertTrue(controller.handle(.finishAnswer).isEmpty)
        XCTAssertFalse(controller.canRequestFeedback)
    }

    func testEndPracticeCancelsStopsAndGatesFeedbackUntilCancelSettles() {
        let controller = makeController()
        controller.handle(.start)
        controller.handle(.provider(.sessionReady))
        controller.handle(.provider(.responseStarted(responseID: "resp_q1")))
        controller.handle(.provider(.audioDelta(responseID: "resp_q1", itemID: "item_q1", audio: pcm(milliseconds: 100))))

        let end = controller.handle(.endPractice)
        XCTAssertEqual(end.sentCommands, [.cancelResponse(responseID: "resp_q1")])
        XCTAssertTrue(end.contains(.stopPlayback(itemID: nil)))
        XCTAssertEqual(controller.phase, .ended(.user))
        XCTAssertTrue(controller.handle(.micAudio(pcm(milliseconds: 100))).isEmpty)
        XCTAssertTrue(controller.handle(.provider(.audioDelta(responseID: "resp_q1", itemID: "item_q1", audio: pcm(milliseconds: 100)))).isEmpty)

        XCTAssertFalse(controller.canRequestFeedback, "Wait for the cancelled response to settle")
        controller.handle(.provider(.responseDone(responseID: "resp_q1", status: .cancelled, error: nil)))
        XCTAssertTrue(controller.canRequestFeedback)
        XCTAssertTrue(controller.handle(.endPractice).isEmpty, "End is idempotent")
    }

    func testEndBeforeConnectedClosesProvider() {
        let controller = makeController()
        controller.handle(.start)
        XCTAssertEqual(controller.handle(.endPractice), [.closeProvider])
        XCTAssertEqual(controller.phase, .ended(.user))
    }

    // MARK: - Feedback is separate and only after practice

    func testFeedbackIsUnavailableDuringPracticeAndTextOnlyAfter() {
        let controller = makeController()
        startAndHearFirstQuestion(controller)
        XCTAssertTrue(controller.handle(.requestFeedback).isEmpty, "No feedback while practicing")

        controller.handle(.endPractice)
        let request = controller.handle(.requestFeedback)
        XCTAssertEqual(request.createResponses, [
            ResponseRequest(output: .text, instructions: InterviewerBriefing.feedbackInstructions)
        ])
        XCTAssertEqual(controller.feedback, .requested)
        XCTAssertTrue(controller.handle(.requestFeedback).isEmpty)

        controller.handle(.provider(.responseStarted(responseID: "resp_fb")))
        XCTAssertTrue(controller.handle(.provider(.audioDelta(responseID: "resp_fb", itemID: "x", audio: pcm(milliseconds: 100)))).isEmpty)
        controller.handle(.provider(.textDelta(responseID: "resp_fb", text: "## Strengths\n")))
        controller.handle(.provider(.textDelta(responseID: "resp_fb", text: "- Clear ownership")))
        controller.handle(.provider(.responseDone(responseID: "resp_fb", status: .completed, error: nil)))
        XCTAssertEqual(controller.feedback, .ready("## Strengths\n- Clear ownership"))
        XCTAssertFalse(controller.canRequestFeedback)
    }

    // MARK: - Duration

    func testTimeUpWaitsForAnswerThenWrapsUpAndEnds() {
        let controller = makeController(minutes: 5)
        startAndHearFirstQuestion(controller)
        clock.advance(5 * 60)
        let tick = controller.handle(.tick)
        XCTAssertTrue(controller.isWrapUpPending)
        XCTAssertEqual(tick, [.notice("Time is up. Finish your answer to hear the wrap-up.")])
        XCTAssertEqual(controller.phase, .listening, "Never cut the candidate off mid-answer")

        controller.handle(.micAudio(pcm(milliseconds: 500)))
        let finish = controller.handle(.finishAnswer)
        XCTAssertEqual(finish.createResponses, [ResponseRequest(output: .audio, instructions: InterviewerBriefing.wrapUpInstructions)])

        controller.handle(.provider(.responseStarted(responseID: "resp_wrap")))
        controller.handle(.provider(.audioDelta(responseID: "resp_wrap", itemID: "item_wrap", audio: pcm(milliseconds: 100))))
        controller.handle(.provider(.responseDone(responseID: "resp_wrap", status: .completed, error: nil)))
        controller.handle(.playbackDrained)
        XCTAssertEqual(controller.phase, .ended(.timeUp))
    }

    func testOverrunGraceForcesEnd() {
        let controller = makeController(minutes: 5)
        startAndHearFirstQuestion(controller)
        clock.advance(5 * 60 + 180)
        let actions = controller.handle(.tick)
        XCTAssertTrue(actions.contains(.stopPlayback(itemID: nil)))
        XCTAssertEqual(controller.phase, .ended(.timeUp))
    }

    func testElapsedStartsWhenSessionIsReady() {
        let controller = makeController()
        controller.handle(.start)
        clock.advance(10)
        XCTAssertEqual(controller.elapsedSeconds, 0)
        controller.handle(.provider(.sessionReady))
        clock.advance(65)
        XCTAssertEqual(controller.elapsedSeconds, 65)
    }

    // MARK: - Transcript

    func testTranscriptDeduplicatesByItem() {
        let controller = makeController()
        controller.handle(.provider(.candidateTranscript(itemID: "a1", text: "first")))
        controller.handle(.provider(.candidateTranscript(itemID: "a1", text: "first, corrected")))
        controller.handle(.provider(.candidateTranscript(itemID: "a2", text: "   ")))
        XCTAssertEqual(controller.transcript.map(\.text), ["first, corrected"])
    }
}

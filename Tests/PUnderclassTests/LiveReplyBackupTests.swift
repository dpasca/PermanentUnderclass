import XCTest
@testable import PUnderclass

final class LiveReplyBackupTests: XCTestCase {
    func testHostedSolBackupWithLateTranscription() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["RUN_SOL_BACKUP_TEST"] == "1" else {
            throw XCTSkip("Paid synthetic reply test")
        }
        let key = try XCTUnwrap(environment["OPENAI_API_KEY"])
        let client = LiveAssistantClient(configuration: InterviewAnswerModel.sol.configuration)
        let questions = [
            (895, "Can you walk me through the library project and what you personally owned?"),
            (869, "How much did the reminders reduce missed pickups?"),
            (869, "What would you check first if someone said they never got a reminder?")
        ]
        let transcript = "Candidate: I created Cedar to manage library reservations. I designed its waitlist and wrote the pickup reminders."
        for (pause, question) in questions {
            let delay = pause + AssistantGenerationHedgePolicy.backupDelayMilliseconds
            let deadline = ContinuousClock.now + .milliseconds(
                LiveAssistantUsefulnessPolicy.maximumInterviewLatencyMilliseconds - delay
            )
            let result = try await client.generate(
                apiKey: key, references: nil, recentTranscript: transcript, currentPartial: "",
                otherSpeakerText: question,
                sessionContext: AssistantGenerationHedgePolicy.compactContext("Library interview"),
                purpose: .interview, basedOnSequence: delay, trigger: .partialTranscript,
                usefulnessDeadline: deadline
            )
            print("BACKUP delay_ms=\(delay) generation_ms=\(result.generationMilliseconds) outcome=\(result.outcome)")
            let cue = try XCTUnwrap(result.suggestion)
            XCTAssertTrue(cue.beats.isEmpty)
            print("BACKUP_SAMPLE \(cue.preamble ?? "")")
        }
    }
}

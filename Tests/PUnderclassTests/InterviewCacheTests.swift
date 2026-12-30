import Foundation
import XCTest
@testable import PUnderclass

final class InterviewCacheTests: XCTestCase {
    // Opt-in paid test. No user library, saved transcript or external judge.
    func testAstraFastSyntheticInterview() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["RUN_ASTRA_CACHE_TEST"] == "1" else {
            throw XCTSkip("Set RUN_ASTRA_CACHE_TEST=1 to run ten hosted questions.")
        }
        let key = try XCTUnwrap(environment["OPENAI_API_KEY"])
        let client = LiveAssistantClient(configuration: LiveAssistantConfiguration(
            model: "gpt-6.3-astra", reasoningEffort: .low, serviceTier: "priority"
        ))
        let notes = """
        Synthetic case ID: \(UUID().uuidString)
        I designed a library reservation system called Cedar. I owned the waitlist and pickup reminders.
        The librarians wanted fewer wasted trips. I interviewed three librarians before choosing a two-day hold.
        I used a database transaction to assign each returned copy to the oldest eligible reservation.
        I added a unique constraint on active loans per copy and tested two simultaneous requests for the last copy.
        I scheduled email reminders one day before expiry. A separate worker retries temporary delivery failures.
        The first pilot reduced missed pickups from 30 to 21 over four weeks at one branch.
        """
        // Optional larger stable prefix to compare the same questions at
        // roughly 10k input tokens without using any personal documents.
        let extraDocuments: [ReferenceDocument] = environment["ASTRA_CACHE_LARGE"] == "1"
            ? (1...7).map { branch in
                let content = (1...40).map { shelf in
                    "Branch \(branch), shelf \(shelf): catalog inventory includes \(branch * shelf) volumes in the circulating collection."
                }.joined(separator: "\n")
                return ReferenceDocument(
                    relativePath: "Inventory/Branch-\(branch).md", kind: .markdown,
                    content: content, sourceByteCount: content.utf8.count, isTruncated: false
                )
            } : []
        let references = ReferenceLibrarySnapshot(
            folderURL: URL(fileURLWithPath: "/tmp/fictional-library"),
            documents: [ReferenceDocument(
                relativePath: "Cedar.md", kind: .markdown, content: notes,
                sourceByteCount: notes.utf8.count, isTruncated: false
            )] + extraDocuments,
            revision: UUID().uuidString, indexedAt: Date(), ignoredFileCount: 0, issues: []
        )
        let questions = [
            "What did you build for the library and what was your role?",
            "How did you choose the hold duration?",
            "How did the waitlist work?",
            "What prevented a double booking?",
            "How did you test concurrent requests?",
            "When did you send reminders?",
            "What happened when an email failed?",
            "What impact did the pilot have?",
            "What would you measure at the next branch?",
            "What would you improve if the number of branches doubled?"
        ]
        var transcript = ""
        var hits = 0
        for (index, question) in questions.enumerated() {
            transcript += "Interviewer: \(question)\n"
            let result = try await client.generate(
                apiKey: key, references: references, recentTranscript: transcript,
                currentPartial: "", otherSpeakerText: question,
                sessionContext: "Fictional librarian interview \(references.revision)",
                purpose: .interview, basedOnSequence: index + 1, webSearchMode: .disabled
            )
            let u = result.usage
            print("CACHE_SAMPLE \(index + 1) \(u.inputTokens) \(u.cachedInputTokens) \(u.cacheWriteTokens) \(u.outputTokens) \(u.reasoningTokens) \(result.generationMilliseconds) \(u.requestCount) \(result.outcome.rawValue)")
            if u.cachedInputTokens > 0 { hits += 1 }
            let cue = try XCTUnwrap(result.suggestion)
            let answer = ([cue.preamble].compactMap { $0 } + cue.beats.map(\.point)).joined(separator: " ")
            transcript += "Candidate: \(answer)\n"
        }
        XCTAssertGreaterThan(hits, 0)
    }
}

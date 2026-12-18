import XCTest
@testable import PUnderclass

final class InterviewSourceCheckTests: XCTestCase {
    func testResumeCheckDetectsSameSizeEditAndRemoval() async throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("txt")
        defer { try? FileManager.default.removeItem(at: file) }
        let text = "First"
        try text.write(to: file, atomically: true, encoding: .utf8)
        let inputs = InterviewSourceCheck.Inputs(
            resume: ReferenceResumeSource(
                filePath: file.path, citationPath: file.lastPathComponent,
                contentDigest: ReferencePreparationDigest.hash([text]),
                sourceByteCount: text.utf8.count
            ),
            library: ReferenceLibraryState(), webSources: []
        )
        let initial = await inputs.inspect()
        XCTAssertEqual(initial.resume, .unchanged)
        XCTAssertNil(initial.limitSummary)
        try "Other".write(to: file, atomically: true, encoding: .utf8)
        let edited = await inputs.inspect()
        XCTAssertEqual(edited.resume, .changed)
        try FileManager.default.removeItem(at: file)
        let missing = await inputs.inspect()
        XCTAssertEqual(missing.resume, .unavailable)
    }

    func testFailedRescanAndMissingFolderOverrideCachedIndex() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let index = try ReferenceLibraryScanner().scan(folderURL: folder)
        func check(_ phase: ReferenceLibraryPhase) async -> InterviewSourceCheck {
            await InterviewSourceCheck.Inputs(
                resume: nil,
                library: ReferenceLibraryState(folderURL: folder, phase: phase, snapshot: index),
                webSources: []
            ).inspect()
        }
        let failed = await check(.failed("Scan failed"))
        XCTAssertTrue(failed.folderUnavailable)
        let restored = await check(.ready)
        XCTAssertFalse(restored.folderUnavailable)
        try FileManager.default.removeItem(at: folder)
        let removed = await check(.ready)
        XCTAssertTrue(removed.folderUnavailable)
    }

    func testCachedPageAtLimitIsFlaggedWithoutFetching() async throws {
        var page = ReferenceWebSource(url: try XCTUnwrap(URL(string: "https://example.invalid/")))
        page.content = String(repeating: "a", count: ReferenceWebContentClient.maximumCharacters)
        page.status = .ready
        let result = await InterviewSourceCheck.Inputs(
            resume: nil, library: ReferenceLibraryState(), webSources: [page]
        ).inspect()
        XCTAssertTrue(result.webAtLimit)
        XCTAssertEqual(result.shortenedCount, 0)
        XCTAssertNotNil(result.limitSummary)
    }

    func testPreparationLimitsMatchSelectedDocuments() async throws {
        let documents = (0..<6).map { index in
            ReferenceDocument(
                relativePath: "\(index).txt", kind: .text,
                content: String(repeating: "x", count: 80_001),
                sourceByteCount: 80_001, isTruncated: false
            )
        }
        let index = ReferenceLibrarySnapshot(
            folderURL: FileManager.default.temporaryDirectory, documents: documents,
            revision: "test", indexedAt: Date(), ignoredFileCount: 0, issues: []
        )
        let check = await InterviewSourceCheck.Inputs(
            resume: nil,
            library: ReferenceLibraryState(folderURL: index.folderURL, phase: .ready, snapshot: index),
            webSources: []
        ).inspect()
        let selected = try ReferencePreparationClient.combinedReferences(
            localReferences: index, webSources: []
        )
        XCTAssertEqual(selected.totalCharacters, 360_000)
        XCTAssertEqual(check.shortenedCount, 5)
        XCTAssertEqual(check.omittedCount, 1)
        XCTAssertEqual(check.limitSummary, "Source limits · 5 shortened · 1 omitted")
    }
}

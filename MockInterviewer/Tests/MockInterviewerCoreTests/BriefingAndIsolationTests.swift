import XCTest
@testable import MockInterviewerCore

final class BriefingTests: XCTestCase {
    private func load(_ name: String) throws -> ContextDocument {
        try BlindContextPolicy.load(Fixtures.url(name))
    }

    func testInstructionsContainOnlyExplicitInputs() throws {
        let briefing = InterviewerBriefing(
            profile: .genericTechnicalScreener,
            durationMinutes: 25,
            jobDescription: try load("synthetic-job-description.md"),
            resume: try load("synthetic-public-resume.md")
        )
        try briefing.validate()
        let text = briefing.instructions
        XCTAssertTrue(text.contains("# Generic Technical Screener"))
        XCTAssertTrue(text.contains("Senior Backend Engineer — Example Corp (synthetic)"))
        XCTAssertTrue(text.contains("Alex Example (synthetic public resume)"))
        XCTAssertTrue(text.contains("about 25 minutes"))
        XCTAssertTrue(text.contains("Ask exactly one question per turn"))
        XCTAssertTrue(text.contains("ownership, tradeoffs, evidence and testing"))
        XCTAssertTrue(text.contains("Do not give feedback"))
        XCTAssertTrue(text.contains("at most two follow-ups"))
        XCTAssertTrue(text.contains("keep it hypothetical"))
    }

    func testMissingContextIsStatedNotInvented() {
        let text = InterviewerBriefing(profile: .genericTechnicalScreener, durationMinutes: 20).instructions
        XCTAssertTrue(text.contains("Job description\nNot provided"))
        XCTAssertTrue(text.contains("Candidate's resume\nNot provided"))
    }

    func testDurationIsClampedBelowRealtimeSessionCap() {
        XCTAssertEqual(InterviewerBriefing(profile: .genericTechnicalScreener, durationMinutes: 1).durationMinutes, 5)
        XCTAssertEqual(InterviewerBriefing(profile: .genericTechnicalScreener, durationMinutes: 90).durationMinutes, 50)
    }

    func testGenericProfileProbesTheRequestedAreas() {
        let profile = InterviewerProfile.genericTechnicalScreener
        XCTAssertEqual(profile.name, "Generic Technical Screener")
        for area in ["ownership", "tradeoffs", "evidence", "testing"] {
            XCTAssertTrue(profile.markdown.lowercased().contains(area), area)
        }
        XCTAssertTrue(profile.markdown.contains("one short question at a time"))
    }

    func testProfileNameFallsBackToFileName() {
        XCTAssertEqual(InterviewerProfile(fileName: "staff-sre.md", markdown: "no heading").name, "staff-sre")
    }

    func testDisclosureMatchesWhatIsSent() throws {
        let briefing = InterviewerBriefing(
            profile: .genericTechnicalScreener,
            durationMinutes: 20,
            resume: try load("synthetic-public-resume.md")
        )
        let disclosure = DataDisclosure(
            briefing: briefing,
            provider: .openAIRealtime,
            model: "gpt-realtime-2.1",
            transcribeCandidate: false
        ).text
        XCTAssertTrue(disclosure.contains("OpenAI Realtime (gpt-realtime-2.1)"))
        XCTAssertTrue(disclosure.contains("“Generic Technical Screener”"))
        XCTAssertTrue(disclosure.contains("No job description."))
        XCTAssertTrue(disclosure.contains("Resume file “synthetic-public-resume.md”"))
        XCTAssertTrue(disclosure.contains("only while it is your turn"))
        XCTAssertTrue(disclosure.contains("no PermanentUnderclass data"))
        XCTAssertFalse(disclosure.contains("transcribed"))
        XCTAssertTrue(DataDisclosure(
            briefing: briefing, provider: .openAIRealtime, model: "m", transcribeCandidate: true
        ).text.contains("transcribed"))
    }

    func testBlindPolicyRejectsPUDataAndUnsupportedFiles() throws {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let blocked = home.appendingPathComponent("Library/Application Support/PermanentUnderclass/Reference/prep.md")
        XCTAssertFalse(BlindContextPolicy.isAllowed(blocked))
        XCTAssertThrowsError(try BlindContextPolicy.load(blocked)) {
            XCTAssertEqual($0 as? ContextDocumentError, .blockedLocation)
        }

        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("mock-interviewer-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }

        let pdf = temp.appendingPathComponent("resume.pdf")
        try Data("%PDF".utf8).write(to: pdf)
        XCTAssertThrowsError(try BlindContextPolicy.load(pdf)) {
            XCTAssertEqual($0 as? ContextDocumentError, .unsupportedType("pdf"))
        }
        let empty = temp.appendingPathComponent("empty.md")
        try Data("  \n".utf8).write(to: empty)
        XCTAssertThrowsError(try BlindContextPolicy.load(empty)) {
            XCTAssertEqual($0 as? ContextDocumentError, .empty)
        }
        let huge = temp.appendingPathComponent("huge.txt")
        try Data(String(repeating: "x", count: ContextDocument.maximumCharacters + 1).utf8).write(to: huge)
        XCTAssertThrowsError(try BlindContextPolicy.load(huge))
    }
}

final class StorageTests: XCTestCase {
    func testNamespaceIsIndependentFromPermanentUnderclass() {
        XCTAssertEqual(AppNamespace.bundleIdentifier, "com.newtypekk.mockinterviewer")
        XCTAssertNotEqual(AppNamespace.keychainService, "com.newtypekk.punderclass")
        XCTAssertNotEqual(AppNamespace.defaultsSuite, "com.newtypekk.punderclass")
        XCTAssertEqual(KeychainCredentialStore().service, "com.newtypekk.mockinterviewer")
        XCTAssertFalse(ProfileStore.defaultDirectory().path.contains("PermanentUnderclass"))
        XCTAssertTrue(ProfileStore.defaultDirectory().path.hasSuffix("MockInterviewer/Profiles"))
    }

    func testSettingsRoundTripInMemory() {
        // In memory: tests never write preference files.
        let defaults = InMemorySettingsBackingStore()
        let store = SettingsStore(defaults: defaults)
        XCTAssertEqual(store.load(), .defaults)
        XCTAssertEqual(InterviewSettings.defaults.turnMode, .manual, "Manual finish is the default")

        var settings = InterviewSettings.defaults
        settings.turnMode = .patientAuto
        settings.durationMinutes = 35
        settings.voice = "cedar"
        settings.transcribeCandidate = true
        settings.noiseReduction = .nearField
        store.save(settings)
        XCTAssertEqual(store.load(), settings)

        defaults.set(999, forKey: "durationMinutes")
        defaults.set("not-a-voice", forKey: "voice")
        XCTAssertEqual(store.load().durationMinutes, InterviewerBriefing.maximumMinutes)
        XCTAssertEqual(store.load().voice, InterviewSettings.defaults.voice)
    }

    func testProfileStoreSeedsEditsAndConfinesFileNames() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mock-interviewer-profiles-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProfileStore(directory: directory)

        try store.ensureSeeded()
        XCTAssertEqual(try store.listFileNames(), [InterviewerProfile.genericTechnicalScreenerFileName])

        var profile = try store.load(fileName: InterviewerProfile.genericTechnicalScreenerFileName)
        profile.markdown += "\n- Extra probe: incident response.\n"
        try store.save(profile)
        XCTAssertTrue(try store.load(fileName: profile.fileName).markdown.contains("incident response"))

        try store.ensureSeeded()
        XCTAssertTrue(try store.load(fileName: profile.fileName).markdown.contains("incident response"), "Seeding never overwrites edits")

        XCTAssertEqual(try store.newFileName(for: "Generic Technical Screener"), "generic-technical-screener-2.md")
        XCTAssertEqual(try store.newFileName(for: "Staff SRE / Platform"), "staff-sre-platform.md")

        XCTAssertThrowsError(try store.load(fileName: "../escape.md"))
        XCTAssertThrowsError(try store.save(InterviewerProfile(fileName: "/tmp/x.md", markdown: "# x")))
        XCTAssertThrowsError(try store.save(InterviewerProfile(fileName: "notes.txt", markdown: "# x")))
    }
}

final class UtilityTests: XCTestCase {
    func testRedactorRemovesCredentialShapes() {
        let text = "key sk-proj-000000000000 and Bearer 0000.0000-0000 and AIza00000000000000000000000 url?key=placeholder&x=1"
        let redacted = SecretRedactor.redact(text)
        for secret in ["sk-proj-0000", "0000.0000-0000", "AIza0000", "placeholder"] {
            XCTAssertFalse(redacted.contains(secret), secret)
        }
        XCTAssertEqual(SecretRedactor.redact("plain message"), "plain message")
    }

    func testPCM16RoundTripAndClamping() {
        let samples: [Float] = [0, 0.5, -0.5, 1, -1, 2, -2]
        let data = PCM16.encode(samples)
        XCTAssertEqual(data.count, 14)
        XCTAssertEqual(data[2], 0x00)
        XCTAssertEqual(data[3], 0x40, "Little-endian 0x4000 for 0.5")
        let decoded = PCM16.decode(data)
        XCTAssertEqual(decoded[1], 0.5, accuracy: 0.001)
        XCTAssertEqual(decoded[5], 1, accuracy: 0.001)
        XCTAssertEqual(decoded[6], -1, accuracy: 0.001)
        XCTAssertEqual(PCM16.milliseconds(forByteCount: 48_000), 1_000)
        XCTAssertEqual(PCM16.rmsLevel([]), 0)
        XCTAssertEqual(PCM16.rmsLevel([0.5, -0.5]), 0.5, accuracy: 0.0001)
    }
}

/// The only optional shared input is one read-only OpenAI credential.
final class IsolationTests: XCTestCase {
    private func sources() throws -> [(String, String)] {
        let root = Fixtures.packageRoot.appendingPathComponent("Sources")
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        var files: [(String, String)] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            files.append((url.lastPathComponent, try String(contentsOf: url, encoding: .utf8)))
        }
        return files
    }

    func testManifestIsStandalone() throws {
        let manifest = try String(
            contentsOf: Fixtures.packageRoot.appendingPathComponent("Package.swift"),
            encoding: .utf8
        )
        XCTAssertFalse(manifest.contains(".package("), "No package dependencies")
        XCTAssertFalse(manifest.contains("../"), "No references outside MockInterviewer/")
        XCTAssertFalse(manifest.contains("PUnderclass\""))
    }

    func testSourcesUseNoSharedRuntimeChannels() throws {
        let files = try sources()
        XCTAssertGreaterThan(files.count, 5)
        let forbidden = [
            "import PUnderclass",
            "DistributedNotificationCenter",
            "NSPasteboard",
            "NSXPCConnection",
            "CFMessagePort",
            "localhost",
            "127.0.0.1",
            "UserDefaults.standard",
            "kAudioAggregateDevice",
            "CATapDescription",
            "SCStream",
            "OPENAI_API_KEY"
        ]
        for (name, text) in files {
            for token in forbidden {
                // Storage.swift uses the standard domain only when running inside
                // its own bundle (identifier com.newtypekk.mockinterviewer).
                if token == "UserDefaults.standard", name == "Storage.swift" {
                    XCTAssertTrue(text.contains("Bundle.main.bundleIdentifier == AppNamespace.defaultsSuite"))
                    continue
                }
                XCTAssertFalse(text.contains(token), "\(name) contains \(token)")
            }
            if name != "InterviewerBriefing.swift" {
                if name == "Storage.swift" {
                    XCTAssertEqual(text.components(separatedBy: "com.newtypekk.punderclass").count, 2)
                    XCTAssertTrue(text.contains(#"return try read("com.newtypekk.punderclass")"#))
                } else {
                    XCTAssertFalse(text.contains("com.newtypekk.punderclass"), name)
                }
                XCTAssertFalse(text.contains("Application Support/PermanentUnderclass"), name)
            }
        }
    }

    func testSourcesNeverLogSecrets() throws {
        for (name, text) in try sources() {
            for line in text.split(separator: "\n") where line.contains("logger.") || line.contains("print(") {
                XCTAssertFalse(line.localizedCaseInsensitiveContains("key"), "\(name): \(line)")
                XCTAssertFalse(line.localizedCaseInsensitiveContains("authorization"), "\(name): \(line)")
                XCTAssertFalse(line.localizedCaseInsensitiveContains("instructions"), "\(name): \(line)")
            }
        }
    }

    func testBundleHasOwnIdentifierAndMicrophoneDescription() throws {
        let url = Fixtures.packageRoot.appendingPathComponent("AppBundle/Info.plist")
        let plist = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any]
        )
        XCTAssertEqual(plist["CFBundleIdentifier"] as? String, AppNamespace.bundleIdentifier)
        XCTAssertEqual(plist["CFBundleExecutable"] as? String, "mock-interviewer")
        XCTAssertFalse((plist["NSMicrophoneUsageDescription"] as? String ?? "").isEmpty)
        XCTAssertNil(plist["NSAudioCaptureUsageDescription"], "Never captures system audio")
    }
}

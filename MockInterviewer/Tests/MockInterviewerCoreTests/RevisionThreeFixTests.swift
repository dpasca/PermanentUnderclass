import XCTest
@testable import MockInterviewerCore

/// Focused synthetic tests for the revision 3 review fixes.
final class StartConsentTests: XCTestCase {
    private func consent(
        profile: InterviewerProfile = .genericTechnicalScreener,
        minutes: Int = 20,
        job: ContextDocument? = nil,
        resume: ContextDocument? = nil,
        provider: ProviderKind = .openAIRealtime,
        model: String = "gpt-realtime-2.1",
        transcribe: Bool = false
    ) -> StartConsent {
        StartConsent(
            briefing: InterviewerBriefing(profile: profile, durationMinutes: minutes, jobDescription: job, resume: resume),
            provider: provider,
            model: model,
            transcribeCandidate: transcribe
        )
    }

    func testSameLengthProfileEditWithSameHeadingRequiresRenewedConsent() {
        let a = InterviewerProfile(fileName: "screener.md", markdown: "# Screener\nAAAA")
        let b = InterviewerProfile(fileName: "screener.md", markdown: "# Screener\nBBBB")
        let acknowledged = consent(profile: a)
        let current = consent(profile: b)
        XCTAssertEqual(acknowledged.disclosure.text, current.disclosure.text, "The summary cannot tell them apart")
        XCTAssertFalse(StartGate.canStart(acknowledged: acknowledged, current: current))
        XCTAssertTrue(StartGate.canStart(acknowledged: acknowledged, current: consent(profile: a)))
    }

    func testProfileIdentityChangeRequiresRenewedConsent() {
        let a = InterviewerProfile(fileName: "a.md", markdown: "# Same\nbody")
        let b = InterviewerProfile(fileName: "b.md", markdown: "# Same\nbody")
        XCTAssertFalse(StartGate.canStart(acknowledged: consent(profile: a), current: consent(profile: b)))
    }

    func testSameNameSameLengthDocumentReplacementRequiresRenewedConsent() {
        let job1 = ContextDocument(displayName: "jd.md", text: "Role: AAAA")
        let job2 = ContextDocument(displayName: "jd.md", text: "Role: BBBB")
        XCTAssertEqual(consent(job: job1).disclosure.text, consent(job: job2).disclosure.text)
        XCTAssertFalse(StartGate.canStart(acknowledged: consent(job: job1), current: consent(job: job2)))

        let cv1 = ContextDocument(displayName: "cv.md", text: "Synthetic CCCC")
        let cv2 = ContextDocument(displayName: "cv.md", text: "Synthetic DDDD")
        XCTAssertFalse(StartGate.canStart(acknowledged: consent(resume: cv1), current: consent(resume: cv2)))
        XCTAssertFalse(StartGate.canStart(acknowledged: consent(resume: cv1), current: consent()), "Removing a document")
    }

    func testSettingChangesRequireRenewedConsent() {
        let base = consent()
        XCTAssertFalse(StartGate.canStart(acknowledged: base, current: consent(minutes: 25)))
        XCTAssertFalse(StartGate.canStart(acknowledged: base, current: consent(model: "gpt-realtime-2.1-mini")))
        XCTAssertFalse(StartGate.canStart(acknowledged: base, current: consent(transcribe: true)))
        XCTAssertFalse(StartGate.canStart(acknowledged: base, current: consent(provider: .geminiLive)))
    }

    func testFreshDiskReadAfterSameLengthEditIsRejected() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mock-interviewer-consent-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProfileStore(directory: root.appendingPathComponent("MockInterviewer/Profiles", isDirectory: true))
        try store.save(InterviewerProfile(fileName: "screener.md", markdown: "# Screener\nAAAA"))
        let acknowledged = consent(profile: try store.load(fileName: "screener.md"))

        // Edited on disk after the user confirmed: same heading, same length.
        try store.save(InterviewerProfile(fileName: "screener.md", markdown: "# Screener\nBBBB"))
        let fresh = consent(profile: try store.load(fileName: "screener.md"))
        XCTAssertFalse(StartGate.canStart(acknowledged: acknowledged, current: fresh))
    }

    func testConsentNeverRevealsPrivateContent() {
        let secret = consent(
            profile: InterviewerProfile(fileName: "p.md", markdown: "# P\nPRIVATE-SYNTHETIC-PROFILE"),
            resume: ContextDocument(displayName: "cv.md", text: "PRIVATE-SYNTHETIC-RESUME")
        )
        for rendered in [String(describing: secret), String(reflecting: secret), "\(secret)"] {
            XCTAssertEqual(rendered, "StartConsent(redacted)")
        }
        var dumped = ""
        dump(secret, to: &dumped)
        XCTAssertFalse(dumped.contains("PRIVATE-SYNTHETIC"), dumped)
        XCTAssertTrue(Mirror(reflecting: secret).children.isEmpty)
    }
}

// MARK: - Offline audio lifecycle

private struct FakeDeviceError: LocalizedError {
    var errorDescription: String? { "synthetic device error" }
}

/// Records calls and enforces that the player is only started on a running engine.
private final class FakePlaybackEngine: PlaybackEngine {
    var isEngineRunning = false
    var isPlayerPlaying = false
    var outputLatencyMilliseconds = 25
    var failNextStart = false
    var calls: [String] = []
    var playOnStoppedEngine = 0
    var completions: [() -> Void] = []

    func startEngine() throws {
        calls.append("startEngine")
        if failNextStart {
            failNextStart = false
            isEngineRunning = false
            throw FakeDeviceError()
        }
        isEngineRunning = true
    }

    func stopEngine() {
        calls.append("stopEngine")
        isEngineRunning = false
        isPlayerPlaying = false
    }

    func playPlayer() {
        calls.append("playPlayer")
        if !isEngineRunning { playOnStoppedEngine += 1 }
        isPlayerPlaying = isEngineRunning
    }

    func stopPlayer() {
        calls.append("stopPlayer")
        isPlayerPlaying = false
    }

    func schedule(_ samples: [Float], completion: @escaping () -> Void) {
        calls.append("schedule")
        completions.append(completion)
    }
}

private final class FakeCaptureEngine: CaptureEngine {
    var tapInstalled = false
    var engineRunning = false
    var failInstall = false
    var failStart = false
    var calls: [String] = []

    func installTap() throws {
        calls.append("installTap")
        if failInstall { throw FakeDeviceError() }
        tapInstalled = true
    }

    func removeTap() {
        calls.append("removeTap")
        tapInstalled = false
    }

    func startEngine() throws {
        calls.append("startEngine")
        if failStart { throw FakeDeviceError() }
        engineRunning = true
    }

    func stopEngine() {
        calls.append("stopEngine")
        engineRunning = false
    }
}

final class SpeakerPlaybackControllerTests: XCTestCase {
    func testFailedRestartStopsWithoutPlayingOnStoppedEngine() throws {
        let engine = FakePlaybackEngine()
        let speaker = SpeakerPlaybackController(engine: engine)
        var failure: String?
        var drained = 0
        speaker.onFailure = { failure = $0 }
        speaker.onDrained = { drained += 1 }
        try speaker.start()
        speaker.enqueue(pcm(milliseconds: 100), itemID: "i1")

        // Device change: the engine has stopped and cannot restart.
        engine.isEngineRunning = false
        engine.failNextStart = true
        engine.calls.removeAll()
        speaker.handleConfigurationChange()

        XCTAssertEqual(engine.playOnStoppedEngine, 0, "play() must never run on a stopped engine")
        XCTAssertFalse(engine.calls.contains("playPlayer"))
        XCTAssertFalse(speaker.isRunning)
        XCTAssertEqual(failure?.contains("speaker output could not be restarted"), true)
        XCTAssertEqual(failure?.contains("synthetic device error"), true)
        XCTAssertEqual(drained, 0, "A failed device ends practice; no fake drain")

        // Late completions and further calls do nothing.
        engine.completions.forEach { $0() }
        XCTAssertEqual(drained, 0)
        engine.calls.removeAll()
        speaker.enqueue(pcm(milliseconds: 100), itemID: "i2")
        speaker.shutdown()
        XCTAssertTrue(engine.calls.isEmpty)
    }

    func testSuccessfulRestartReportsDrainAndPlaysOnRunningEngine() throws {
        let engine = FakePlaybackEngine()
        let speaker = SpeakerPlaybackController(engine: engine)
        var drained = 0
        speaker.onDrained = { drained += 1 }
        try speaker.start()
        speaker.enqueue(pcm(milliseconds: 100), itemID: "i1")
        engine.isEngineRunning = false
        speaker.handleConfigurationChange()
        XCTAssertTrue(engine.isEngineRunning)
        XCTAssertTrue(engine.isPlayerPlaying)
        XCTAssertEqual(engine.playOnStoppedEngine, 0)
        XCTAssertEqual(drained, 1, "The interrupted turn is reported finished")
        engine.completions.forEach { $0() }
        XCTAssertEqual(drained, 1, "Stale completions from before the restart are ignored")
    }

    func testStopAllAndShutdownNeverRestartPlayback() throws {
        let engine = FakePlaybackEngine()
        let speaker = SpeakerPlaybackController(engine: engine)
        try speaker.start()
        speaker.enqueue(pcm(milliseconds: 100), itemID: "i1")
        engine.completions[0]()
        speaker.enqueue(pcm(milliseconds: 100), itemID: "i1")
        engine.calls.removeAll()

        XCTAssertEqual(speaker.stopAll(itemID: "i1"), 100)
        XCTAssertEqual(engine.calls, ["stopPlayer"], "No implicit play() in stopAll")

        engine.calls.removeAll()
        speaker.shutdown()
        XCTAssertEqual(engine.calls, ["stopPlayer", "stopEngine"])
        XCTAssertEqual(engine.playOnStoppedEngine, 0)
        speaker.shutdown()
        XCTAssertEqual(engine.calls, ["stopPlayer", "stopEngine"], "Idempotent")
    }

    func testEnqueueRestartsPlayerOnlyOnRunningEngineAndReportsStartOnce() throws {
        let engine = FakePlaybackEngine()
        let speaker = SpeakerPlaybackController(engine: engine)
        var latencies: [Int] = []
        speaker.onPlaybackStarted = { latencies.append($0) }
        try speaker.start()
        speaker.stopAll(itemID: nil)
        XCTAssertFalse(engine.isPlayerPlaying)

        speaker.enqueue(pcm(milliseconds: 100), itemID: "i1")
        speaker.enqueue(pcm(milliseconds: 100), itemID: "i1")
        XCTAssertTrue(engine.isPlayerPlaying, "Next enqueue restarts the stopped player")
        XCTAssertEqual(latencies, [25], "Reported once per idle-to-playing transition")

        engine.isEngineRunning = false
        engine.calls.removeAll()
        speaker.enqueue(pcm(milliseconds: 100), itemID: "i1")
        XCTAssertTrue(engine.calls.isEmpty, "Nothing is scheduled or played on a stopped engine")
        XCTAssertEqual(engine.playOnStoppedEngine, 0)
    }

    func testStartFailureLeavesSpeakerStopped() {
        let engine = FakePlaybackEngine()
        engine.failNextStart = true
        let speaker = SpeakerPlaybackController(engine: engine)
        XCTAssertThrowsError(try speaker.start())
        XCTAssertFalse(speaker.isRunning)
        XCTAssertEqual(engine.calls, ["startEngine"])
        XCTAssertEqual(engine.playOnStoppedEngine, 0)
    }
}

final class MicrophoneControllerTests: XCTestCase {
    func testStartFailureRemovesPartiallyInstalledTap() {
        let engine = FakeCaptureEngine()
        engine.failStart = true
        let mic = MicrophoneController(engine: engine)
        XCTAssertThrowsError(try mic.start())
        XCTAssertFalse(engine.tapInstalled, "Tap installed before the failed start is removed")
        XCTAssertFalse(engine.engineRunning)
        XCTAssertFalse(mic.isRunning)
        XCTAssertEqual(engine.calls, ["installTap", "startEngine", "removeTap", "stopEngine"])
    }

    func testInstallFailureDoesNotStartEngine() {
        let engine = FakeCaptureEngine()
        engine.failInstall = true
        let mic = MicrophoneController(engine: engine)
        XCTAssertThrowsError(try mic.start())
        XCTAssertEqual(engine.calls, ["installTap"])
        XCTAssertFalse(mic.isRunning)
    }

    func testRestartFailureCleansUpAndReports() throws {
        let engine = FakeCaptureEngine()
        let mic = MicrophoneController(engine: engine)
        var failure: String?
        mic.onFailure = { failure = $0 }
        try mic.start()

        engine.failStart = true
        engine.calls.removeAll()
        mic.handleConfigurationChange()
        XCTAssertEqual(engine.calls, ["removeTap", "stopEngine", "installTap", "startEngine", "removeTap", "stopEngine"])
        XCTAssertFalse(engine.tapInstalled)
        XCTAssertFalse(engine.engineRunning)
        XCTAssertFalse(mic.isRunning)
        XCTAssertEqual(failure?.contains("microphone could not be restarted"), true)

        engine.calls.removeAll()
        mic.stop()
        mic.handleConfigurationChange()
        XCTAssertTrue(engine.calls.isEmpty, "Stopped mic ignores later device changes")
    }

    func testSuccessfulRestartReinstallsTap() throws {
        let engine = FakeCaptureEngine()
        let mic = MicrophoneController(engine: engine)
        try mic.start()
        mic.handleConfigurationChange()
        XCTAssertTrue(engine.tapInstalled)
        XCTAssertTrue(engine.engineRunning)
        XCTAssertTrue(mic.isRunning)
        mic.stop()
        XCTAssertFalse(engine.tapInstalled)
        XCTAssertFalse(engine.engineRunning)
    }
}

import AppKit
import AVFoundation
import Foundation
import MockInterviewerCore
import UniformTypeIdentifiers

/// Setup state: settings, profiles, explicit context files and the API key
/// status. Context files are held in memory only for the next practice.
@MainActor
final class AppModel: ObservableObject {
    @Published var settings: InterviewSettings {
        didSet { settingsStore.save(settings) }
    }
    @Published private(set) var profiles: [InterviewerProfile] = []
    @Published var jobDescription: ContextDocument?
    @Published var resume: ContextDocument?
    @Published var provider: ProviderKind = .openAIRealtime
    @Published private(set) var hasAPIKey = false
    @Published var setupError: String?
    @Published private(set) var session: PracticeSession?
    let speakerCheck = SpeakerCheck()

    private let settingsStore: SettingsStore
    private let profileStore: ProfileStore
    private let credentials: CredentialStore

    init(
        settingsStore: SettingsStore = SettingsStore(),
        profileStore: ProfileStore = ProfileStore(directory: ProfileStore.defaultDirectory()),
        credentials: CredentialStore = KeychainCredentialStore()
    ) {
        self.settingsStore = settingsStore
        self.profileStore = profileStore
        self.credentials = credentials
        self.settings = settingsStore.load()
        reloadProfiles()
        refreshKeyStatus()
    }

    var profilesDirectory: URL { profileStore.directory }

    /// The exact selected profile, or nil if it no longer exists. There is no
    /// fallback to another profile.
    var selectedProfile: InterviewerProfile? {
        StartGate.selectedProfile(named: settings.selectedProfileFileName, from: profiles)
    }

    var briefing: InterviewerBriefing? {
        guard let profile = selectedProfile else { return nil }
        return makeBriefing(profile: profile)
    }

    private func makeBriefing(profile: InterviewerProfile) -> InterviewerBriefing {
        InterviewerBriefing(
            profile: profile,
            durationMinutes: settings.durationMinutes,
            jobDescription: jobDescription,
            resume: resume
        )
    }

    /// What would be sent right now, from the in-memory selection.
    var consent: StartConsent? {
        briefing.map(makeConsent)
    }

    var disclosure: DataDisclosure? { consent?.disclosure }

    private func makeConsent(_ briefing: InterviewerBriefing) -> StartConsent {
        StartConsent(
            briefing: briefing,
            provider: provider,
            model: settings.model,
            transcribeCandidate: settings.transcribeCandidate
        )
    }

    // MARK: - Profiles

    func reloadProfiles() {
        do {
            try profileStore.ensureSeeded()
            profiles = try profileStore.loadAll()
        } catch {
            setupError = "Could not load profiles: \((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)"
            profiles = []
        }
    }

    func saveProfile(_ profile: InterviewerProfile) {
        do {
            if profile.markdown.count > InterviewerProfile.maximumCharacters {
                throw InterviewerBriefing.BriefingError.profileTooLong(profile.markdown.count)
            }
            try profileStore.save(profile)
            reloadProfiles()
            settings.selectedProfileFileName = profile.fileName
        } catch {
            setupError = error.localizedDescription
        }
    }

    func newProfile() -> InterviewerProfile {
        let fileName = (try? profileStore.newFileName(for: "New Interviewer")) ?? "new-interviewer.md"
        return InterviewerProfile(
            fileName: fileName,
            markdown: "# New Interviewer\n\nDescribe the interviewer, the role, and what to probe.\n"
        )
    }

    func restoreGenericProfile() {
        saveProfile(InterviewerProfile.genericTechnicalScreener)
    }

    func revealProfilesFolder() {
        NSWorkspace.shared.activateFileViewerSelecting([profileStore.directory])
    }

    // MARK: - Explicit context files

    enum ContextSlot { case jobDescription, resume }

    func chooseDocument(for slot: ContextSlot) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.plainText, UTType(filenameExtension: "md") ?? .plainText]
        panel.message = slot == .resume
            ? "Choose a PUBLIC resume (Markdown or text). Only this file is sent."
            : "Choose a job description (Markdown or text). Only this file is sent."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let document = try BlindContextPolicy.load(url)
            switch slot {
            case .jobDescription: jobDescription = document
            case .resume: resume = document
            }
            setupError = nil
        } catch {
            setupError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    // MARK: - Credentials

    func refreshKeyStatus() {
        _ = selectedKey()
    }

    @Published private(set) var keyError: String?

    private func selectedKey() -> String? {
        do {
            let key = try settings.openAIKey(local: credentials)
            hasAPIKey = key != nil
            keyError = nil
            return key
        } catch {
            hasAPIKey = false
            keyError = "Cannot read the selected key. Check Keychain access and retry. \(error.localizedDescription)"
            return nil
        }
    }

    func saveAPIKey(_ key: String) {
        guard !settings.usePermanentUnderclassKey else { return }
        do {
            try credentials.saveOpenAIKey(key)
            setupError = nil
        } catch {
            setupError = error.localizedDescription
        }
        refreshKeyStatus()
    }

    func removeAPIKey() {
        guard !settings.usePermanentUnderclassKey else { return }
        do {
            try credentials.deleteOpenAIKey()
            setupError = nil
        } catch {
            setupError = error.localizedDescription
        }
        refreshKeyStatus()
    }

    // MARK: - Practice

    /// Starts only if `acknowledged` is exactly what will be sent. The selected
    /// profile is re-read from disk first, so an external edit (even one with
    /// the same length), deletion or link swap requires renewed consent.
    func startPractice(acknowledged: StartConsent?) {
        guard session == nil else { return }
        guard provider.isAvailable else {
            setupError = "\(provider.displayName) is not implemented yet."
            return
        }
        let freshProfile: InterviewerProfile
        do {
            freshProfile = try profileStore.load(fileName: settings.selectedProfileFileName)
        } catch {
            reloadProfiles()
            setupError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            return
        }
        let briefing = makeBriefing(profile: freshProfile)
        guard StartGate.canStart(acknowledged: acknowledged, current: makeConsent(briefing)) else {
            reloadProfiles()
            setupError = "What will be sent changed since you reviewed it. Review “What leaves this Mac” and confirm again."
            return
        }
        do {
            try briefing.validate()
        } catch {
            setupError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            return
        }
        guard let key = selectedKey() else {
            setupError = nil
            return
        }
        setupError = nil
        speakerCheck.stop()

        let configuration = ProviderSessionConfiguration(
            model: settings.model,
            voice: settings.voice,
            instructions: briefing.instructions,
            turnMode: settings.turnMode,
            transcribeCandidate: settings.transcribeCandidate,
            noiseReduction: settings.noiseReduction
        )
        let session = PracticeSession(
            provider: OpenAIRealtimeProvider(apiKey: key),
            configuration: configuration,
            plannedDurationSeconds: briefing.durationMinutes * 60,
            echoTailMilliseconds: settings.echoTailMilliseconds
        )
        self.session = session
        Task { await session.start() }
    }

    /// Closes the finished run and discards its in-memory transcript/feedback.
    /// Context files are cleared so the next run needs an explicit selection.
    func closePractice() {
        session?.shutdown()
        session = nil
        jobDescription = nil
        resume = nil
    }

    func shutdown() {
        session?.shutdown()
        speakerCheck.stop()
    }
}

/// Offline speaker check: speaks a fixed phrase with the system voice through
/// the default output so you can confirm PermanentUnderclass hears this app,
/// and compare its recognition time without any network latency.
@MainActor
final class SpeakerCheck: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    static let phrase = "This is the Mock Interviewer speaker check. Tell me about a project you owned end to end."

    @Published private(set) var isSpeaking = false
    @Published private(set) var startedAt: Date?
    @Published private(set) var finishedAt: Date?

    private let synthesizer = AVSpeechSynthesizer()

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func speak() {
        guard !isSpeaking else { return }
        startedAt = nil
        finishedAt = nil
        isSpeaking = true
        synthesizer.speak(AVSpeechUtterance(string: Self.phrase))
    }

    func stop() {
        if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
        isSpeaking = false
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        let now = Date()
        Task { @MainActor in self.startedAt = now }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let now = Date()
        Task { @MainActor in
            self.finishedAt = now
            self.isSpeaking = false
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.isSpeaking = false }
    }
}

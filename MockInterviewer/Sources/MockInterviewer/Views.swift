import MockInterviewerCore
import SwiftUI

struct RootView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Group {
            if let session = model.session {
                PracticeContainerView(session: session, close: model.closePractice)
            } else {
                SetupView(model: model)
            }
        }
        .frame(minWidth: 560, minHeight: 520)
    }
}

// MARK: - Setup

struct SetupView: View {
    @ObservedObject var model: AppModel
    @State private var editingProfile: InterviewerProfile?
    @State private var showingKeySheet = false
    /// Exactly what the user confirmed (in memory only). Any change to what
    /// would be sent no longer matches, so the confirmation lapses.
    @State private var acknowledged: StartConsent?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Mock Interviewer").font(.largeTitle.bold())
                Text("Advance practice only. A blind AI interviewer speaks through your speakers and listens to your mic.")
                    .foregroundStyle(.secondary)

                GroupBox("Interviewer service") {
                    VStack(alignment: .leading, spacing: 8) {
                        Picker("Provider", selection: $model.provider) {
                            ForEach(ProviderKind.allCases) { kind in
                                Text(kind.displayName).tag(kind).disabled(!kind.isAvailable)
                            }
                        }
                        Toggle("Use PermanentUnderclass’s OpenAI key", isOn: Binding(
                            get: { model.settings.usePermanentUnderclassKey },
                            set: { enabled in
                                acknowledged = nil
                                model.setupError = nil
                                model.settings.usePermanentUnderclassKey = enabled
                                model.refreshKeyStatus()
                            }
                        ))
                        Text("Reads the saved OpenAI key only. Usage is billed to that key. Your separate key stays saved.")
                            .font(.caption).foregroundStyle(.secondary)
                        HStack {
                            if let error = model.keyError {
                                Text(error).foregroundStyle(.red)
                            } else if model.settings.usePermanentUnderclassKey {
                                Text(model.hasAPIKey ? "Using PermanentUnderclass’s saved key" :
                                    "Save an OpenAI key in PermanentUnderclass → Settings → API Keys, then retry.")
                            } else {
                                Text(model.hasAPIKey ? "Using Mock Interviewer’s saved key" : "No OpenAI key")
                            }
                            Spacer()
                            Button("Retry") { model.refreshKeyStatus() }
                            if !model.settings.usePermanentUnderclassKey {
                                Button(model.hasAPIKey ? "Replace…" : "Add key…") { showingKeySheet = true }
                                if model.hasAPIKey {
                                    Button("Remove", role: .destructive) { model.removeAPIKey() }
                                }
                            }
                        }
                    }
                    .padding(6)
                }

                GroupBox("Interviewer") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Picker("Profile", selection: $model.settings.selectedProfileFileName) {
                                ForEach(model.profiles) { profile in
                                    Text(profile.name).tag(profile.fileName)
                                }
                            }
                            Button("Edit…") { editingProfile = model.selectedProfile }
                                .disabled(model.selectedProfile == nil)
                            Button("New…") { editingProfile = model.newProfile() }
                        }
                        if model.selectedProfile == nil {
                            Text("The selected profile is missing. Choose a profile before starting.")
                                .font(.caption).foregroundStyle(.red)
                        }
                        HStack {
                            Button("Reveal profiles folder") { model.revealProfilesFolder() }
                            Button("Reload") { model.reloadProfiles() }
                            Button("Restore generic screener") { model.restoreGenericProfile() }
                        }
                        .buttonStyle(.link)
                        Stepper(
                            "Duration: \(model.settings.durationMinutes) min",
                            value: $model.settings.durationMinutes,
                            in: InterviewerBriefing.minimumMinutes...InterviewerBriefing.maximumMinutes,
                            step: 5
                        )
                        Picker("Answer ends", selection: $model.settings.turnMode) {
                            ForEach(TurnMode.allCases) { Text($0.displayName).tag($0) }
                        }
                        Picker("Voice", selection: $model.settings.voice) {
                            ForEach(OpenAIRealtimeCodec.supportedVoices, id: \.self) { Text($0).tag($0) }
                        }
                        DisclosureGroup("Advanced") {
                            VStack(alignment: .leading) {
                                Toggle("Transcribe my answers for the post-practice review", isOn: $model.settings.transcribeCandidate)
                                Picker("Mic noise reduction", selection: $model.settings.noiseReduction) {
                                    Text("Off").tag(ProviderSessionConfiguration.NoiseReduction.off)
                                    Text("Near field (headset)").tag(ProviderSessionConfiguration.NoiseReduction.nearField)
                                    Text("Far field (laptop/desk mic)").tag(ProviderSessionConfiguration.NoiseReduction.farField)
                                }
                                Stepper(
                                    "Echo guard after interviewer speaks: \(model.settings.echoTailMilliseconds) ms",
                                    value: $model.settings.echoTailMilliseconds,
                                    in: 0...3_000,
                                    step: 100
                                )
                                TextField("Model", text: $model.settings.model)
                            }
                            .padding(.top, 4)
                        }
                    }
                    .padding(6)
                }

                GroupBox("Optional context (chosen explicitly, not remembered)") {
                    VStack(alignment: .leading, spacing: 8) {
                        documentRow("Job description", document: model.jobDescription, slot: .jobDescription) {
                            model.jobDescription = nil
                        }
                        documentRow("Public resume", document: model.resume, slot: .resume) {
                            model.resume = nil
                        }
                        Text("Markdown or plain text only. Do not choose private prep notes.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(6)
                }

                GroupBox("Speaker check (offline)") {
                    SpeakerCheckView(check: model.speakerCheck)
                        .padding(6)
                }

                if let disclosure = model.disclosure {
                    GroupBox("What leaves this Mac") {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(disclosure.text)
                                .font(.callout)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                            Toggle(
                                "I have read what will be sent",
                                isOn: Binding(
                                    get: { StartGate.canStart(acknowledged: acknowledged, current: model.consent) },
                                    set: { acknowledged = $0 ? model.consent : nil }
                                )
                            )
                            .focusable(false)
                        }
                        .padding(6)
                    }
                }

                if let error = model.setupError {
                    Text(error).foregroundStyle(.red)
                }

                HStack {
                    Spacer()
                    // No keyboard shortcut: Return must never start a paid session
                    // before the disclosure has been read and confirmed.
                    Button("Start practice") {
                        model.startPractice(acknowledged: acknowledged)
                        acknowledged = nil
                    }
                    .controlSize(.large)
                    .focusable(false)
                    .disabled(
                        !model.hasAPIKey
                            || model.selectedProfile == nil
                            || !model.provider.isAvailable
                            || !StartGate.canStart(acknowledged: acknowledged, current: model.consent)
                    )
                }
            }
            .padding(24)
        }
        .sheet(item: $editingProfile) { profile in
            ProfileEditorView(profile: profile) { saved in
                model.saveProfile(saved)
                editingProfile = nil
            } cancel: {
                editingProfile = nil
            }
        }
        .sheet(isPresented: $showingKeySheet) {
            APIKeySheet { key in
                model.saveAPIKey(key)
                showingKeySheet = false
            } cancel: {
                showingKeySheet = false
            }
        }
    }

    private func documentRow(
        _ title: String,
        document: ContextDocument?,
        slot: AppModel.ContextSlot,
        clear: @escaping () -> Void
    ) -> some View {
        HStack {
            Text(title).frame(width: 120, alignment: .leading)
            if let document {
                Text("\(document.displayName) — \(document.text.count) chars")
                    .lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Remove", action: clear)
            } else {
                Text("None").foregroundStyle(.secondary)
                Spacer()
            }
            Button("Choose…") { model.chooseDocument(for: slot) }
        }
    }
}

struct SpeakerCheckView: View {
    @ObservedObject var check: SpeakerCheck

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Button(check.isSpeaking ? "Speaking…" : "Play speaker check") { check.speak() }
                    .disabled(check.isSpeaking)
                Text("Local system voice, no network or API use. Use it to confirm PermanentUnderclass hears this app.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let started = check.startedAt {
                Text("Synthesizer reported start \(TimeFormat.clock(started))"
                    + (check.finishedAt.map { " · finish \(TimeFormat.clock($0))" } ?? "")
                    + " (callback times, not measured at the speaker)")
                    .font(.caption.monospacedDigit())
                    .textSelection(.enabled)
            }
        }
    }
}

struct ProfileEditorView: View {
    @State var profile: InterviewerProfile
    let save: (InterviewerProfile) -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading) {
            Text("Edit \(profile.fileName)").font(.headline)
            TextEditor(text: $profile.markdown)
                .font(.body.monospaced())
                .frame(minWidth: 560, minHeight: 380)
            HStack {
                Text("\(profile.markdown.count)/\(InterviewerProfile.maximumCharacters) characters")
                    .font(.caption)
                    .foregroundStyle(profile.markdown.count > InterviewerProfile.maximumCharacters ? .red : .secondary)
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Save") { save(profile) }.keyboardShortcut("s")
            }
        }
        .padding()
    }
}

struct APIKeySheet: View {
    @State private var key = ""
    let save: (String) -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("OpenAI API key").font(.headline)
            Text("Stored only in Mock Interviewer's own Keychain item (service \(AppNamespace.keychainService)). It is never shown or logged.")
                .font(.caption).foregroundStyle(.secondary)
            SecureField("sk-…", text: $key).frame(width: 420)
            HStack {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Save") {
                    save(key)
                    key = ""
                }
                .keyboardShortcut(.defaultAction)
                .disabled(key.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding()
    }
}

// MARK: - Practice

struct PracticeContainerView: View {
    @ObservedObject var session: PracticeSession
    let close: () -> Void

    var body: some View {
        switch session.phase {
        case .ended, .failed:
            ReviewView(session: session, close: close)
        default:
            RunningView(session: session)
        }
    }
}

struct RunningView: View {
    @ObservedObject var session: PracticeSession

    var body: some View {
        VStack(spacing: 24) {
            Spacer()
            Image(systemName: symbol)
                .font(.system(size: 64))
                .foregroundStyle(tint)
                .symbolEffect(.pulse, isActive: session.phase == .interviewerSpeaking || session.phase == .interviewerThinking)
            Text(title).font(.title.bold())
            Text(subtitle).foregroundStyle(.secondary).multilineTextAlignment(.center)

            Text("\(TimeFormat.minutes(session.elapsedSeconds)) / \(TimeFormat.minutes(session.plannedDurationSeconds))")
                .font(.title2.monospacedDigit())
                .foregroundStyle(session.isWrapUpPending ? .orange : .primary)

            MicMeter(level: session.phase == .listening ? session.micLevel : 0, active: session.phase == .listening)
                .frame(width: 260, height: 10)

            if let notice = session.notice {
                Text(notice).foregroundStyle(.orange).multilineTextAlignment(.center)
            }

            HStack(spacing: 16) {
                // Not focusable: with Full Keyboard Access, Space would otherwise
                // press whichever button has focus (possibly End practice).
                Button(finishTitle) { session.finishAnswer() }
                    .keyboardShortcut(.space, modifiers: [])
                    .focusable(false)
                    .controlSize(.large)
                    .disabled(!finishEnabled)
                Button("End practice", role: .destructive) { session.endPractice() }
                    .keyboardShortcut(.escape, modifiers: [])
                    .focusable(false)
                    .controlSize(.large)
            }
            Spacer()
        }
        .padding(32)
    }

    private var title: String {
        switch session.phase {
        case .idle, .connecting: "Connecting…"
        case .interviewerThinking: "Interviewer is thinking…"
        case .interviewerSpeaking: "Interviewer speaking"
        case .echoSettling: "Your turn in a moment…"
        case .listening: "Listening"
        case .ended: "Ended"
        case .failed: "Stopped"
        }
    }

    private var subtitle: String {
        switch session.phase {
        case .listening:
            "Take your time — pauses are fine. Press Space when you have finished your answer."
        case .interviewerSpeaking:
            "Your mic is muted while the interviewer speaks. Space skips to your answer."
        default:
            " "
        }
    }

    private var symbol: String {
        switch session.phase {
        case .listening: "mic.fill"
        case .interviewerSpeaking: "speaker.wave.3.fill"
        case .interviewerThinking, .echoSettling, .connecting, .idle: "ellipsis.circle"
        default: "stop.circle"
        }
    }

    private var tint: Color {
        session.phase == .listening ? .green : .accentColor
    }

    private var finishTitle: String {
        session.phase == .interviewerSpeaking ? "Skip to my answer (Space)" : "Finish answer (Space)"
    }

    private var finishEnabled: Bool {
        session.phase == .listening || session.phase == .interviewerSpeaking
    }
}

struct MicMeter: View {
    let level: Float
    let active: Bool

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.2))
                Capsule()
                    .fill(active ? Color.green : Color.secondary)
                    .frame(width: proxy.size.width * CGFloat(min(1, sqrt(level) * 1.6)))
            }
        }
        .accessibilityLabel(active ? "Microphone level" : "Microphone muted")
    }
}

struct ReviewView: View {
    @ObservedObject var session: PracticeSession
    let close: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(headline).font(.title.bold())
                if case .failed(let message) = session.phase {
                    Text(message).foregroundStyle(.red)
                }
                Text("Elapsed \(TimeFormat.minutes(session.elapsedSeconds)). Nothing from this practice is saved; it is discarded when you close this view.")
                    .foregroundStyle(.secondary)

                GroupBox("Feedback (after practice only)") {
                    VStack(alignment: .leading, spacing: 8) {
                        switch session.feedback {
                        case .notRequested:
                            Text("Optional. Asks the same interviewer session for written feedback on this conversation.")
                                .font(.callout).foregroundStyle(.secondary)
                        case .requested:
                            ProgressView("Writing feedback…")
                        case .ready(let text):
                            Text((try? AttributedString(
                                markdown: text,
                                options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
                            )) ?? AttributedString(text))
                            .textSelection(.enabled)
                        case .failed(let message):
                            Text(message).foregroundStyle(.orange)
                        }
                        if session.canRequestFeedback {
                            Button("Get written feedback") { session.requestFeedback() }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
                }

                if !session.transcript.isEmpty {
                    GroupBox("Transcript") {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(session.transcript) { entry in
                                Text("\(entry.speaker == .interviewer ? "Interviewer" : "You")\(entry.interrupted ? " (interrupted)" : ""): \(entry.text)")
                                    .textSelection(.enabled)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(6)
                    }
                }

                GroupBox("Timeline (this Mac's clock; see README for measuring by hand)") {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(session.timeline.enumerated()), id: \.offset) { _, event in
                            Text("\(TimeFormat.clock(event.at))  \(event.kind.rawValue)")
                                .font(.caption.monospacedDigit())
                        }
                    }
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
                }

                HStack {
                    Spacer()
                    Button("Close and discard", action: close).keyboardShortcut(.defaultAction)
                }
            }
            .padding(24)
        }
    }

    private var headline: String {
        switch session.phase {
        case .ended(.timeUp): "Time's up — practice complete"
        case .ended(.user): "Practice ended"
        default: "Practice stopped"
        }
    }
}

enum TimeFormat {
    static func minutes(_ seconds: Int) -> String {
        String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private static let clockFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    static func clock(_ date: Date) -> String {
        clockFormatter.string(from: date)
    }
}

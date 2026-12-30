import CoreAudio
import Darwin
import Foundation

/// Verifies process-tap creation under the signed app identity without opening
/// WebSockets or requiring a person to press Start Listening.
final class MeetingCaptureSelfTestRunner {
    static let argument = "--meeting-capture-self-test"
    static var isRequested: Bool {
        CommandLine.arguments.contains(argument)
    }

    private var capture: ProcessTapCapture?
    private var microphone: (any LiveMicrophoneCapturing)?
    private var local = TrackTelemetry()
    private var remote = TrackTelemetry()
    private var isFinished = false

    func start() {
        do {
            if Self.argumentValue == "--both-tracks" {
                try startBothTracks()
                return
            }
            let processes = try AudioProcessCatalog.load()
            let targetName = Self.argumentValue
            let target = targetName.flatMap { requestedName in
                processes.first(where: { $0.name == requestedName })
            } ?? processes.first(where: \.isProducingOutput) ?? processes.first

            guard let target else {
                finish(success: false, message: "No Core Audio process is available.")
                return
            }
            log(
                "target name=\(target.name) pid=\(target.pid) "
                    + "object_id=\(target.id) output=\(target.isProducingOutput)"
            )

            let capture = ProcessTapCapture()
            self.capture = capture
            try capture.start(processObjectID: target.id) { [weak self] _ in
                DispatchQueue.main.async { [weak self] in self?.remote.packets += 1 }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self else { return }
                self.finish(
                    success: self.remote.packets > 0,
                    message: "process_tap=created packets=\(self.remote.packets)"
                )
            }
        } catch {
            finish(success: false, message: error.localizedDescription)
        }
    }

    // Play speech from a separate process during this check. Discard PCM
    // after conversion and report only packet counts and signal presence.
    private func startBothTracks() throws {
        let output = AudioTrackPipeline(
            label: "SelfTest.Output", onChunk: { _ in },
            onTelemetry: { [weak self] in self?.remote = $0 }
        )
        let input = AudioTrackPipeline(
            label: "SelfTest.Input", onChunk: { _ in },
            onTelemetry: { [weak self] in self?.local = $0 }
        )
        let tap = ProcessTapCapture()
        capture = tap
        try tap.start(processObjectID: nil, onBuffer: output.submit)
        let mic: any LiveMicrophoneCapturing = CommandLine.arguments.contains("--fallback")
            ? CaptureSessionMicrophoneCapture() : MicrophoneCapture()
        microphone = mic
        mic.start(
            onBuffer: input.submit, onFirstBuffer: {},
            onConfigurationChange: {}, onStall: {}
        ) { [weak self] result in
            if case let .failure(error) = result {
                DispatchQueue.main.async {
                    self?.finish(success: false, message: error.localizedDescription)
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 7) { [weak self] in
            guard let self else { return }
            let micSignal = self.local.lastSignalAt != nil
            let outputSignal = self.remote.lastSignalAt != nil
            self.finish(
                success: micSignal && outputSignal,
                message: "mic_packets=\(self.local.packets) mic_signal=\(micSignal) "
                    + "output_packets=\(self.remote.packets) output_signal=\(outputSignal)"
            )
        }
    }

    private static var argumentValue: String? {
        guard
            let index = CommandLine.arguments.firstIndex(of: argument),
            CommandLine.arguments.indices.contains(index + 1)
        else {
            return nil
        }
        return CommandLine.arguments[index + 1]
    }

    private func finish(success: Bool, message: String) {
        guard !isFinished else { return }
        isFinished = true
        microphone?.stop()
        capture?.stop()
        capture = nil
        log("RESULT \(success ? "PASS" : "FAIL") \(message)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            _exit(success ? EXIT_SUCCESS : EXIT_FAILURE)
        }
    }

    private func log(_ message: String) {
        let line = "MEETING_CAPTURE_SELF_TEST \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        FileHandle.standardError.write(data)
    }
}

import AVFoundation
import SpielCore
import SwiftUI

extension VoiceSetupFlow.Environment {
    /// The real microphone, speaker model and profile file.
    static func live(diarizer: SpeakerDiarizer) -> Self {
        let capture = AudioCapture()
        var env = Self(
            authorized: { AudioCapture.microphoneAuthorization() == .authorized },
            requestAccess: { await AudioCapture.requestMicrophoneAccess() },
            openMicrophone: { uid, handler in
                capture.preferredDeviceUID = uid
                try capture.start(handler: handler)
                return capture.activeDeviceName
            },
            closeMicrophone: { capture.stop() },
            prepareModel: { try await diarizer.prepare() },
            modelReady: { await diarizer.isReady },
            enroll: { try await diarizer.enroll(samples: $0) },
            loadProfile: { VoiceProfile.load() },
            saveProfile: { try $0.save() },
            deleteProfile: { VoiceProfile.delete() })
        #if DEBUG
        env.applyTestHooks()
        #endif
        return env
    }

    #if DEBUG
    /// Dev builds only, for a Mac where nobody can speak or click the permission prompt:
    ///   SPIEL_VOICE_TEST_FILE   an audio file, played in as the microphone in real time
    ///   SPIEL_VOICE_TEST_OPEN   seconds the "microphone" takes to open
    ///   SPIEL_VOICE_TEST_MODEL  seconds until the model is ready; "fail" = fails while the file
    ///                           /tmp/spiel-voice-model-fails exists
    private mutating func applyTestHooks() {
        let vars = ProcessInfo.processInfo.environment
        if let path = vars["SPIEL_VOICE_TEST_FILE"], let audio = try? AudioCapture.loadFile(at: URL(fileURLWithPath: path)) {
            let delay = vars["SPIEL_VOICE_TEST_OPEN"].flatMap(Double.init) ?? 0
            let feed = TestFeed(audio)
            authorized = { true }
            openMicrophone = { _, handler in
                Thread.sleep(forTimeInterval: delay)
                feed.start(handler)
                return "Test File"
            }
            closeMicrophone = { feed.stop() }
        }
        if let model = vars["SPIEL_VOICE_TEST_MODEL"] {
            let real = prepareModel
            let due = Date().addingTimeInterval(Double(model) ?? 0)
            prepareModel = {
                if model == "fail" {
                    try await Task.sleep(nanoseconds: 500_000_000)
                    if FileManager.default.fileExists(atPath: "/tmp/spiel-voice-model-fails") { throw URLError(.notConnectedToInternet) }
                } else {
                    // Counted from when the window is made, so calls that overlap end together, as the real ones do.
                    try await Task.sleep(nanoseconds: UInt64(max(0, due.timeIntervalSinceNow) * 1e9))
                }
                try await real()
            }
        }
    }

    private final class TestFeed: @unchecked Sendable {
        private let audio: [Float]
        private let queue = DispatchQueue(label: "voice-test-feed")
        private var timer: DispatchSourceTimer?
        init(_ audio: [Float]) { self.audio = audio }
        func start(_ handler: @escaping @Sendable ([Float]) -> Void) {
            queue.sync {
                var at = 0
                let begin = Date()
                let t = DispatchSource.makeTimerSource(queue: queue)
                t.schedule(deadline: .now(), repeating: 0.02)
                t.setEventHandler { [audio] in
                    // By the clock: the timer itself fires late.
                    while Double(at) / 16_000 < Date().timeIntervalSince(begin) {
                        let end = at + 320
                        handler(end <= audio.count ? Array(audio[at..<end]) : [Float](repeating: 0, count: 320))
                        at = end
                    }
                }
                t.resume()
                timer = t
            }
            DiagnosticLog.write("voice setup: test microphone on")
        }
        func stop() {
            queue.sync { timer?.cancel(); timer = nil }
            DiagnosticLog.write("voice setup: test microphone off")
        }
    }
    #endif
}

/// Your Voice (2.11, rebuilt after 2.12): he reads a short text once, and his lines in
/// labelled transcripts say "Me". The order of events is `VoiceSetupFlow`'s.
///
/// The window is one fixed size: the status panel sits right above the text and always
/// has room for its longest message, so nothing moves or gets cut off between phases.
struct VoiceSetupView: View {
    @ObservedObject var flow: VoiceSetupFlow
    let close: () -> Void

    static let passage = """
    Spiel keeps my meetings on this Mac and writes down what everyone says. \
    I'm reading this so it can recognise my voice. I usually talk about plans, \
    numbers and next steps, and sometimes I ask a lot of questions. \
    The weather today is fine, and the coffee is better than yesterday. \
    That should be plenty for it to learn how I sound.
    """

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Read a short text aloud once, and Spiel labels your lines “Me” in transcripts. It keeps a voice print made of numbers, never the recording.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            statusPanel
            Text(Self.passage)
                .font(.title3)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.1)))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(flow.phase == .recording ? Color.green : .clear, lineWidth: 2))
            buttons
        }
        .padding(20)
        .frame(width: 540)
        .fixedSize()
    }

    // MARK: Status

    private struct Status {
        var icon: String
        var color: Color
        var title: String
        var detail: String
    }

    private var status: Status {
        switch flow.phase {
        case .idle:
            if let p = flow.profile {
                return Status(icon: "checkmark.circle.fill", color: .green, title: "Your voice is set up",
                              detail: "Saved \(p.createdAt.formatted(date: .abbreviated, time: .shortened)). Your lines are labelled “Me”. Record again if Spiel often misses you.")
            }
            return Status(icon: "person.wave.2", color: .secondary, title: "Not set up yet",
                          detail: "Click Start, wait for “Speak now”, then read the text below at your normal pace. It takes about 25 seconds.")
        case .waiting(let asking):
            return Status(icon: "hourglass", color: .orange, title: "Wait… don't read yet",
                          detail: asking ? "macOS is asking if Spiel may use the microphone. Click Allow." : "Turning on the microphone.")
        case .recording:
            let detail: String
            if flow.hearsNothing {
                detail = "Spiel can't hear you. Is \(flow.microphoneName ?? "the microphone") the right microphone?"
            } else if flow.canFinish {
                detail = "Click Done when you reach the end."
            } else {
                detail = "Read the text below aloud."
            }
            return Status(icon: "mic.fill", color: flow.hearsNothing ? .orange : .green, title: "Speak now", detail: detail)
        case .learning(let ready):
            return Status(icon: "waveform", color: .accentColor, title: "You can stop reading",
                          detail: ready ? "Learning your voice…" : "Getting the speaker model ready (about 21 MB, first time only), then learning your voice…")
        case .saved:
            let s = Int((flow.profile?.speechSeconds ?? 0).rounded())
            let short = (flow.profile?.speechSeconds ?? 0) < VoiceSetupFlow.fullReadingSeconds
            return Status(icon: "checkmark.circle.fill", color: .green, title: "Saved. Your voice is set up",
                          detail: short
                              ? "It was a short reading (\(s) seconds of speech). It works, but reading the whole text helps Spiel recognise you: click Record Again."
                              : "Your lines in new transcripts will be labelled “Me”. You can close this window.")
        case .failed(let p):
            return Status(icon: "exclamationmark.triangle.fill", color: .orange,
                          title: flow.profile == nil ? "Not saved" : "Not saved. Your earlier voice print is still in use",
                          detail: p.message)
        }
    }

    private var statusPanel: some View {
        ZStack(alignment: .topLeading) {
            // Invisible: every message there is, and the recording row under a two-line
            // one, so the panel is always tall enough and never changes size.
            ForEach(Array(VoiceSetupFlow.Problem.all.enumerated()), id: \.offset) { _, p in
                panel(Status(icon: "mic.fill", color: .clear, title: "Not saved", detail: p.message)).hidden()
            }
            panel(Status(icon: "mic.fill", color: .clear, title: "Speak now", detail: "1\n2"), recording: true).hidden()
            panel(status, recording: flow.phase == .recording)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(status.color.opacity(0.14)))
    }

    private func panel(_ s: Status, recording: Bool = false) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: s.icon).font(.title).foregroundStyle(s.color).frame(width: 34)
            VStack(alignment: .leading, spacing: 4) {
                Text(s.title).font(.title2.bold())
                Text(s.detail).fixedSize(horizontal: false, vertical: true)
                if recording { recordingRow }
            }
            Spacer(minLength: 0)
        }
    }

    private var recordingRow: some View {
        HStack(spacing: 10) {
            VoiceLevel(level: flow.level)
            Text("\(Int(flow.elapsed)) s").monospacedDigit().foregroundStyle(.secondary)
        }
        .frame(height: 16)
    }

    // MARK: Buttons

    private var buttons: some View {
        HStack {
            if flow.profile != nil, !flow.isBusy {
                Button("Forget My Voice", role: .destructive) { flow.forget() }
            }
            Spacer()
            switch flow.phase {
            case .waiting:
                Button("Cancel") { flow.cancel() }.keyboardShortcut(.cancelAction)
            case .learning:
                ProgressView().controlSize(.small)
                Button("Cancel") { flow.cancel() }.keyboardShortcut(.cancelAction)
            case .recording:
                Button("Cancel") { flow.cancel() }.keyboardShortcut(.cancelAction)
                Button("Done") { flow.finishReading() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!flow.canFinish)
            case .saved:
                Button("Record Again") { flow.start() }
                Button("Close") { close() }.keyboardShortcut(.defaultAction)
            case .failed:
                Button("Close") { close() }
                Button("Try Again") { flow.tryAgain() }.keyboardShortcut(.defaultAction)
            case .idle:
                Button("Close") { close() }
                Button(flow.profile == nil ? "Start" : "Record Again") { flow.start() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .frame(height: 24)
    }
}

/// A row of bars that fills with his voice.
private struct VoiceLevel: View {
    let level: Float
    private let bars = 24

    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<bars, id: \.self) { i in
                Capsule()
                    .fill(Float(i) < level * Float(bars) ? Color.green : Color.secondary.opacity(0.25))
                    .frame(width: 6, height: 14)
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Microphone level")
        .accessibilityValue("\(Int(level * 100)) %")
    }
}

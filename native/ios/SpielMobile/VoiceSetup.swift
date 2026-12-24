import AVFoundation
import SwiftUI

/// Settings → Your Voice (0.6): about 20 s of the owner reading a short text, turned
/// into a voice profile (numbers from the on-device speaker model, never audio) so
/// their lines in labelled transcripts say "Me". Everything stays on the iPhone.
@MainActor
final class VoiceSetupModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case preparingModel
        case recording
        case analysing
        case done
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var level: Float = 0
    @Published private(set) var elapsed: Double = 0
    @Published private(set) var profile: VoiceProfile? = VoiceProfile.load()

    /// How long to record; the text takes about this long at a normal pace.
    static let target: Double = 20
    static let prompt = """
    Spiel keeps my meetings on this phone and writes down what everyone says. \
    I'm reading this so it can recognise my voice. I usually talk about plans, \
    numbers and next steps, and sometimes I ask a lot of questions. \
    The weather today is fine, and the coffee is better than yesterday. \
    That should be plenty for it to learn how I sound.
    """

    private let diarizer: SpeakerDiarizer
    private let capture = AudioCapture()
    private let meter = LevelMeter()
    private var recorder: AudioRecorder?
    private var url: URL?
    private var timer: Timer?
    private var started: Date?

    init(diarizer: SpeakerDiarizer) {
        self.diarizer = diarizer
        #if DEBUG
        capture.feedOverride = ProcessInfo.processInfo.environment["SPIEL_ENROLL_FEED_FILE"]
        #endif
    }

    var isBusy: Bool { [.preparingModel, .recording, .analysing].contains(phase) }

    func start() {
        guard !isBusy else { return }
        Task {
            guard await AVAudioApplication.requestRecordPermission() else {
                phase = .failed("Spiel needs the microphone to hear your voice. Turn it on in Settings → Spiel Listen.")
                return
            }
            // The speaker model (~21 MB) is the same one the labels use.
            if !(await diarizer.isReady) {
                phase = .preparingModel
                do { try await diarizer.prepare() } catch {
                    phase = .failed("The speaker model didn't download. Check the internet connection and try again.")
                    DiagnosticLog.write("voice setup: speaker model did not load")
                    return
                }
            }
            record()
        }
    }

    private func record() {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("voice-\(UUID().uuidString).caf")
        do { recorder = try AudioRecorder(url: u, kind: .labels) } catch {
            phase = .failed("Couldn't start recording.")
            return
        }
        url = u
        let rec = recorder, meter = self.meter
        do {
            try capture.start { [weak self] samples in
                rec?.append(samples)
                if let l = meter.feed(samples) {
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.level = l } }
                }
            }
        } catch {
            cleanUp()
            phase = .failed("The microphone didn't start.")
            return
        }
        started = Date()
        elapsed = 0
        phase = .recording
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let started = self.started else { return }
                self.elapsed = Date().timeIntervalSince(started)
                if self.elapsed >= Self.target { self.finishRecording() }
            }
        }
    }

    /// Stops early (tap Done) or at the target length, then builds the profile.
    func finishRecording() {
        guard phase == .recording else { return }
        timer?.invalidate(); timer = nil
        capture.stop()
        meter.reset(); level = 0
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        phase = .analysing
        let rec = recorder, d = diarizer
        recorder = nil
        Task {
            await Task.detached { rec?.finish() }.value
            guard let url else { phase = .failed("Nothing was recorded."); return }
            defer { cleanUp() }
            do {
                switch try await d.enroll(url) {
                case .success(let p):
                    try p.save()
                    profile = p
                    phase = .done
                    DiagnosticLog.write("voice setup: saved (\(Int(p.speechSeconds)) s of speech)")
                case .failure(let e):
                    phase = .failed(e.description)
                    DiagnosticLog.write("voice setup: rejected (\(String(describing: e).prefix(12)))")
                }
            } catch {
                phase = .failed("Spiel couldn't analyse the recording. Try again.")
                DiagnosticLog.write("voice setup: failed")
            }
        }
    }

    func cancel() {
        if phase == .recording {
            timer?.invalidate(); timer = nil
            capture.stop()
            let rec = recorder
            recorder = nil
            rec?.finish()
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            cleanUp()
        }
        if phase != .analysing { phase = .idle }
    }

    func delete() {
        VoiceProfile.delete()
        profile = nil
        phase = .idle
        DiagnosticLog.write("voice setup: deleted")
    }

    private func cleanUp() {
        if let url { try? FileManager.default.removeItem(at: url) }
        url = nil
        started = nil
    }
}

struct VoiceSetupSheet: View {
    @StateObject private var voice: VoiceSetupModel
    @Environment(\.dismiss) private var dismiss

    init(diarizer: SpeakerDiarizer) {
        _voice = StateObject(wrappedValue: VoiceSetupModel(diarizer: diarizer))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    header
                    switch voice.phase {
                    case .recording: recordingView
                    case .preparingModel: busy("Getting the speaker model ready (about 21 MB, once)…")
                    case .analysing: busy("Learning your voice…")
                    case .done: doneView
                    case .failed(let why): failedView(why)
                    case .idle: idleView
                    }
                }
                .padding(20)
            }
            .themed()
            .navigationTitle("Your Voice")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { voice.cancel(); dismiss() }.disabled(voice.phase == .analysing)
                }
            }
            .interactiveDismissDisabled(voice.isBusy)
            #if DEBUG
            .onAppear { if ProcessInfo.processInfo.environment["SPIEL_AUTOENROLL"] == "1" { voice.start() } }
            #endif
        }
        .preferredColorScheme(.dark)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("So your lines say “Me”").font(.title3.weight(.bold))
            Text("Read a short text aloud for about 20 seconds. Spiel turns it into a voice fingerprint (a list of numbers, not a recording) and uses it to find you in labelled transcripts. It stays on this iPhone and never leaves it.")
                .font(.callout).foregroundStyle(Theme.dim)
        }
    }

    private var idleView: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let p = voice.profile {
                Label("Your voice is set up (\(p.createdAt.formatted(date: .abbreviated, time: .omitted))).", systemImage: "checkmark.seal.fill")
                    .foregroundStyle(Theme.cyan)
                Button { voice.start() } label: { Label("Record Again", systemImage: "arrow.counterclockwise") }
                    .buttonStyle(.bordered)
                Button(role: .destructive) { voice.delete() } label: { Label("Delete My Voice", systemImage: "trash") }
                    .buttonStyle(.bordered)
            } else {
                Text("Somewhere quiet, on your own, phone at the distance you'd hold it in a meeting.")
                    .font(.footnote).foregroundStyle(Theme.dim)
                Button { voice.start() } label: {
                    Label("Start Reading", systemImage: "mic.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
            }
        }
    }

    private var recordingView: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(VoiceSetupModel.prompt)
                .font(.system(size: 22, weight: .medium, design: .rounded))
                .padding(16)
                .background(Theme.cyan.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
            HStack(spacing: 12) {
                Image(systemName: "waveform").foregroundStyle(Theme.cyan)
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.1))
                        Capsule().fill(LinearGradient(colors: [Theme.cyan, Theme.violet], startPoint: .leading, endPoint: .trailing))
                            .frame(width: g.size.width * CGFloat(voice.level))
                    }
                }
                .frame(height: 8)
                .animation(.linear(duration: 0.08), value: voice.level)
            }
            ProgressView(value: min(voice.elapsed, VoiceSetupModel.target), total: VoiceSetupModel.target)
                .tint(Theme.cyan)
            HStack {
                Text("\(Int(max(0, VoiceSetupModel.target - voice.elapsed).rounded(.up))) s left")
                    .font(.footnote.monospacedDigit()).foregroundStyle(Theme.dim)
                Spacer()
                Button("Finished Reading") { voice.finishRecording() }
                    .buttonStyle(.bordered)
                    .disabled(voice.elapsed < VoiceProfile.minSpeechSeconds + 2)
            }
        }
    }

    private func busy(_ text: String) -> some View {
        HStack(spacing: 12) { ProgressView(); Text(text).foregroundStyle(Theme.dim) }
    }

    private var doneView: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Got it. Your lines will say “Me” in labelled meetings from now on.", systemImage: "checkmark.seal.fill")
                .foregroundStyle(Theme.cyan)
            Text("If Spiel isn't sure a voice is yours, it leaves it as Speaker 1, 2… rather than guess.")
                .font(.footnote).foregroundStyle(Theme.dim)
            Button { voice.start() } label: { Label("Record Again", systemImage: "arrow.counterclockwise") }
                .buttonStyle(.bordered)
        }
    }

    private func failedView(_ why: String) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(why, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Button { voice.start() } label: { Label("Try Again", systemImage: "arrow.counterclockwise") }
                .buttonStyle(.borderedProminent)
        }
    }
}

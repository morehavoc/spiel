import AVFoundation
import AppKit
import SpielCore
import SwiftUI

/// 2.11: Listen's audio — exactly the samples the transcript was made from (mic +
/// system audio, pauses in neither; or a transcribed file's own audio) — written to a temp 16 kHz mono Float32 CAF,
/// so the speaker model's times line up with the segments' raw offsets. Deleted
/// once the labels are done. Never leaves the Mac.
final class PCMTap: @unchecked Sendable {
    let url: URL
    private var file: AVAudioFile?
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private let queue = DispatchQueue(label: "com.morehavoc.spiel.pcm-tap")
    private(set) var failed = false
    private(set) var frames = 0

    init(prefix: String) throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString).caf")
        file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
    }

    /// From the audio thread; the write happens on the tap's own queue, in order.
    func write(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        queue.async { [self] in
            guard let file, !failed,
                  let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else { return }
            buf.frameLength = buf.frameCapacity
            samples.withUnsafeBufferPointer { buf.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
            do { try file.write(from: buf); frames += samples.count } catch { failed = true }
        }
    }

    /// Waits for queued writes and closes the file.
    func finish() { queue.sync { file = nil } }

    func discard() { finish(); try? FileManager.default.removeItem(at: url) }

    var seconds: Double { Double(frames) / 16_000 }
}

/// Menu → Label Speakers: on by default. Labels are added after Stop, and after
/// Transcribe Audio File. (The key predates files; renaming it would lose the choice.)
enum SpeakerLabelSetting {
    static let key = "listenLabelSpeakers"
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}

// MARK: - Your Voice (Mac)

/// Your Voice… (2.11, same as Spiel Listen 0.6 on iPhone): about 20 s of him reading
/// a short text, turned into a voice profile (numbers from the on-device speaker
/// model, never audio) so his lines in labelled transcripts say "Me".
@MainActor
final class VoiceSetupModel: ObservableObject {
    enum Phase: Equatable { case idle, preparingModel, recording, analysing, done, failed(String) }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var elapsed: Double = 0
    @Published private(set) var profile: VoiceProfile? = VoiceProfile.load()

    static let target: Double = 20
    static let prompt = """
    Spiel keeps my meetings on this Mac and writes down what everyone says. \
    I'm reading this so it can recognise my voice. I usually talk about plans, \
    numbers and next steps, and sometimes I ask a lot of questions. \
    The weather today is fine, and the coffee is better than yesterday. \
    That should be plenty for it to learn how I sound.
    """

    let diarizer: SpeakerDiarizer
    /// The app must not be listening while this records (same mic).
    var canStart: () -> Bool = { true }
    var preferredDeviceUID: () -> String? = { nil }
    var close: () -> Void = {}
    private let capture = AudioCapture()
    private var tap: PCMTap?
    private var timer: Timer?
    private var started: Date?

    init(diarizer: SpeakerDiarizer) { self.diarizer = diarizer }

    var isBusy: Bool { [.preparingModel, .recording, .analysing].contains(phase) }

    func refresh() { if !isBusy { profile = VoiceProfile.load() } }

    func start() {
        guard !isBusy else { return }
        guard canStart() else { phase = .failed("Stop Listen or dictation first; Your Voice uses the same microphone."); return }
        Task {
            if AudioCapture.microphoneAuthorization() != .authorized {
                guard await AudioCapture.requestMicrophoneAccess() else {
                    phase = .failed("Spiel needs the microphone to hear your voice (System Settings → Privacy & Security → Microphone).")
                    return
                }
            }
            if !(await diarizer.isReady) {
                phase = .preparingModel
                do { try await diarizer.prepare() } catch {
                    phase = .failed("The speaker model (about 21 MB) didn't download. Check the internet connection and try again.")
                    DiagnosticLog.write("voice setup: speaker model did not load: \(error)")
                    return
                }
            }
            record()
        }
    }

    private func record() {
        do { tap = try PCMTap(prefix: "spiel-voice") } catch {
            phase = .failed("Couldn't start recording.")
            return
        }
        let t = tap
        capture.preferredDeviceUID = preferredDeviceUID()
        do { try capture.start(handler: { t?.write($0) }) } catch {
            tap?.discard(); tap = nil
            phase = .failed("The microphone didn't start: \(error)")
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

    func finishRecording() {
        guard phase == .recording else { return }
        timer?.invalidate(); timer = nil
        capture.stop()
        phase = .analysing
        let t = tap, d = diarizer
        tap = nil
        Task {
            guard let t else { phase = .failed("Nothing was recorded."); return }
            await Task.detached { t.finish() }.value
            defer { t.discard() }
            do {
                switch try await d.enroll(t.url) {
                case .success(let p):
                    try p.save()
                    profile = p
                    phase = .done
                    DiagnosticLog.write("voice setup: saved (\(Int(p.speechSeconds)) s of speech)")
                case .failure(let e):
                    phase = .failed(e.description)
                    DiagnosticLog.write("voice setup: rejected (\(e))")
                }
            } catch {
                phase = .failed("Spiel couldn't analyse the recording. Try again.")
                DiagnosticLog.write("voice setup: failed: \(error)")
            }
        }
    }

    func cancel() {
        if phase == .recording {
            timer?.invalidate(); timer = nil
            capture.stop()
            tap?.discard(); tap = nil
        }
        if phase != .analysing { phase = .idle }
    }

    func forget() {
        VoiceProfile.delete()
        profile = nil
        phase = .idle
        DiagnosticLog.write("voice setup: profile deleted")
    }
}

struct VoiceSetupView: View {
    @ObservedObject var model: VoiceSetupModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Your Voice").font(.headline)
            Text("Read this aloud at a normal pace (about 20 seconds). Spiel keeps only a voice print made of numbers, never the recording, and labels your lines “Me” in Listen transcripts.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text(VoiceSetupModel.prompt)
                .font(.title3)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.1)))
            status
            HStack {
                if model.profile != nil, !model.isBusy {
                    Button("Forget My Voice", role: .destructive) { model.forget() }
                }
                Spacer()
                switch model.phase {
                case .recording:
                    Button("Cancel") { model.cancel() }
                    Button("Done") { model.finishRecording() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(model.elapsed < VoiceProfile.minSpeechSeconds + 2)
                case .preparingModel, .analysing:
                    ProgressView().controlSize(.small)
                default:
                    Button("Close") { model.cancel(); model.close() }
                    Button(model.profile == nil ? "Start Reading" : "Record Again") { model.start() }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 480)
    }

    @ViewBuilder private var status: some View {
        switch model.phase {
        case .idle:
            Text(model.profile == nil ? "Not set up yet." : "Set up. Your lines are labelled “Me”.")
                .foregroundStyle(.secondary)
        case .preparingModel: Text("Getting the speaker model ready…")
        case .recording:
            ProgressView(value: min(model.elapsed, VoiceSetupModel.target), total: VoiceSetupModel.target) {
                Text("Listening… \(Int(model.elapsed)) s")
            }
        case .analysing: Text("Learning your voice…")
        case .done: Label("Done. Your lines will be labelled “Me”.", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed(let why): Label(why, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
    }
}

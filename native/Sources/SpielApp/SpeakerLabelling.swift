import AVFoundation
import AppKit
import SpielCore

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

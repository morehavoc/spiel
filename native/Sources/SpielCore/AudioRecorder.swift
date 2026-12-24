import AVFoundation
import Foundation

/// Writes the samples the transcriber hears (16 kHz mono) to a file as they arrive.
/// Writes happen on its own serial queue, never on the audio thread.
///
/// Both formats stay readable if the app is killed mid-meeting. An `.m4a` does not:
/// its index is only written when the file is closed, so a kill leaves nothing a
/// player can open. A kept recording is therefore written as `.recording` and put
/// into its `.m4a` afterwards by `RecordingFile.finish`.
public final class AudioRecorder: @unchecked Sendable {
    public enum Kind: Sendable {
        /// The kept recording: AAC (~32 kbit/s, 14 MB an hour) in an ADTS stream, where
        /// every 64 ms packet carries its own header.
        case recording
        /// 16-bit PCM in a .caf for the speaker pass after Stop (~115 MB an hour, a temp
        /// file deleted once the labels are in).
        case labels
    }

    public let url: URL
    private let queue = DispatchQueue(label: "com.morehavoc.spiel.recorder")
    private var file: AVAudioFile?
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    public private(set) var error: String?

    public init(url: URL, kind: Kind) throws {
        self.url = url
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let settings: [String: Any]
        switch kind {
        case .labels:
            settings = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 16_000,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
            ]
        case .recording:
            settings = [
                AVAudioFileTypeKey: kAudioFileAAC_ADTSType,
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 16_000,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 32_000,
            ]
        }
        file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
    }

    /// Safe from any thread; order is preserved by the serial queue.
    public func append(_ samples: [Float]) {
        queue.async { [self] in
            guard let file, !samples.isEmpty,
                  let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else { return }
            buf.frameLength = AVAudioFrameCount(samples.count)
            samples.withUnsafeBufferPointer { buf.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
            do { try file.write(from: buf) } catch {
                self.error = "\(error)"
                self.file = nil
            }
        }
    }

    /// Waits until everything appended so far has been handed to the file.
    public func flush() { queue.sync {} }

    /// Closes the file (AVAudioFile finalises on release). Waits for queued writes.
    public func finish() {
        queue.sync { file = nil }
    }
}

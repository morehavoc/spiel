import AudioToolbox
import Foundation

/// Turns the crash-safe stream a meeting is recorded to (`AudioRecorder.Kind.recording`)
/// into the `.m4a` kept beside the transcript. The AAC packets are copied as they are,
/// not re-encoded: no quality is lost, and an hour takes well under a second.
public enum RecordingFile {
    public enum FinishError: Error, CustomStringConvertible {
        /// The stream holds no audio at all (killed before the first packet).
        case empty
        case audio(String, OSStatus)
        case move(Int32)
        public var description: String {
            switch self {
            case .empty: return "the recording holds no audio"
            case .audio(let what, let status): return "\(what) failed (\(status))"
            case .move(let e): return "could not move the recording into place (errno \(e))"
            }
        }
    }

    /// Samples Apple's AAC encoder puts before the first real one. An ADTS stream has
    /// nowhere to say so; without this the .m4a would play 0.13 s late.
    static let primingFrames: Int32 = 2112

    /// Copies `stream` into a new .m4a at `destination`, then deletes `stream`.
    /// `destination` appears whole or not at all, and the stream is deleted only once
    /// it is there, so a finish cut short at any point can simply be run again.
    /// Returns the recording's length in seconds.
    @discardableResult
    public static func finish(_ stream: URL, to destination: URL, beforeMove: () -> Void = {}) throws -> TimeInterval {
        let fm = FileManager.default
        let part = stream.appendingPathExtension("part")
        try? fm.removeItem(at: part)
        let seconds: TimeInterval
        do { seconds = try copyPackets(from: stream, to: part) } catch {
            try? fm.removeItem(at: part)
            throw error
        }
        beforeMove()
        do { try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true) } catch {
            try? fm.removeItem(at: part)
            throw error
        }
        guard rename(part.path, destination.path) == 0 else {
            let e = errno
            try? fm.removeItem(at: part)
            throw FinishError.move(e)
        }
        try? fm.removeItem(at: stream)
        return seconds
    }

    private static func check(_ status: OSStatus, _ what: String) throws {
        guard status == noErr else { throw FinishError.audio(what, status) }
    }

    private static func copyPackets(from stream: URL, to part: URL) throws -> TimeInterval {
        let bytes = try FileManager.default.attributesOfItem(atPath: stream.path)[.size] as? Int
        var source: AudioFileID?
        let opened = AudioFileOpenURL(stream as CFURL, .readPermission, kAudioFileAAC_ADTSType, &source)
        // Killed before the first whole packet was written: there is nothing to open.
        if opened != noErr, let bytes, bytes < 512 { throw FinishError.empty }
        try check(opened, "open")
        guard let source else { throw FinishError.audio("open", -1) }
        defer { AudioFileClose(source) }

        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout.size(ofValue: format))
        try check(AudioFileGetProperty(source, kAudioFilePropertyDataFormat, &size, &format), "read format")
        var maxPacket: UInt32 = 0
        size = UInt32(MemoryLayout.size(ofValue: maxPacket))
        try check(AudioFileGetProperty(source, kAudioFilePropertyPacketSizeUpperBound, &size, &maxPacket), "read packet size")
        guard maxPacket > 0, format.mSampleRate > 0, format.mFramesPerPacket > 0 else { throw FinishError.audio("read format", -1) }
        var cookieSize: UInt32 = 0
        try check(AudioFileGetPropertyInfo(source, kAudioFilePropertyMagicCookieData, &cookieSize, nil), "read codec settings")
        var cookie = [UInt8](repeating: 0, count: Int(cookieSize))
        try check(AudioFileGetProperty(source, kAudioFilePropertyMagicCookieData, &cookieSize, &cookie), "read codec settings")

        var created: AudioFileID?
        try check(AudioFileCreateWithURL(part as CFURL, kAudioFileM4AType, &format, .eraseFile, &created), "create")
        guard let out = created else { throw FinishError.audio("create", -1) }
        var open = true
        defer { if open { AudioFileClose(out) } }
        try check(AudioFileSetProperty(out, kAudioFilePropertyMagicCookieData, cookieSize, cookie), "write codec settings")

        let batch: UInt32 = 512
        var buffer = [UInt8](repeating: 0, count: Int(batch * maxPacket))
        var packets = [AudioStreamPacketDescription](repeating: .init(), count: Int(batch))
        var at: Int64 = 0
        while true {
            var bytes = UInt32(buffer.count), count = batch
            let status = AudioFileReadPacketData(source, false, &bytes, &packets, at, &count, &buffer)
            // A packet cut in half by the kill is the end of the recording, not an error,
            // but only at the very end: anything else would silently shorten a good file.
            if status != noErr, status != kAudioFileEndOfFileError { throw FinishError.audio("read", status) }
            if count == 0 { break }
            try check(AudioFileWritePackets(out, false, bytes, packets, at, &count, buffer), "write")
            at += Int64(count)
        }
        guard at > 0 else { throw FinishError.empty }
        let frames = at * Int64(format.mFramesPerPacket)
        let priming = min(Int64(primingFrames), frames)
        var table = AudioFilePacketTableInfo(mNumberValidFrames: frames - priming, mPrimingFrames: Int32(priming), mRemainderFrames: 0)
        try check(AudioFileSetProperty(out, kAudioFilePropertyPacketTableInfo, UInt32(MemoryLayout.size(ofValue: table)), &table), "write length")
        // The index is written here, so a full disk can still fail this last step.
        open = false
        try check(AudioFileClose(out), "close")
        return Double(frames - priming) / format.mSampleRate
    }
}

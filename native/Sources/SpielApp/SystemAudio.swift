import AVFoundation
import CoreAudio
import CoreMedia
import Foundation
import ScreenCaptureKit
import SpielCore

/// Listen's system audio: what the Mac is playing — the other people on a call
/// heard through headphones — at 16 kHz mono, Spiel's own audio excluded.
///
/// 2.11: on macOS 14.2+ it comes from a Core Audio process tap, which needs only
/// the "System Audio Recording" permission and does not turn on the screen-
/// recording indicator. Older systems keep 2.10's ScreenCaptureKit stream (which
/// needs Screen Recording and shows the indicator while Listen runs).
///
/// 2.11 also fixes the stuck indicator: `start()` awaits the system for a second
/// or two, and a Stop or Pause in that window used to find nothing to stop, after
/// which the capture came up anyway and ran until Spiel quit. Every start now
/// carries a generation; a stop bumps it, and a start that lands after its
/// generation has moved on tears itself down at once.
///
/// The microphone stays the clock: each mic buffer takes the same number of
/// samples from this FIFO and adds them (`mix`). Missing system samples are
/// silence; a backlog past `maxBacklog` drops its oldest samples so the two
/// streams cannot drift apart by more than that.
final class SystemAudioCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    static let enabledKey = "listenSystemAudio"
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    /// Process taps exist from macOS 14.2. Below that, ScreenCaptureKit.
    static var usesProcessTap: Bool {
        if #available(macOS 14.2, *) { return true }
        return false
    }

    /// What this way of capturing needs before `start()`; the tap asks for its own
    /// permission the first time it starts, so it never needs Screen Recording.
    static var needsScreenRecording: Bool { !usesProcessTap }

    private var stream: SCStream?
    private var tap: AnyObject?   // ProcessTap on 14.2+
    private let queue = DispatchQueue(label: "com.morehavoc.spiel.system-audio")
    private let lock = NSLock()
    private var fifo: [Float] = []
    private let maxBacklog = 16_000 / 2   // 0.5 s
    /// Bumped by every start and stop; a start whose number is stale gives up.
    private var generation = 0
    private var _isRunning = false
    var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return _isRunning }
    /// Samples that were not silence since the last start (the tap delivers zeros,
    /// not an error, when its permission is off; the log says so at stop).
    private var heard = 0
    /// Set when the capture stopped on its own (permission revoked, display gone).
    /// Called on a system queue, hence `@Sendable` (see AudioCapture.start).
    var onStopped: (@Sendable (String) -> Void)?

    private func bump() -> Int { lock.lock(); defer { lock.unlock() }; generation += 1; return generation }
    private func current(_ g: Int) -> Bool { lock.lock(); defer { lock.unlock() }; return generation == g }

    func start() async throws {
        if isRunning { return }
        let g = bump()
        clear()
        if #available(macOS 14.2, *) {
            // Off the async pool: the first start blocks until he answers the
            // System Audio Recording prompt.
            let q = queue
            let t: ProcessTap = try await withCheckedThrowingContinuation { cont in
                DispatchQueue.global(qos: .userInitiated).async {
                    do { cont.resume(returning: try ProcessTap(queue: q) { [weak self] in self?.append($0) }) }
                    catch { cont.resume(throwing: error) }
                }
            }
            guard current(g) else {
                t.close()
                DiagnosticLog.write("system audio: start landed after a stop — closed it")
                return
            }
            lock.withLock { tap = t; _isRunning = true; heard = 0 }
            DiagnosticLog.write("system audio: capture started (process tap)")
            return
        }
        guard CGPreflightScreenCaptureAccess() else { throw ScreenCapture.Failure.noPermission }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first else { throw ScreenCapture.Failure.noDisplay }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 16_000
        config.channelCount = 1
        // Video cannot be switched off; make it as cheap as it gets.
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 10, timescale: 1)
        config.queueDepth = 3
        let s = SCStream(filter: filter, configuration: config, delegate: self)
        try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        guard current(g) else { return }
        try await s.startCapture()
        guard current(g) else {
            try? await s.stopCapture()
            DiagnosticLog.write("system audio: start landed after a stop — stopped it")
            return
        }
        lock.withLock { stream = s; _isRunning = true; heard = 0 }
        DiagnosticLog.write("system audio: capture started (ScreenCaptureKit)")
    }

    /// Safe at any time, including while a start is still in flight.
    func stop() {
        _ = bump()
        lock.lock()
        let s = stream, t = tap, was = _isRunning, h = heard
        stream = nil; tap = nil; _isRunning = false
        lock.unlock()
        if let s { Task { try? await s.stopCapture() } }
        if #available(macOS 14.2, *), let t = t as? ProcessTap { t.close() }
        clear()
        if was { DiagnosticLog.write("system audio: capture stopped (\(h > 0 ? "heard sound" : "all silent — nothing played, or System Audio Recording is off for Spiel"))") }
    }

    private func clear() { lock.lock(); fifo.removeAll(keepingCapacity: true); lock.unlock() }

    private func append(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        lock.lock()
        if heard == 0, samples.contains(where: { abs($0) > 1e-6 }) { heard = 1 }
        fifo.append(contentsOf: samples)
        if fifo.count > maxBacklog { fifo.removeFirst(fifo.count - maxBacklog) }
        lock.unlock()
    }

    /// Adds the next `mic.count` system samples to `mic`, clamped to ±1.
    func mix(_ mic: [Float]) -> [Float] {
        lock.lock()
        let n = min(mic.count, fifo.count)
        guard n > 0 else { lock.unlock(); return mic }
        var out = mic
        for i in 0..<n { out[i] = max(-1, min(1, out[i] + fifo[i])) }
        fifo.removeFirst(n)
        lock.unlock()
        return out
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sampleBuffer.isValid else { return }
        var samples: [Float] = []
        try? sampleBuffer.withAudioBufferList { abl, _ in
            guard let first = abl.first, let data = first.mData else { return }
            let count = Int(first.mDataByteSize) / MemoryLayout<Float>.size
            let p = data.bindMemory(to: Float.self, capacity: count)
            let channels = max(1, Int(first.mNumberChannels))
            if channels == 1 {
                samples = Array(UnsafeBufferPointer(start: p, count: count))
            } else {
                // Interleaved: average to mono.
                let frames = count / channels
                samples = (0..<frames).map { f in
                    var sum: Float = 0
                    for c in 0..<channels { sum += p[f * channels + c] }
                    return sum / Float(channels)
                }
            }
        }
        append(samples)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DiagnosticLog.write("system audio: stream stopped: \(error.localizedDescription)")
        lock.lock()
        let mine = self.stream === stream
        if mine { self.stream = nil; _isRunning = false }
        lock.unlock()
        if mine { onStopped?(error.localizedDescription) }
    }
}

/// A global Core Audio tap on everything the Mac plays except Spiel itself, read
/// through a private aggregate device and converted to 16 kHz mono Float32.
@available(macOS 14.2, *)
final class ProcessTap: @unchecked Sendable {
    enum Failure: Error, CustomStringConvertible {
        case coreAudio(String, OSStatus)
        case format
        var description: String {
            switch self {
            case .coreAudio(let what, let st): return "\(what) failed (\(st))"
            case .format: return "unreadable tap format"
            }
        }
    }

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var closed = false
    private let lock = NSLock()

    init(queue: DispatchQueue, deliver: @escaping @Sendable ([Float]) -> Void) throws {
        do { try open(queue: queue, deliver: deliver) } catch { close(); throw error }
    }

    private func open(queue: DispatchQueue, deliver: @escaping @Sendable ([Float]) -> Void) throws {
        var exclude: [AudioObjectID] = []
        if let me = Self.processObject(pid: getpid()) { exclude.append(me) }
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: exclude)
        desc.name = "Spiel Listen"
        desc.isPrivate = true
        desc.muteBehavior = .unmuted
        var st = AudioHardwareCreateProcessTap(desc, &tapID)
        guard st == noErr else { throw Failure.coreAudio("create tap", st) }

        // The tap's own format (usually 48 kHz Float32 stereo).
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        st = AudioObjectGetPropertyData(tapID, &addr, 0, nil, &size, &asbd)
        guard st == noErr else { throw Failure.coreAudio("read tap format", st) }
        guard let inFormat = AVAudioFormat(streamDescription: &asbd),
              let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: inFormat, to: outFormat) else { throw Failure.format }

        let outputUID = try Self.defaultOutputUID()
        let dict: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Spiel Listen",
            kAudioAggregateDeviceUIDKey: "com.morehavoc.spiel.listen.\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true,
                                               kAudioSubTapUIDKey: desc.uuid.uuidString]],
        ]
        st = AudioHardwareCreateAggregateDevice(dict as CFDictionary, &aggregateID)
        guard st == noErr else { throw Failure.coreAudio("create aggregate device", st) }

        st = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, queue) { _, inData, _, _, _ in
            let frames = Int(inData.pointee.mBuffers.mDataByteSize) / Int(asbd.mBytesPerFrame == 0 ? 4 : asbd.mBytesPerFrame)
            guard frames > 0,
                  let inBuf = AVAudioPCMBuffer(pcmFormat: inFormat, bufferListNoCopy: inData, deallocator: nil) else { return }
            let cap = AVAudioFrameCount(Double(inBuf.frameLength) * 16_000 / inFormat.sampleRate) + 32
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: cap) else { return }
            var fed = false
            var err: NSError?
            converter.convert(to: outBuf, error: &err) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true
                status.pointee = .haveData
                return inBuf
            }
            guard err == nil, let ch = outBuf.floatChannelData, outBuf.frameLength > 0 else { return }
            deliver(Array(UnsafeBufferPointer(start: ch[0], count: Int(outBuf.frameLength))))
        }
        guard st == noErr, procID != nil else { throw Failure.coreAudio("create IO proc", st) }
        st = AudioDeviceStart(aggregateID, procID)
        guard st == noErr else { throw Failure.coreAudio("start device", st) }
    }

    /// Idempotent; safe from any thread.
    func close() {
        lock.lock()
        if closed { lock.unlock(); return }
        closed = true
        lock.unlock()
        if aggregateID != kAudioObjectUnknown {
            if let procID {
                AudioDeviceStop(aggregateID, procID)
                AudioDeviceDestroyIOProcID(aggregateID, procID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
    }

    deinit { close() }

    private static func processObject(pid: pid_t) -> AudioObjectID? {
        var pid = pid
        var obj = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        let st = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                                            UInt32(MemoryLayout<pid_t>.size), &pid, &size, &obj)
        return st == noErr && obj != kAudioObjectUnknown ? obj : nil
    }

    private static func defaultOutputUID() throws -> String {
        var dev = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var st = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev)
        guard st == noErr else { throw Failure.coreAudio("find output device", st) }
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        addr.mSelector = kAudioDevicePropertyDeviceUID
        st = AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &uid)
        guard st == noErr, let uid else { throw Failure.coreAudio("read output device UID", st) }
        return uid.takeRetainedValue() as String
    }
}

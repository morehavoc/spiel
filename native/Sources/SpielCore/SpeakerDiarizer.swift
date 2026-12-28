import CoreML
import FluidAudio
import Foundation

/// Tells voices apart in a finished recording (0.6 speaker labels), on the device.
///
/// FluidAudio's offline pipeline (pyannote segmentation + WeSpeaker embeddings +
/// PLDA/VBx clustering): the library's best batch-quality option, and the right fit
/// for labelling after Stop. It is its own model slot
/// (`speaker-diarization`, about 21 MB) in FluidAudio's Models folder, a separate download from any speech model:
/// switching speech models never touches it (`SpeechModel.removeUnusedSpeechModels`
/// deletes only the speech folders it names).
public actor SpeakerDiarizer {

    /// `Repo.diarizer.folderName`: where FluidAudio keeps the offline models.
    public static let repoFolder = Repo.diarizer.folderName

    /// FluidAudio's Models folder (the diarizer repo is a subfolder of it).
    public static var modelsDirectory: URL { OfflineDiarizerModels.defaultModelsDirectory() }
    public static var repoDirectory: URL { modelsDirectory.appendingPathComponent(repoFolder, isDirectory: true) }

    /// The offline model files are on disk (it may still need compiling for this chip).
    public static var isDownloaded: Bool {
        let fm = FileManager.default
        let dir = repoDirectory
        return ModelNames.OfflineDiarizer.requiredModels.allSatisfy {
            fm.fileExists(atPath: dir.appendingPathComponent($0).path)
        }
    }

    /// Bytes the diarizer models take on disk (0 when absent).
    public static var bytesOnDisk: Int64 {
        guard let e = FileManager.default.enumerator(at: repoDirectory, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in e { total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        return total
    }

    /// FluidAudio's manager is a non-Sendable class with async methods; this actor
    /// is its only owner and calls it one job at a time.
    private final class Held: @unchecked Sendable {
        let m: OfflineDiarizerManager
        init(_ m: OfflineDiarizerManager) { self.m = m }
    }
    private var manager: Held?
    /// The load in progress. An actor lets other calls in while it awaits, so a second
    /// `prepare()` joins this one instead of downloading and loading everything again.
    private var loading: Task<Held, Error>?
    public private(set) var loadSeconds: Double?

    public init() {}

    public var isReady: Bool { manager != nil }

    /// Downloads (first time) and compiles the models. Safe to call again.
    public func prepare() async throws {
        if manager != nil { return }
        // Stored here too: this call can resume before the one that started the load does,
        // and its caller goes straight on to use `manager`.
        if let loading { manager = try await loading.value; return }
        let started = Date()
        let task = Task {
            let held = Held(OfflineDiarizerManager(config: Self.config))
            try await held.m.prepareModels(directory: Self.modelsDirectory)
            return held
        }
        loading = task
        defer { loading = nil }
        manager = try await task.value
        loadSeconds = Date().timeIntervalSince(started)
    }

    /// Who spoke when, over a whole file (any format AVFoundation reads; resampled
    /// to 16 kHz and memory-mapped by FluidAudio, so an hour does not sit in RAM).
    public func diarize(_ url: URL, progress: (@Sendable (Int, Int) -> Void)? = nil) async throws -> [SpeakerTurn] {
        try await diarization(url, progress: progress).turns
    }

    /// Same, from 16 kHz mono samples already in memory (tests, short clips).
    public func diarize(samples: [Float]) async throws -> [SpeakerTurn] {
        try await diarization(samples: samples).turns
    }

    /// Who spoke when, plus each voice's mean embedding and speech time (for "Me").
    public func diarization(_ url: URL, progress: (@Sendable (Int, Int) -> Void)? = nil) async throws -> SpeakerDiarization {
        try await prepare()
        guard let manager else { return SpeakerDiarization(turns: [], voices: [:], speechSeconds: [:]) }
        return Self.diarization(try await manager.m.process(url, progressCallback: progress))
    }

    public func diarization(samples: [Float]) async throws -> SpeakerDiarization {
        try await prepare()
        guard let manager else { return SpeakerDiarization(turns: [], voices: [:], speechSeconds: [:]) }
        return Self.diarization(try await manager.m.process(audio: samples))
    }

    /// The owner's voice profile from a ~20 s clip of them reading (Settings → Your Voice).
    public func enroll(_ url: URL) async throws -> Result<VoiceProfile, VoiceProfile.EnrollError> {
        VoiceProfile.enroll(try await diarization(url), model: Self.repoFolder)
    }

    /// Same, from 16 kHz mono samples in memory (the Mac never writes the reading to disk).
    public func enroll(samples: [Float]) async throws -> Result<VoiceProfile, VoiceProfile.EnrollError> {
        VoiceProfile.enroll(try await diarization(samples: samples), model: Self.repoFolder)
    }

    /// Which voice in `d` is the owner's, using the saved profile (nil without one,
    /// or when it came from another model).
    public static func me(in d: SpeakerDiarization, profile: VoiceProfile? = VoiceProfile.load()) -> VoiceProfile.Match? {
        guard let profile, profile.model == repoFolder else { return nil }
        return profile.match(d)
    }

    static func diarization(_ r: DiarizationResult) -> SpeakerDiarization {
        // Speech-time-weighted mean embedding per voice (the library's own
        // speakerDatabase is an unweighted sum; weighting keeps a long turn from
        // counting the same as a half-second one).
        var sum: [String: [Float]] = [:]
        var secs: [String: Double] = [:]
        for s in r.segments {
            let w = Double(max(0, s.durationSeconds))
            secs[s.speakerId, default: 0] += w
            guard !s.embedding.isEmpty else { continue }
            let prev = sum[s.speakerId] ?? [Float](repeating: 0, count: s.embedding.count)
            guard prev.count == s.embedding.count else { continue }
            sum[s.speakerId] = zip(prev, s.embedding).map { $0 + $1 * Float(w) }
        }
        if sum.isEmpty, let db = r.speakerDatabase { sum = db }
        return SpeakerDiarization(turns: turns(r), voices: sum.mapValues(VoiceProfile.normalized), speechSeconds: secs)
    }

    static func turns(_ r: DiarizationResult) -> [SpeakerTurn] {
        if ProcessInfo.processInfo.environment["SPIEL_DIARIZER_DEBUG"] != nil {
            var sum: [String: [Float]] = [:]; var secs: [String: Float] = [:]
            for s in r.segments where !s.embedding.isEmpty {
                let w = s.durationSeconds
                sum[s.speakerId] = zip(sum[s.speakerId] ?? [Float](repeating: 0, count: s.embedding.count), s.embedding).map { $0 + $1 * w }
                secs[s.speakerId, default: 0] += w
            }
            func norm(_ v: [Float]) -> [Float] { let n = sqrt(v.reduce(0) { $0 + $1 * $1 }); return v.map { $0 / max(n, 1e-9) } }
            let ids = sum.keys.sorted()
            for a in ids {
                let line = ids.map { b in String(format: "%.2f", zip(norm(sum[a]!), norm(sum[b]!)).reduce(0) { $0 + $1.0 * $1.1 }) }
                FileHandle.standardError.write("diarizer \(a) \(Int(secs[a] ?? 0)) s: \(line.joined(separator: " "))\n".data(using: .utf8)!)
            }
        }
        return r.segments.map { SpeakerTurn(start: Double($0.startTimeSeconds), end: Double($0.endTimeSeconds), speaker: $0.speakerId) }
            .sorted { $0.start < $1.start }
    }

    /// The library's community defaults (no fixed speaker count), with the AHC cut
    /// at `clusteringThreshold`. `SPIEL_DIARIZER_THRESHOLD` overrides it for tuning.
    static var config: OfflineDiarizerConfig {
        var c = OfflineDiarizerConfig.default
        let env = ProcessInfo.processInfo.environment["SPIEL_DIARIZER_THRESHOLD"].flatMap(Double.init)
        c.clustering.threshold = env ?? clusteringThreshold
        return c
    }

    /// Larger merges more (fewer speakers). FluidAudio's default is 0.6.
    public static let clusteringThreshold = 0.6
}

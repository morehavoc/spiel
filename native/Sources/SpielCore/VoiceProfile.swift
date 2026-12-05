import Foundation

/// The phone owner's voice (0.6 "Me"): a numeric voice fingerprint, the mean
/// speaker embedding of about 20 s of their speech, from the same on-device model
/// the speaker labels use (FluidAudio's WeSpeaker, inside the ~21 MB diarizer
/// download; no extra model). It is a list of numbers, not audio: the recording
/// it came from is never kept. Stored only on the device (`VoiceProfile.url`).
///
/// At labelling, the profile is compared with each voice the diarizer found in the
/// meeting (cosine similarity of the mean embeddings); the closest one becomes
/// "Me" if it is close enough and clearly closer than the next voice.
public struct VoiceProfile: Codable, Sendable, Equatable {
    public static let currentVersion = 1

    public var version: Int
    /// Unit-length mean embedding.
    public var embedding: [Float]
    /// Seconds of speech it was made from.
    public var speechSeconds: Double
    public var createdAt: Date
    /// The diarizer model folder the embedding came from; a profile from another
    /// model is not comparable and is ignored.
    public var model: String

    public init(embedding: [Float], speechSeconds: Double, createdAt: Date = Date(), model: String) {
        self.version = Self.currentVersion
        self.embedding = Self.normalized(embedding)
        self.speechSeconds = speechSeconds
        // Whole seconds, so a saved profile reads back equal (ISO 8601 drops fractions).
        self.createdAt = Date(timeIntervalSince1970: createdAt.timeIntervalSince1970.rounded(.down))
        self.model = model
    }

    // MARK: - Enrolment

    /// Less speech than this is rejected (the prompt takes about 20 s to read).
    public static let minSpeechSeconds = 8.0
    /// The main voice must hold at least this share of the speech; less means
    /// another voice or a lot of noise got in.
    public static let minDominantShare = 0.8

    public enum EnrollError: Error, Equatable, CustomStringConvertible {
        case noSpeech
        case tooShort(seconds: Double)
        case mixed(share: Double)

        public var description: String {
            switch self {
            case .noSpeech:
                return "No speech was heard. Check the microphone and read the text aloud."
            case .tooShort(let s):
                return "Only \(Int(s.rounded())) seconds of speech were heard; at least \(Int(VoiceProfile.minSpeechSeconds)) are needed. Read the whole text at a normal pace."
            case .mixed(let share):
                return "More than one voice, or a lot of background noise, was heard (your voice was \(Int((share * 100).rounded())) %). Try again somewhere quiet, on your own."
            }
        }
    }

    /// A profile from the diarizer's result for the enrolment clip: the voice with
    /// the most speech, if there is enough of it and it clearly dominates.
    public static func enroll(_ d: SpeakerDiarization, model: String, now: Date = Date()) -> Result<VoiceProfile, EnrollError> {
        let total = d.speechSeconds.values.reduce(0, +)
        guard total > 0, let main = d.speechSeconds.max(by: { $0.value < $1.value }),
              let emb = d.voices[main.key], !emb.isEmpty else { return .failure(.noSpeech) }
        guard main.value >= minSpeechSeconds else { return .failure(.tooShort(seconds: main.value)) }
        let share = main.value / total
        guard share >= minDominantShare else { return .failure(.mixed(share: share)) }
        return .success(VoiceProfile(embedding: emb, speechSeconds: main.value, createdAt: now, model: model))
    }

    // MARK: - Matching

    /// Calibrated on the synthetic test (scripts/speaker-test-audio.py, 2026-12-05):
    /// each meeting voice enrolled from a separate clip scored 0.84-0.96 against
    /// itself in the meeting; ten voices not in the meeting (or the wrong one) scored
    /// at most 0.59 (two similar-sounding TTS voices). TTS is cleaner than a real
    /// person through a phone mic, whose own-voice scores will sit lower: a missed
    /// "Me" is the safe failure, a stranger labelled "Me" is not, so the line sits
    /// above the worst stranger rather than near the owner.
    public static let matchThreshold: Float = 0.70
    /// The best voice must beat the second best by at least this much.
    public static let minMargin: Float = 0.15
    /// Voices with less speech than this in the meeting are never "Me" (their mean
    /// embedding is too noisy to trust).
    public static let minVoiceSeconds = 3.0

    public struct Match: Sendable, Equatable {
        /// The diarizer's raw id of the voice that is "Me", or nil.
        public var me: String?
        /// Similarity per raw voice id, for the log and tests.
        public var scores: [String: Float]
    }

    /// Which of the meeting's voices is the owner, if any.
    public func match(_ d: SpeakerDiarization) -> Match {
        var scores: [String: Float] = [:]
        for (id, v) in d.voices where v.count == embedding.count {
            scores[id] = Self.cosine(embedding, v)
        }
        let eligible = scores.filter { (d.speechSeconds[$0.key] ?? 0) >= Self.minVoiceSeconds }
        let ranked = eligible.sorted { $0.value > $1.value }
        guard let best = ranked.first, best.value >= Self.matchThreshold else { return Match(me: nil, scores: scores) }
        if ranked.count > 1, best.value - ranked[1].value < Self.minMargin { return Match(me: nil, scores: scores) }
        return Match(me: best.key, scores: scores)
    }

    // MARK: - Storage (on the device only)

    /// `Library/Application Support/Spiel/voice-profile.json` (the app's container
    /// on iOS), excluded from backups.
    public static var url: URL {
        SpielPaths.home.appendingPathComponent("Library/Application Support/Spiel", isDirectory: true)
            .appendingPathComponent("voice-profile.json")
    }

    public static func load(from url: URL = VoiceProfile.url) -> VoiceProfile? {
        guard let data = try? Data(contentsOf: url),
              let p = try? JSONDecoder.spielISO.decode(VoiceProfile.self, from: data),
              p.version == currentVersion, !p.embedding.isEmpty else { return nil }
        return p
    }

    public func save(to url: URL = VoiceProfile.url) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder.spielISO.encode(self)
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        var u = url
        var rv = URLResourceValues()
        rv.isExcludedFromBackup = true
        try? u.setResourceValues(rv)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    public static func delete(at url: URL = VoiceProfile.url) {
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - Maths

    static func normalized(_ v: [Float]) -> [Float] {
        let n = v.reduce(0) { $0 + $1 * $1 }.squareRoot()
        guard n > 1e-9 else { return v }
        return v.map { $0 / n }
    }

    static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot: Float = 0, na: Float = 0, nb: Float = 0
        for i in a.indices { dot += a[i] * b[i]; na += a[i] * a[i]; nb += b[i] * b[i] }
        guard na > 1e-12, nb > 1e-12 else { return 0 }
        return dot / (na.squareRoot() * nb.squareRoot())
    }
}

/// What the diarizer found in one recording: who spoke when, plus each voice's
/// mean embedding and seconds of speech (for "Me").
public struct SpeakerDiarization: Sendable, Equatable {
    public var turns: [SpeakerTurn]
    /// Raw voice id → mean speaker embedding.
    public var voices: [String: [Float]]
    /// Raw voice id → seconds of speech.
    public var speechSeconds: [String: Double]
    public init(turns: [SpeakerTurn], voices: [String: [Float]], speechSeconds: [String: Double]) {
        self.turns = turns; self.voices = voices; self.speechSeconds = speechSeconds
    }
}

extension JSONEncoder {
    static var spielISO: JSONEncoder { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.sortedKeys]; return e }
}
extension JSONDecoder {
    static var spielISO: JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }
}

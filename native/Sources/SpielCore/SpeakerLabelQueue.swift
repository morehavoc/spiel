import Foundation

/// Spiel Listen 0.6.1: speaker labelling runs after the transcript is saved, in the
/// background, so Stop never waits. This is the queue's pure state (the iPhone's
/// `SpeakerLabelWorker` does the I/O). One job per transcript, run in order, one at
/// a time; the queue file survives the app being killed, so a job resumes on the
/// next launch. A job's audio (`<id>.caf`) and its document (`<id>.json`) sit beside
/// the queue file and are deleted with the job.
public struct LabelJob: Codable, Sendable, Equatable {
    public var id: UUID
    /// The transcript's file name in the transcripts folder.
    public var transcript: String
    /// The meeting's start, to find the transcript again if it was renamed outside Spiel.
    public var started: Date
    /// Attempts begun so far, counted at the START of each one, so a job that keeps
    /// getting the app killed still reaches the give-up limit.
    public var attempts: Int
    public var enqueuedAt: Date

    public init(id: UUID = UUID(), transcript: String, started: Date, attempts: Int = 0, enqueuedAt: Date = Date()) {
        self.id = id; self.transcript = transcript; self.started = started
        self.attempts = attempts; self.enqueuedAt = enqueuedAt
    }

    public var audioName: String { "\(id.uuidString).caf" }
    public var payloadName: String { "\(id.uuidString).json" }
}

/// What a job needs to label and re-render its transcript: the document with its
/// raw segment times (the saved Markdown doesn't keep them) and the frontmatter.
public struct LabelPayload: Codable, Sendable {
    public var doc: TranscriptDocument
    public var frontmatter: TranscriptDocument.Frontmatter
    public init(doc: TranscriptDocument, frontmatter: TranscriptDocument.Frontmatter) {
        self.doc = doc; self.frontmatter = frontmatter
    }
}

public struct LabelQueue: Codable, Sendable, Equatable {
    public private(set) var jobs: [LabelJob] = []
    /// Three tries, then the transcript stays unlabelled and its audio is deleted.
    public static let maxAttempts = 3

    public init() {}

    /// Adds a job at the back. A second job for the same transcript replaces the
    /// first (returned, so its files can be deleted).
    @discardableResult
    public mutating func add(_ job: LabelJob) -> LabelJob? {
        let old = jobs.firstIndex { $0.transcript == job.transcript }.map { jobs.remove(at: $0) }
        jobs.append(job)
        return old
    }

    public var next: LabelJob? { jobs.first }
    public var isEmpty: Bool { jobs.isEmpty }

    /// Counts an attempt and returns the updated job; nil when it's no longer queued.
    public mutating func beginAttempt(_ id: UUID) -> LabelJob? {
        guard let i = jobs.firstIndex(where: { $0.id == id }) else { return nil }
        jobs[i].attempts += 1
        return jobs[i]
    }

    /// True once a job has used up its tries (checked before starting another).
    public static func exhausted(_ job: LabelJob) -> Bool { job.attempts >= maxAttempts }

    @discardableResult
    public mutating func remove(_ id: UUID) -> LabelJob? {
        jobs.firstIndex { $0.id == id }.map { jobs.remove(at: $0) }
    }

    /// The transcript was deleted: its job goes too (returned, so its files can be deleted).
    @discardableResult
    public mutating func cancel(transcript: String) -> LabelJob? {
        jobs.firstIndex { $0.transcript == transcript }.map { jobs.remove(at: $0) }
    }

    /// The transcript's file was renamed: the job follows it.
    public mutating func rename(transcript old: String, to new: String) {
        for i in jobs.indices where jobs[i].transcript == old { jobs[i].transcript = new }
    }

    public func isPending(_ transcript: String) -> Bool { jobs.contains { $0.transcript == transcript } }

    /// Where the job's transcript is now: its own name if that file still exists,
    /// otherwise the one file whose `started` is the job's (renamed in Files, say).
    /// nil = the transcript is gone.
    public static func resolve(_ job: LabelJob, candidates: [(name: String, started: Date?)]) -> String? {
        if candidates.contains(where: { $0.name == job.transcript }) { return job.transcript }
        let same = candidates.filter { c in c.started.map { abs($0.timeIntervalSince(job.started)) < 1 } ?? false }
        return same.count == 1 ? same[0].name : nil
    }
}

import AVFoundation
import Foundation
import UIKit

/// Spiel Listen 0.6.1: speaker labels in the background. Stop saves the transcript
/// at once (unlabelled) and queues a job here; the worker labels it, rewrites the
/// file atomically with the labels, and Home and an open transcript update in place.
///
/// One job at a time, in order, never started while a meeting or a file is running
/// (a job already running when one starts is left to finish: the diarizer has no
/// clean way to stop part-way, and it takes well under a minute per hour of audio).
/// The queue lives on disk with each job's audio and document, so a job cut off by
/// iOS or by the app being killed resumes on the next launch or return to the
/// foreground. After `LabelQueue.maxAttempts` tries it gives up: the transcript
/// stays unlabelled and the audio is deleted.
@MainActor
final class SpeakerLabelWorker: ObservableObject {
    static let shared = SpeakerLabelWorker()

    /// Transcript file names waiting for (or getting) labels: the "Labelling speakers…" tag.
    @Published private(set) var pending: Set<String> = []
    /// Bumped whenever a job ends (labelled or given up), so Home and an open transcript reload.
    @Published private(set) var finishedCount = 0
    private(set) var running = false

    /// Set by ListenModel: the shared diarizer, and whether a job may start now.
    var diarizer: SpeakerDiarizer?
    var canStart: () -> Bool = { true }

    private var queue = LabelQueue()
    /// Jobs this process has already tried, to tell a resume after relaunch in the log.
    private var triedHere: Set<UUID> = []

    /// Application Support/Spiel/LabelJobs: the queue file and each job's .caf + .json.
    /// Not in tmp (iOS may empty that while the app isn't running) and out of backups.
    static let folder: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        var url = base.appendingPathComponent("Spiel/LabelJobs", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        return url
    }()
    private static var queueURL: URL { folder.appendingPathComponent("queue.json") }

    private init() {
        if let data = try? Data(contentsOf: Self.queueURL), let q = try? JSONDecoder().decode(LabelQueue.self, from: data) {
            queue = q
        }
        sweepOrphans()
        publish()
    }

    // MARK: - Queueing

    /// A new meeting's job id and where its audio goes (written live during the meeting).
    static func newJobAudio() -> (UUID, URL) {
        let id = UUID()
        return (id, folder.appendingPathComponent("\(id.uuidString).caf"))
    }

    /// Queues labels for a saved transcript. The audio must already be closed at
    /// `folder/<id>.caf`. Returns false (and deletes the audio) if the job couldn't be written.
    @discardableResult
    func enqueue(id: UUID, transcript: URL, started: Date, doc: TranscriptDocument,
                 frontmatter: TranscriptDocument.Frontmatter) -> Bool {
        let job = LabelJob(id: id, transcript: transcript.lastPathComponent, started: started)
        do {
            let data = try JSONEncoder().encode(LabelPayload(doc: doc, frontmatter: frontmatter))
            try data.write(to: Self.folder.appendingPathComponent(job.payloadName), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            DiagnosticLog.write("speaker labels not queued: \(ListenModel.logSafe(error))")
            deleteFiles(of: job)
            return false
        }
        if let old = queue.add(job) { deleteFiles(of: old) }
        persist()
        DiagnosticLog.write("speaker labels queued (\(queue.jobs.count) waiting)")
        return true
    }

    /// The transcript was deleted: drop its job and its audio. A job already running
    /// for it finds the transcript gone when it ends and writes nothing.
    func cancel(transcript: URL) {
        guard let job = queue.cancel(transcript: transcript.lastPathComponent) else { return }
        deleteFiles(of: job)
        persist()
        DiagnosticLog.write("speaker labels cancelled: transcript deleted")
    }

    func rename(transcript old: URL, to new: URL) {
        queue.rename(transcript: old.lastPathComponent, to: new.lastPathComponent)
        persist()
    }

    func isPending(_ url: URL) -> Bool { pending.contains(url.lastPathComponent) }

    // MARK: - Running

    /// Starts the next job if nothing is running and no meeting or file is in progress.
    /// Called after Stop, on launch, and when the app comes back to the foreground.
    func kick() {
        guard !running, canStart(), let diarizer, let job = queue.next else { return }
        // No surprise download: without the speaker model on the phone, nothing can run.
        guard SpeakerDiarizer.isDownloaded else {
            Task { if !(await diarizer.isReady) { self.giveUp(job, "speaker model not on this iPhone") } else { self.kick() } }
            return
        }
        guard !LabelQueue.exhausted(job) else { giveUp(job, "tried \(job.attempts) times"); return }
        guard let attempt = queue.beginAttempt(job.id) else { return }
        persist()
        let resumed = attempt.attempts > 1 && !triedHere.contains(job.id)
        triedHere.insert(job.id)
        running = true
        var bg = UIBackgroundTaskIdentifier.invalid
        bg = UIApplication.shared.beginBackgroundTask(withName: "Speaker labels") {
            // iOS is about to suspend us. The job stays queued and resumes on return or
            // next launch (its attempt is already counted).
            DiagnosticLog.write("speaker labels: background time ran out (attempt \(attempt.attempts)); resumes when Spiel is next opened")
            UIApplication.shared.endBackgroundTask(bg)
            bg = .invalid
        }
        Task {
            let ok = await run(attempt, diarizer: diarizer, resumed: resumed)
            running = false
            if bg != .invalid { UIApplication.shared.endBackgroundTask(bg); bg = .invalid }
            // A failure that can still be retried waits for the next launch or foreground,
            // so a job that fails fast doesn't spin.
            if ok { kick() }
        }
    }

    /// Labels one job. True when the job is finished with (labelled, or given up).
    private func run(_ job: LabelJob, diarizer: SpeakerDiarizer, resumed: Bool) async -> Bool {
        let audio = Self.folder.appendingPathComponent(job.audioName)
        let payloadURL = Self.folder.appendingPathComponent(job.payloadName)
        guard FileManager.default.fileExists(atPath: audio.path) else { giveUp(job, "its audio is missing"); return true }
        guard let data = try? Data(contentsOf: payloadURL), var payload = try? JSONDecoder().decode(LabelPayload.self, from: data) else {
            giveUp(job, "its document is missing"); return true
        }
        let seconds = Self.audioSeconds(audio)
        DiagnosticLog.write("speaker labels: started (attempt \(job.attempts)\(resumed ? ", resumed after Spiel was closed" : ""), \(Int(seconds)) s of audio)")
        #if DEBUG
        // Test hook: time to kill the app mid-job and check that it resumes.
        if let d = Double(ProcessInfo.processInfo.environment["SPIEL_LABEL_DELAY"] ?? ""), job.attempts == 1 {
            try? await Task.sleep(for: .seconds(d))
        }
        #endif
        let started = Date()
        do {
            if !(await diarizer.isReady) { try await diarizer.prepare() }
            let d = try await diarizer.diarization(audio)
            let secs = Date().timeIntervalSince(started)
            let voices = Set(d.turns.map(\.speaker)).count
            let match = SpeakerDiarizer.me(in: d)
            let labelled = payload.doc.applySpeakers(d.turns, me: match?.me)
            let best = match.flatMap { $0.scores.values.max() }.map { String(format: "%.2f", $0) } ?? "-"
            DiagnosticLog.write("speaker labels: \(voices) voice(s) found, \(labelled) labelled, Me \(match == nil ? "not set up" : match?.me == nil ? "not matched" : "matched") (best \(best)), \(Int(seconds)) s of audio in \(String(format: "%.1f", secs)) s")
            // The job may have been cancelled (transcript deleted) while it ran.
            guard queue.jobs.contains(where: { $0.id == job.id }) else {
                deleteFiles(of: job); publish(); finishedCount += 1
                return true
            }
            if labelled > 0 {
                guard let url = currentURL(of: job) else { giveUp(job, "its transcript is gone"); return true }
                // Renamed in Files while queued: keep the name it has now.
                if url.lastPathComponent != job.transcript,
                   let t = (try? String(contentsOf: url, encoding: .utf8)).flatMap({ TranscriptDocument.parseFrontmatter($0)?.fields["title"] }) {
                    payload.frontmatter.title = t
                }
                try TranscriptStore.save(payload.doc.render(frontmatter: payload.frontmatter), to: url)
            }
            finish(job)
            return true
        } catch {
            DiagnosticLog.write("speaker labels failed (attempt \(job.attempts) of \(LabelQueue.maxAttempts)): \(ListenModel.logSafe(error))")
            if LabelQueue.exhausted(job) { giveUp(job, "failed \(job.attempts) times"); return true }
            return false
        }
    }

    private func finish(_ job: LabelJob) {
        queue.remove(job.id)
        deleteFiles(of: job)
        persist()
        finishedCount += 1
    }

    private func giveUp(_ job: LabelJob, _ why: String) {
        DiagnosticLog.write("speaker labels gave up: \(why); the transcript stays unlabelled")
        finish(job)
    }

    // MARK: - Files

    private func currentURL(of job: LabelJob) -> URL? {
        let folder = TranscriptStore.defaultFolder
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let md = urls.filter { $0.pathExtension == "md" }
        let iso = ISO8601DateFormatter()
        let cands: [(name: String, started: Date?)] = md.map { u in
            if u.lastPathComponent == job.transcript { return (u.lastPathComponent, nil) }
            let f = (try? String(contentsOf: u, encoding: .utf8)).flatMap { TranscriptDocument.parseFrontmatter($0)?.fields }
            return (u.lastPathComponent, f?["started"].flatMap { iso.date(from: $0) })
        }
        return LabelQueue.resolve(job, candidates: cands).map { folder.appendingPathComponent($0) }
    }

    private func deleteFiles(of job: LabelJob) {
        try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent(job.audioName))
        try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent(job.payloadName))
    }

    /// Audio or documents no job points at (a crash between writing and queueing, or a
    /// meeting killed mid-way): deleted at launch, except a meeting's audio still being
    /// written by this process (there is none yet at launch).
    private func sweepOrphans() {
        let keep = Set(queue.jobs.flatMap { [$0.audioName, $0.payloadName] } + ["queue.json"])
        let files = (try? FileManager.default.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: nil)) ?? []
        var removed = 0
        for f in files where !keep.contains(f.lastPathComponent) {
            try? FileManager.default.removeItem(at: f); removed += 1
        }
        if removed > 0 { DiagnosticLog.write("speaker labels: removed \(removed) leftover file(s) from an unfinished meeting") }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(queue) {
            try? data.write(to: Self.queueURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
        publish()
    }

    private func publish() {
        let names = Set(queue.jobs.map(\.transcript))
        if names != pending { pending = names }
    }

    private static func audioSeconds(_ url: URL) -> Double {
        guard let f = try? AVAudioFile(forReading: url) else { return 0 }
        return Double(f.length) / f.fileFormat.sampleRate
    }
}

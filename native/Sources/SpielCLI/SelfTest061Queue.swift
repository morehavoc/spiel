import Foundation
import SpielCore

/// Spiel Listen 0.6.1 — background speaker labelling: the queue's pure state, and
/// the document surviving the trip through JSON that a queued job takes.
extension SelfTest {

    static func labelQueueTests() {
        print("\n0.6.1 — background speaker labelling queue")
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var q = LabelQueue()
        let a = LabelJob(transcript: "a.md", started: t0)
        let b = LabelJob(transcript: "b.md", started: t0.addingTimeInterval(3600))
        q.add(a); q.add(b)
        expect(q.next?.transcript ?? "nil", "a.md", "jobs run in the order they were queued")
        let a2 = LabelJob(transcript: "a.md", started: t0)
        expect(q.add(a2)?.id.uuidString ?? "nil", a.id.uuidString, "a second job for the same transcript replaces the first (and hands it back)")
        expect(q.jobs.map(\.transcript).joined(separator: ","), "b.md,a.md", "the replacement goes to the back")

        var r = LabelQueue()
        r.add(a)
        expectInt(r.beginAttempt(a.id)?.attempts ?? -1, 1, "an attempt is counted when it starts")
        _ = r.beginAttempt(a.id)
        expectTrue(!LabelQueue.exhausted(r.next!), "two attempts: one try left")
        _ = r.beginAttempt(a.id)
        expectTrue(LabelQueue.exhausted(r.next!), "three attempts (e.g. killed three times): give up")
        expectTrue(r.beginAttempt(UUID()) == nil, "an unknown job has no attempt")

        var c = LabelQueue()
        c.add(a); c.add(b)
        c.rename(transcript: "a.md", to: "renamed.md")
        expectTrue(c.isPending("renamed.md") && !c.isPending("a.md"), "a rename moves the job with the file")
        expect(c.cancel(transcript: "renamed.md")?.id.uuidString ?? "nil", a.id.uuidString, "deleting a transcript cancels its job")
        expectInt(c.jobs.count, 1, "and only that job")
        expectTrue(c.cancel(transcript: "nope.md") == nil, "cancelling an unqueued transcript does nothing")
        expectTrue(c.remove(b.id) != nil && c.isEmpty, "a finished job is removed")

        let cands: [(name: String, started: Date?)] = [("x.md", t0.addingTimeInterval(0.4)), ("y.md", nil), ("z.md", t0.addingTimeInterval(99))]
        expect(LabelQueue.resolve(a, candidates: cands + [("a.md", nil)]) ?? "nil", "a.md", "its own file wins")
        expect(LabelQueue.resolve(a, candidates: cands) ?? "nil", "x.md", "renamed outside Spiel: found by its start time")
        expect(LabelQueue.resolve(a, candidates: cands + [("w.md", t0)]) ?? "nil", "nil", "two files with that start: don't guess")
        expect(LabelQueue.resolve(a, candidates: []) ?? "nil", "nil", "the transcript is gone")

        // The queue file and a job's document survive JSON (the app may be killed between).
        if let data = try? JSONEncoder().encode(q), let back = try? JSONDecoder().decode(LabelQueue.self, from: data) {
            expectTrue(back == q, "the queue round-trips through JSON")
        } else { expectTrue(false, "the queue round-trips through JSON") }
        var doc = TranscriptDocument()
        doc.append(text: "Hello everyone.", startOffset: 0, gapBefore: 0, endOffset: 2)
        doc.append(text: "Hi, thanks.", startOffset: 2.5, gapBefore: 0.5, endOffset: 4)
        doc.notePause(seconds: 60, atOffset: 5)
        doc.append(text: "We are back.", startOffset: 6, gapBefore: 3, endOffset: 8)
        let fm = TranscriptDocument.Frontmatter(title: "T", startedAt: t0, endedAt: t0, version: "0.6.1", inputDevice: "mic", engine: "stub")
        let enc = JSONEncoder()
        let dec = JSONDecoder()  // default dates: exact, as the worker writes them
        guard let pdata = try? enc.encode(LabelPayload(doc: doc, frontmatter: fm)),
              var p = try? dec.decode(LabelPayload.self, from: pdata) else { expectTrue(false, "a job's document round-trips through JSON"); return }
        expectTrue(p.doc == doc, "a job's document round-trips through JSON, raw segment times included")
        let turns = [SpeakerTurn(start: 0, end: 2, speaker: "X"), SpeakerTurn(start: 2.4, end: 4, speaker: "Y"),
                     SpeakerTurn(start: 6, end: 8, speaker: "X")]
        expectInt(p.doc.applySpeakers(turns), 2, "and labels after the trip exactly as before it")
        expect(p.doc.body(), "[00:00] Speaker 1: Hello everyone.\n\n[00:03] Speaker 2: Hi, thanks.\n\n[paused 1 min]\n\n[01:06] Speaker 1: We are back.",
               "same splits and pause-corrected offsets")
        expect(TranscriptDocument.parseFrontmatter(p.doc.render(frontmatter: p.frontmatter))?.fields["title"] ?? "nil", "T", "the frontmatter comes back too")
    }
}

extension SelfTest {
    static func expectTrue(_ ok: Bool, _ label: String) { expect(ok ? "true" : "false", "true", label) }
}

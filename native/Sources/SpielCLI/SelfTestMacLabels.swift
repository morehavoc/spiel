import Foundation
import SpielCore

/// Mac: speaker labels for Transcribe Audio File, and the "Labelling speakers…" hint.
extension SelfTest {

    static func macFileLabelTests() async {
        print("\nMac — labels for a transcribed file, and the labelling hint")

        final class Seen: @unchecked Sendable {
            private let lock = NSLock()
            private var s: [Float] = [], d = TranscriptDocument()
            func take(_ x: [Float]) { lock.lock(); s += x; lock.unlock() }
            func text(_ t: String, _ at: Double, _ gap: Double, _ end: Double) {
                lock.lock(); d.append(text: t, startOffset: at, gapBefore: gap, endOffset: end); lock.unlock()
            }
            var samples: [Float] { lock.lock(); defer { lock.unlock() }; return s }
            var doc: TranscriptDocument { lock.lock(); defer { lock.unlock() }; return d }
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("spiel-labels-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("two.wav")
        // Two 3 s bursts at 1–4 s and 9–12 s.
        let audio = burst(speech: 3) + silence(4) + burst(speech: 3)
        try? writeWAV(audio, to: file)

        let session = DictationSession(transcriber: CountingTranscriber(), vad: EnergyVAD())
        try? await session.prepare()
        let seen = Seen()
        await session.setEventHandler { if case .textReleased(let t, let at, let gap, let end) = $0 { seen.text(t, at, gap, end) } }
        await session.reset()
        let report = try? await FileTranscriber.feed(file, session: session, tap: { seen.take($0) })
        expectInt(seen.samples.count, audio.count, "the speaker model's copy holds every sample of the file")
        expectInt(Int(((report?.audioSeconds ?? 0) * 16000).rounded()), seen.samples.count, "and exactly what the transcript was made from")
        let plain = seen.doc
        expectInt(plain.paragraphs.count, 2, "two stretches of speech, two paragraphs")

        let turns = [SpeakerTurn(start: 1, end: 4, speaker: "B"), SpeakerTurn(start: 9, end: 12, speaker: "A")]
        func labels(_ d: TranscriptDocument) -> String { d.paragraphs.map { $0.speaker ?? "nil" }.joined(separator: ",") }
        var numbered = plain
        numbered.applySpeakers(turns)
        expect(labels(numbered), "Speaker 1,Speaker 2", "a file's paragraphs take the voices' labels")
        var mine = plain
        mine.applySpeakers(turns, me: "A")
        expect(labels(mine), "Speaker 1,Me", "the matched voice reads Me")
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let fm = TranscriptDocument.Frontmatter(title: "Two", startedAt: at, endedAt: at, version: "t", inputDevice: "-",
                                                engine: "stub", sourceFile: "two.wav", fileSeconds: 14)
        let fields = TranscriptDocument.parseFrontmatter(mine.render(frontmatter: fm))?.fields ?? [:]
        expect("\(fields["source"] ?? "nil")|\(fields["speakers"] ?? "nil")", "file|2", "the saved file says how many speakers")
        var none = plain
        expectInt(none.applySpeakers([]), 0, "no voices found: nothing labelled")
        expectTrue(none == plain, "and the transcript is exactly as it was")

        // One segment, two voices: only splits when the segment's end time is kept.
        var mixed = TranscriptDocument()
        mixed.append(text: "One two three four. Five six seven eight.", startOffset: 0, gapBefore: 0, endOffset: 6)
        mixed.applySpeakers([SpeakerTurn(start: 0, end: 3, speaker: "A"), SpeakerTurn(start: 3.1, end: 6, speaker: "B")])
        expect(labels(mixed), "Speaker 1,Speaker 2", "two voices in one segment become two paragraphs")

        // The hint.
        let s1 = Date(timeIntervalSince1970: 1), s2 = Date(timeIntervalSince1970: 2)
        expect(LabellingHint.text, "Labelling speakers…", "the same words as the iPhone")
        var h = LabellingHint()
        expectTrue(!h.isVisible, "nothing running: no hint")
        h.show(session: s1); h.began(s1)
        expectTrue(h.isVisible, "labelling the transcript on the panel: hint")
        h.ended(s1)
        expectTrue(!h.isVisible, "labelled, failed or skipped: gone")
        h.began(s1); h.show(session: s2)
        expectTrue(!h.isVisible, "a new session starts meanwhile: no hint for the old one")
        h.began(s2); h.ended(s1)
        expectTrue(h.isVisible, "the old run ending leaves the new session's hint alone")
        h.ended(s2)
        expectTrue(!h.isVisible, "and the new one's end clears it")
    }
}

import Foundation
import SpielCore

/// Spiel Listen 0.6 — speaker labels (pure parts: assignment, naming, splitting,
/// the document and file-transcript renderings, the CLI flag).
extension SelfTest {

    static func speakerTests() {
        print("\n0.6 — speaker labels")
        let turns = [SpeakerTurn(start: 0, end: 5, speaker: "S2"), SpeakerTurn(start: 5.3, end: 9, speaker: "S1"),
                     SpeakerTurn(start: 12, end: 14, speaker: "S2")]
        let raw = SpeakerLabels.assign(spans: [(0, 4.8), (5.5, 8.8), (9.4, 9.9), (20, 21), (12.1, 13)], turns: turns)
        expect(raw.map { $0 ?? "nil" }.joined(separator: ","), "S2,S1,S1,S1,S2",
               "most overlap wins; a gap within 1 s takes the nearest turn; far from any turn keeps the previous voice")
        let names = SpeakerLabels.names(for: raw)
        expect("\(names["S2"] ?? "nil")|\(names["S1"] ?? "nil")", "Speaker 1|Speaker 2",
               "numbered in order of first appearance, not by the diarizer's ids")
        expectInt(SpeakerLabels.names(for: ["S1", "S1", nil]).count, 0, "one voice: no labels at all")
        expect(SpeakerLabels.names(for: ["S1", "S1", nil], me: "S1")["S1"] ?? "none", "Me", "one voice that is the owner: labelled Me")
        expectInt(SpeakerLabels.names(for: ["S1", "S1"], me: "S9").count, 0, "one voice, not the owner: no labels")
        expect(SpeakerLabels.names(for: ["A", "B", "C"], me: "B").sorted { $0.key < $1.key }.map(\.value).joined(separator: ","),
               "Speaker 1,Me,Speaker 2", "the enrolled voice reads Me and the others stay numbered")

        // A segment holding two voices splits at the sentence end nearest the change.
        let two = [SpeakerTurn(start: 0, end: 3, speaker: "A"), SpeakerTurn(start: 3.2, end: 6, speaker: "B")]
        let p = SpeakerLabels.pieces(spans: [(0, 6, "One two three four. Five six seven eight nine.")], turns: two)
        expect(p[0].map { "\($0.speaker ?? "nil")=\($0.text)" }.joined(separator: " | "),
               "Speaker 1=One two three four. | Speaker 2=Five six seven eight nine.", "a mixed segment splits at the sentence end")
        let blip = [SpeakerTurn(start: 0, end: 5.8, speaker: "A"), SpeakerTurn(start: 5.8, end: 6.1, speaker: "B"),
                    SpeakerTurn(start: 7, end: 9, speaker: "B")]
        let q = SpeakerLabels.pieces(spans: [(0, 6, "A long sentence from one person only."), (7, 9, "Reply.")], turns: blip)
        expectInt(q[0].count, 1, "a voice under 0.6 s inside a segment doesn't split it")
        expect(SpeakerLabels.split("Speaker 12: hi: there").speaker ?? "nil", "Speaker 12", "a saved line's label parses")
        expect(SpeakerLabels.split("Note: not a label").speaker ?? "nil", "nil", "ordinary colons are not labels")
        expect(String(format: "%.2f", SpeakerLabels.accuracy(predicted: ["x", "y", "y", nil], truth: ["A", "B", "A", "B"])),
               "0.50", "accuracy maps labels one-to-one")

        // The Listen document: labels after the fact, split where the voice changes,
        // pause-corrected offsets kept, markers untouched.
        var doc = TranscriptDocument()
        doc.append(text: "Hello everyone.", startOffset: 0, gapBefore: 0, endOffset: 2)
        doc.append(text: "Hi, thanks.", startOffset: 2.5, gapBefore: 0.5, endOffset: 4)
        doc.notePause(seconds: 60, atOffset: 5)
        doc.append(text: "We are back.", startOffset: 6, gapBefore: 3, endOffset: 8)
        let dturns = [SpeakerTurn(start: 0, end: 2, speaker: "X"), SpeakerTurn(start: 2.4, end: 4, speaker: "Y"),
                      SpeakerTurn(start: 6, end: 8, speaker: "X")]
        expectInt(doc.paragraphs.count, 3, "before labels: two voices share one paragraph (0.5 s gap)")
        expectInt(doc.applySpeakers(dturns), 2, "two speakers labelled")
        expect(doc.body(), "[00:00] Speaker 1: Hello everyone.\n\n[00:03] Speaker 2: Hi, thanks.\n\n[paused 1 min]\n\n[01:06] Speaker 1: We are back.",
               "the paragraph splits at the change; the offset after a pause stays wall-clock-true")
        expect(doc.body(plain: true), "Speaker 1: Hello everyone.\n\nSpeaker 2: Hi, thanks.\n\nSpeaker 1: We are back.",
               "plain copy keeps who said it")
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let fm = TranscriptDocument.Frontmatter(title: "T", startedAt: at, endedAt: at, version: "0.6.0", inputDevice: "mic", engine: "stub")
        expect(TranscriptDocument.parseFrontmatter(doc.render(frontmatter: fm))?.fields["speakers"] ?? "nil", "2", "frontmatter says how many speakers")
        expectInt(doc.wordCount, 7, "labels are not counted as words")
        var solo = TranscriptDocument()
        solo.append(text: "Just me.", startOffset: 0, gapBefore: 0, endOffset: 1)
        expectInt(solo.applySpeakers([SpeakerTurn(start: 0, end: 1, speaker: "X")]), 0, "one voice: the document is left as it was")
        expect(solo.body(), "[00:00] Just me.", "and reads as before")

        var ft = FileTranscript(file: "f.wav", durationSeconds: 8, engine: "stub",
                                segments: [TimedSegment(start: 0, end: 4, text: "Hello everyone."),
                                           TimedSegment(start: 4.5, end: 8, text: "Hi, thanks.")])
        expectInt(ft.applySpeakers([SpeakerTurn(start: 0, end: 4, speaker: "B"), SpeakerTurn(start: 4.4, end: 8, speaker: "A")]), 2,
                  "a file transcript labels too")
        expect(ft.text, "Speaker 1: Hello everyone.\n\nSpeaker 2: Hi, thanks.", "text output starts a paragraph per speaker")
        expect(ft.json().contains("\"speaker\": \"Speaker 2\", \"text\": \"Hi, thanks.\"") ? "yes" : "no", "yes", "json segments carry the speaker")
        if case .success(let o) = ToolArguments.parseTranscribe(["a.wav", "--speakers"]) {
            expect(o.speakers ? "on" : "off", "on", "spiel transcribe --speakers")
        } else { expect("usage error", "ok", "spiel transcribe --speakers parses") }
        voiceProfileTests()
    }

    /// "Me" (0.6): enrolment checks, matching with threshold and margin, storage.
    static func voiceProfileTests() {
        print("\n0.6 — Me (voice profile)")
        func unit(_ i: Int, _ n: Int = 8) -> [Float] { (0..<n).map { $0 == i ? 1 : 0 } }
        func mix(_ a: [Float], _ b: [Float], _ w: Float) -> [Float] { zip(a, b).map { $0 * (1 - w) + $1 * w } }
        let model = "speaker-diarization"

        // Enrolment.
        let one = SpeakerDiarization(turns: [], voices: ["S1": unit(0)], speechSeconds: ["S1": 17])
        if case .success(let p) = VoiceProfile.enroll(one, model: model) {
            expect(String(format: "%.1f|%.2f", p.speechSeconds, p.embedding.reduce(0) { $0 + $1 * $1 }), "17.0|1.00",
                   "a clean clip enrols, stored unit-length")
        } else { expect("rejected", "enrolled", "a clean clip enrols") }
        let short = SpeakerDiarization(turns: [], voices: ["S1": unit(0)], speechSeconds: ["S1": 5])
        func reason(_ d: SpeakerDiarization) -> String {
            switch VoiceProfile.enroll(d, model: model) {
            case .success: return "enrolled"
            case .failure(.noSpeech): return "none"
            case .failure(.tooShort): return "short"
            case .failure(.mixed): return "mixed"
            }
        }
        expect(reason(short), "short", "too little speech is rejected")
        let mixed = SpeakerDiarization(turns: [], voices: ["S1": unit(0), "S2": unit(1)], speechSeconds: ["S1": 12, "S2": 6])
        expect(reason(mixed), "mixed",
               "a second voice over 20 % of the speech is rejected")
        let mostly = SpeakerDiarization(turns: [], voices: ["S1": unit(0), "S2": unit(1)], speechSeconds: ["S1": 16, "S2": 1])
        if case .success = VoiceProfile.enroll(mostly, model: model) {} else { expect("rejected", "enrolled", "a short cough-like second voice is tolerated") }
        expect(reason(SpeakerDiarization(turns: [], voices: [:], speechSeconds: [:])), "none", "silence is rejected")

        // Matching.
        let me = VoiceProfile(embedding: unit(0), speechSeconds: 18, model: model)
        let meeting = SpeakerDiarization(turns: [], voices: ["A": unit(2), "B": mix(unit(0), unit(3), 0.2), "C": unit(1)],
                                         speechSeconds: ["A": 30, "B": 20, "C": 15])
        expect(me.match(meeting).me ?? "nil", "B", "the closest voice above the line is Me")
        let stranger = SpeakerDiarization(turns: [], voices: ["A": mix(unit(0), unit(2), 0.6), "B": unit(1)], speechSeconds: ["A": 30, "B": 20])
        expect(me.match(stranger).me ?? "nil", "nil", "a voice below the threshold is not Me")
        let close = SpeakerDiarization(turns: [], voices: ["A": mix(unit(0), unit(2), 0.05), "B": mix(unit(0), unit(3), 0.1)],
                                       speechSeconds: ["A": 30, "B": 20])
        expect(me.match(close).me ?? "nil", "nil", "two voices both close to the profile: no guess")
        let brief = SpeakerDiarization(turns: [], voices: ["A": unit(2), "B": unit(0)], speechSeconds: ["A": 30, "B": 1])
        expect(me.match(brief).me ?? "nil", "nil", "a voice with under 3 s of speech is never Me")
        let wrongSize = SpeakerDiarization(turns: [], voices: ["A": unit(0, 4), "B": unit(1, 4)], speechSeconds: ["A": 30, "B": 20])
        expect(me.match(wrongSize).me ?? "nil", "nil", "embeddings of another size are ignored")
        expect(SpeakerDiarizer.me(in: meeting, profile: VoiceProfile(embedding: unit(0), speechSeconds: 18, model: "other-model")) == nil ? "nil" : "match",
               "nil", "a profile from another speaker model is ignored")

        // Storage: round trip, wrong version ignored, delete.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("spiel-voice-\(UUID().uuidString)")
        let url = dir.appendingPathComponent("voice-profile.json")
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            try me.save(to: url)
            expect(VoiceProfile.load(from: url) == me ? "same" : "different", "same", "a saved profile loads back")
            let perms = (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) ?? 0
            expect(String(perms, radix: 8), "600", "the profile file is private (0600)")
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            try text.replacingOccurrences(of: "\"version\":1", with: "\"version\":99").write(to: url, atomically: true, encoding: .utf8)
            expect(VoiceProfile.load(from: url) == nil ? "ignored" : "loaded", "ignored", "a profile from a future version is ignored")
            VoiceProfile.delete(at: url)
            expect(FileManager.default.fileExists(atPath: url.path) ? "exists" : "gone", "gone", "delete removes it")
        } catch { expect("\(error)", "saved", "a profile saves") }

        if case .success(let o) = ToolArguments.parseTranscribe(["a.wav", "--me", "p.json"]) {
            expect("\(o.speakers)|\(o.me ?? "nil")", "true|p.json", "--me takes a profile and turns speaker labels on")
        } else { expect("usage error", "ok", "spiel transcribe --me parses") }
    }
}

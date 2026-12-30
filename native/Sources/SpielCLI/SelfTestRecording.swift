import AVFoundation
import Foundation
import SpielCore

/// Spiel Listen: a recording survives the app being killed, and timestamps
/// play the right spot in a recording that has no audio for the pauses.
extension SelfTest {

    static func recordingTests() {
        crashSafeRecordingTests()
        recordingTimelineTests()
    }

    // MARK: Killed mid-meeting

    /// A 30 ms tone at every whole second, near-silence between.
    private static func ticks(_ seconds: Double) -> [Float] {
        (0..<Int(seconds * 16_000)).map { n in
            let m = n % 16_000
            return m < 480 ? 0.6 * sin(Float(m) * 2 * .pi / 16) : 0
        }
    }

    /// The recording's length and where each tick starts, as a player hears it.
    private static func heard(_ url: URL) -> (seconds: Double, ticks: [Double])? {
        guard let f = try? AVAudioFile(forReading: url),
              let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length)),
              (try? f.read(into: buf)) != nil else { return nil }
        let rate = f.processingFormat.sampleRate, s = buf.floatChannelData![0]
        var found: [Double] = [], i = 0
        while i < Int(buf.frameLength) {
            if abs(s[i]) > 0.2 { found.append(Double(i) / rate); i += Int(rate / 2) } else { i += 1 }
        }
        return (Double(buf.frameLength) / rate, found)
    }

    static func crashSafeRecordingTests() {
        print("\nSpiel Listen: a recording survives the app being killed")
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("spiel-recording-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        func path(_ n: String) -> URL { dir.appendingPathComponent(n) }
        func exists(_ n: String) -> Bool { fm.fileExists(atPath: path(n).path) }

        do {
            let rec = try AudioRecorder(url: path("live.aac"), kind: .recording)
            let audio = ticks(20.5)
            for i in stride(from: 0, to: audio.count, by: 1600) { rec.append(Array(audio[i..<min(i + 1600, audio.count)])) }
            rec.flush()
            // The recorder is still open: these bytes are what a kill leaves behind.
            try fm.copyItem(at: path("live.aac"), to: path("killed.aac"))
            let bytes = try Data(contentsOf: path("killed.aac"))

            let seconds = try RecordingFile.finish(path("killed.aac"), to: path("killed.m4a"))
            let h = heard(path("killed.m4a"))
            expectTrue(h.map { $0.seconds > 20.2 && $0.seconds <= 20.6 } ?? false, "killed at 20.5 s: the recording opens and holds all but the last 0.3 s at most (\(h?.seconds ?? 0) s)")
            expectTrue(abs(seconds - (h?.seconds ?? 0)) < 0.01, "the length it reports is the length that plays")
            expectInt(h?.ticks.count ?? 0, 21, "every second of it is there")
            let drift = h?.ticks.enumerated().map { abs($1 - Double($0)) }.max() ?? 99
            expectTrue(drift < 0.01, "and in its place, start to end (furthest off: \(String(format: "%.4f", drift)) s)")
            expectTrue(!exists("killed.aac") && !exists("killed.aac.part"), "the temporary files are gone")

            // The kill can land in the middle of writing a packet.
            var opened = 0
            for cut in 1...12 {
                try bytes.dropLast(cut * 17).write(to: path("torn.aac"))
                try RecordingFile.finish(path("torn.aac"), to: path("torn.m4a"))
                if let t = heard(path("torn.m4a")), t.seconds > 19.5, t.ticks.count >= 20 { opened += 1 }
            }
            expectInt(opened, 12, "cut off mid-packet at 12 places: still opens, up to the cut")

            // Finishing was itself cut short: a half-written .part, the stream untouched.
            try bytes.write(to: path("again.aac"))
            try Data(repeating: 7, count: 5000).write(to: path("again.aac.part"))
            try RecordingFile.finish(path("again.aac"), to: path("again.m4a"))
            expectInt(heard(path("again.m4a"))?.ticks.count ?? 0, 21, "a finish cut short is redone from the stream")
            // Killed after the .m4a landed but before the stream was deleted.
            try bytes.write(to: path("again.aac"))
            try RecordingFile.finish(path("again.aac"), to: path("again.m4a"))
            expectInt(heard(path("again.m4a"))?.ticks.count ?? 0, 21, "and doing it twice changes nothing")

            // The destination can't be written (a file where its folder should be).
            try bytes.write(to: path("kept.aac"))
            try Data().write(to: path("notafolder"))
            let failed = (try? RecordingFile.finish(path("kept.aac"), to: path("notafolder/kept.m4a"))) == nil
            expectTrue(failed && (try? Data(contentsOf: path("kept.aac"))) == bytes, "a finish that fails leaves the only copy alone")
            expectTrue(failed && !exists("kept.aac.part"), "and no half-finished file beside it")

            var empty = 0
            for n in [0, 5] {
                try Data(repeating: 0xFF, count: n).write(to: path("empty.aac"))
                do { try RecordingFile.finish(path("empty.aac"), to: path("empty.m4a")) } catch RecordingFile.FinishError.empty { empty += 1 }
            }
            expectTrue(empty == 2 && !exists("empty.m4a"), "killed before any audio: no recording, and it says so")
            rec.finish()
        } catch { expectTrue(false, "recording tests ran (\(error))") }
    }

    // MARK: Timestamps after a pause

    static func recordingTimelineTests() {
        print("\nSpiel Listen: timestamps in a recording with pauses")
        // Speech at raw audio 0, 30, 60 and 95 s; pauses of 4 min 41.6 s and 12.4 s between.
        let raw: [Double] = [0, 30, 60, 95]
        var doc = TranscriptDocument()
        doc.append(text: "One.", startOffset: raw[0], gapBefore: 0)
        doc.append(text: "Two.", startOffset: raw[1], gapBefore: 20)
        doc.notePause(seconds: 281.6, atOffset: 50)
        doc.append(text: "Three.", startOffset: raw[2], gapBefore: 20)
        doc.notePause(seconds: 12.4, atOffset: 80)
        doc.append(text: "Four.", startOffset: raw[3], gapBefore: 20)
        func fm(audio: String?) -> TranscriptDocument.Frontmatter {
            .init(title: "T", startedAt: t0, endedAt: t0.addingTimeInterval(100 + 294), version: "t", inputDevice: "mic", engine: "stub", audio: audio)
        }
        /// Where each paragraph would play from, read back from the saved file.
        func positions(_ file: String, recording: Double?) -> (exact: Bool, at: [Double]) {
            guard let p = TranscriptDocument.parseFrontmatter(file) else { return (false, []) }
            let line = RecordingTimeline(fields: p.fields, body: p.body, recordingSeconds: recording)
            var pauses = 0, at: [Double] = []
            for para in p.body.components(separatedBy: "\n\n") {
                if RecordingTimeline.isPause(para) { pauses += 1; continue }
                if let stamp = RecordingTimeline.stamp(of: para) { at.append(line.position(stamp: stamp, pausesAbove: pauses)) }
            }
            return (line.isExact, at)
        }
        func furthest(_ at: [Double]) -> Double { zip(at, raw).map { abs($0 - $1) }.max() ?? 99 }

        let file = doc.render(frontmatter: fm(audio: "T.m4a"))
        expect(TranscriptDocument.parseFrontmatter(file)?.fields["pauses"] ?? "nil", "[281.60, 12.40]", "the exact pauses are saved beside `audio:`")
        expectTrue(file.contains("[paused 4 min]") && file.contains("\n[05:42] Three."), "the text is as before: rounded markers, wall-clock stamps")
        expect(TranscriptDocument.parseFrontmatter(doc.render(frontmatter: fm(audio: nil)))?.fields["pauses"] ?? "nil", "nil", "no recording, no `pauses:` (Mac transcripts are unchanged)")
        let new = positions(file, recording: 100)
        expectTrue(new.exact && new.at.count == 4, "a new transcript is exact")
        expectTrue(zip(new.at, raw).allSatisfy { $0 <= $1 && $0 >= $1 - 1.01 }, "after 0, 1 and 2 pauses, playback starts 0 to 1 s before the words (\(new.at))")

        var labelled = doc
        labelled.applySpeakers([SpeakerTurn(start: 0, end: 5, speaker: "X"), SpeakerTurn(start: 30, end: 100, speaker: "Y")])
        expect("\(positions(labelled.render(frontmatter: fm(audio: "T.m4a")), recording: 100).at)", "\(new.at)", "speaker labels don't move them")

        // A sentence still being transcribed when the pause ends lands below the marker,
        // stamped with the pause added, though it was said above it.
        var late = TranscriptDocument()
        late.notePause(seconds: 100, atOffset: 20)
        late.append(text: "Said before the pause.", startOffset: 18, gapBefore: 3)
        let l = TranscriptDocument.parseFrontmatter(late.render(frontmatter: fm(audio: "T.m4a")))!
        expect("\(RecordingTimeline(fields: l.fields, body: l.body, recordingSeconds: nil).position(stamp: 118, pausesAbove: 1))", "17.5", "a sentence cut by the pause plays from where it was said")

        // Saved by an earlier version: no `pauses:` line, only the rounded markers.
        func old(_ s: String) -> String { s.components(separatedBy: "\n").filter { !$0.hasPrefix("pauses:") }.joined(separator: "\n") }
        let o = positions(old(file), recording: 100)
        expectTrue(!o.exact && furthest(o.at) <= 2, "an older transcript with one long pause: within 2 s (\(o.at))")
        expectTrue(furthest(positions(old(file), recording: nil).at) <= 31, "and within half a minute even if the recording's length is unknown")
        var two = TranscriptDocument()
        two.notePause(seconds: 119, atOffset: 10)
        two.append(text: "A.", startOffset: 20, gapBefore: 5)
        two.notePause(seconds: 61, atOffset: 30)
        two.append(text: "B.", startOffset: 40, gapBefore: 5)
        var f2 = fm(audio: "T.m4a"); f2.endedAt = t0.addingTimeInterval(50 + 180)
        let t = positions(old(two.render(frontmatter: f2)), recording: 50).at
        expectTrue(t.count == 2 && abs(t[0] - 20) <= 31 && abs(t[1] - 40) <= 2 && t[0] <= t[1], "with two long pauses: right after the last, within half a minute between them, and in order (\(t))")
        expectTrue(positions(file.replacingOccurrences(of: "pauses: [281.60, 12.40]", with: "pauses: [281.60]"), recording: 100).exact == false, "a `pauses:` that doesn't match the markers is not trusted")

        // Edited by hand, or damaged.
        let notPauses = ["-2 s", "nan s", "inf min", "1 min -30 s", "1e999 s", "1e308 h"].map { "[paused \($0)]" }
        expect(notPauses.filter(RecordingTimeline.isPause).joined(separator: " "), "", "a marker with a negative or endless length is not a pause, and doesn't crash")
        expectTrue(["[paused 0 s]", "[paused 12 s]", "[paused 1 h 4 min]"].allSatisfy(RecordingTimeline.isPause), "real markers still are")
        func exact(_ pauses: String, markers: Int) -> Bool {
            let body = (["[00:00] A."] + (0..<markers).map { "[paused 5 s]\n\n[0\($0 + 1):00] B." }).joined(separator: "\n\n")
            return RecordingTimeline(fields: ["pauses": pauses], body: body, recordingSeconds: nil).isExact
        }
        expectTrue(exact("[5, 10]", markers: 2) && exact("[]", markers: 0), "a whole `pauses:` list is exact, also an empty one")
        expect(["[5,,10]", "[5, , 10]", "[,5,10]", "[5,10,]"].filter { exact($0, markers: 2) }.joined(separator: " "), "", "a list with a part missing is not")

        // A labelling job queued by an earlier version has markers without the exact length.
        if let data = try? JSONEncoder().encode(doc), let json = String(data: data, encoding: .utf8) {
            let before = json.replacingOccurrences(of: #","pause":[0-9.]+"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #""pause":[0-9.]+,"#, with: "", options: .regularExpression)
            let back = try? JSONDecoder().decode(TranscriptDocument.self, from: Data(before.utf8))
            expectTrue(before != json && back?.body() == doc.body(), "a labelling job queued by the last version still opens")
        } else { expectTrue(false, "a labelling job queued by the last version still opens") }
    }
}

import Foundation

/// One stretch of one voice, as the diarizer reports it: seconds of meeting audio
/// (the same sample-counted clock as `DictationSession`'s offsets, so pauses are
/// not in it), and the diarizer's own id for the voice ("S1", "speaker_0", …).
public struct SpeakerTurn: Sendable, Equatable {
    public var start: Double
    public var end: Double
    public var speaker: String
    public init(start: Double, end: Double, speaker: String) {
        self.start = start; self.end = end; self.speaker = speaker
    }
}

/// Who said each piece of text (0.6). Pure: the diarizer's turns in, a label per
/// text span out. Labels are added after the meeting stops, never live.
public enum SpeakerLabels {

    /// A span that overlaps no turn takes the nearest turn within this many seconds
    /// (the VAD's segment edges and the diarizer's rarely line up exactly).
    public static let nearestTolerance = 1.0

    /// The raw speaker id for each `[start, end)` span: the turn with the most
    /// overlap; else the nearest turn within `nearestTolerance`; else the previous
    /// span's speaker (a short interjection the diarizer dropped); else nil.
    public static func assign(spans: [(start: Double, end: Double)], turns: [SpeakerTurn]) -> [String?] {
        let sorted = turns.filter { $0.end > $0.start }.sorted { $0.start < $1.start }
        var out: [String?] = []
        var previous: String?
        for span in spans {
            let s = span.start, e = max(span.end, span.start)
            var overlap: [String: Double] = [:]
            for t in sorted where t.start < e && t.end > s {
                overlap[t.speaker, default: 0] += min(e, t.end) - max(s, t.start)
            }
            var pick = overlap.max { a, b in a.value < b.value || (a.value == b.value && a.key > b.key) }?.key
            if pick == nil {
                var best: (String, Double)?
                for t in sorted {
                    let d = t.end <= s ? s - t.end : t.start - e
                    if d <= nearestTolerance, best == nil || d < best!.1 { best = (t.speaker, d) }
                }
                pick = best?.0 ?? previous
            }
            out.append(pick)
            if let pick { previous = pick }
        }
        return out
    }

    /// Display names: "Speaker 1", "Speaker 2", … in order of first appearance in
    /// `assigned` (transcript order). `me` is the raw id the phone owner's enrolled
    /// voice matched, shown as "Me" (hook for the 20 s voice setup; nil today).
    /// Fewer than two distinct voices → empty: a one-person transcript stays unlabelled,
    /// unless that one voice is the owner's ("Me"): then it is labelled Me.
    public static func names(for assigned: [String?], me: String? = nil) -> [String: String] {
        var order: [String] = []
        for case let id? in assigned where !order.contains(id) { order.append(id) }
        guard order.count >= 2 || (order.count == 1 && me != nil && order[0] == me) else { return [:] }
        var out: [String: String] = [:]
        var n = 0
        for id in order {
            if id == me { out[id] = "Me"; continue }
            n += 1
            out[id] = "Speaker \(n)"
        }
        return out
    }

    /// `assign` then `names`: the display label for each span, or all nil.
    public static func labels(spans: [(start: Double, end: Double)], turns: [SpeakerTurn], me: String? = nil) -> [String?] {
        let raw = assign(spans: spans, turns: turns)
        let map = names(for: raw, me: me)
        if map.isEmpty { return raw.map { _ in nil } }
        return raw.map { $0.flatMap { map[$0] } }
    }

    /// A piece of a transcribed span after splitting it where the voice changes.
    public struct Piece: Sendable, Equatable {
        public var start: Double
        public var end: Double
        public var text: String
        /// Display label ("Speaker 1", "Me") once named; the raw id before.
        public var speaker: String?
    }

    /// Shorter stretches of another voice inside a span don't split it (a cough,
    /// an "mm-hm" under someone else's sentence, or diarizer jitter at the edges).
    public static let minRunSeconds = 0.6

    /// Each span split where the speaker changes, with display labels. The voice
    /// detector closes a segment on a pause, and people often answer each other
    /// with less pause than that, so one segment can hold two speakers. The engine
    /// gives text without word times, so the split point is placed by how much of
    /// the span's speech came before the change, then moved to the nearest sentence
    /// end (where turns almost always change). Fewer than two voices overall: one
    /// unlabelled piece per span, as given.
    public static func pieces(spans: [(start: Double, end: Double, text: String)], turns: [SpeakerTurn],
                              me: String? = nil) -> [[Piece]] {
        let sorted = turns.filter { $0.end > $0.start }.sorted { $0.start < $1.start }
        let fallback = assign(spans: spans.map { (start: $0.start, end: $0.end) }, turns: sorted)
        var out: [[Piece]] = []
        for (i, span) in spans.enumerated() {
            let runs = speakerRuns(in: span.start, max(span.end, span.start), turns: sorted)
            if runs.count < 2 {
                out.append([Piece(start: span.start, end: span.end, text: span.text, speaker: runs.first?.speaker ?? fallback[i])])
                continue
            }
            out.append(split(span.text, start: span.start, end: span.end, runs: runs))
        }
        let map = names(for: out.flatMap { $0.map(\.speaker) }, me: me)
        if map.isEmpty {
            return spans.map { [Piece(start: $0.start, end: $0.end, text: $0.text, speaker: nil)] }
        }
        return out.map { ps in ps.map { var p = $0; p.speaker = p.speaker.flatMap { map[$0] }; return p } }
    }

    /// The voices inside `[s, e)`, in order: turns clipped to the span, same-speaker
    /// neighbours merged, runs shorter than `minRunSeconds` folded into a neighbour.
    static func speakerRuns(in s: Double, _ e: Double, turns: [SpeakerTurn]) -> [(speaker: String, start: Double, end: Double, speech: Double)] {
        var runs: [(speaker: String, start: Double, end: Double, speech: Double)] = []
        for t in turns where t.start < e && t.end > s {
            let a = max(s, t.start), b = min(e, t.end)
            guard b > a else { continue }
            if let last = runs.last, last.speaker == t.speaker {
                runs[runs.count - 1].end = max(last.end, b); runs[runs.count - 1].speech += b - a
            } else {
                runs.append((t.speaker, a, b, b - a))
            }
        }
        // Fold short runs into the longer neighbour, then re-merge.
        var changed = true
        while changed && runs.count > 1 {
            changed = false
            if let k = runs.indices.filter({ runs[$0].speech < minRunSeconds }).min(by: { runs[$0].speech < runs[$1].speech }) {
                let left = k > 0 ? runs[k - 1].speech : -1
                let right = k + 1 < runs.count ? runs[k + 1].speech : -1
                let into = left >= right ? k - 1 : k + 1
                runs[into].speech += runs[k].speech
                runs[into].start = min(runs[into].start, runs[k].start)
                runs[into].end = max(runs[into].end, runs[k].end)
                runs.remove(at: k)
                var merged: [(speaker: String, start: Double, end: Double, speech: Double)] = []
                for r in runs {
                    if let l = merged.last, l.speaker == r.speaker {
                        merged[merged.count - 1].end = r.end; merged[merged.count - 1].speech += r.speech
                    } else { merged.append(r) }
                }
                runs = merged
                changed = true
            }
        }
        return runs
    }

    /// Cuts `text` into one piece per run (see `pieces`).
    static func split(_ text: String, start: Double, end: Double,
                      runs: [(speaker: String, start: Double, end: Double, speech: Double)]) -> [Piece] {
        let words = text.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        let n = words.count
        let total = runs.reduce(0) { $0 + $1.speech }
        guard n >= 2, total > 0 else {
            let main = runs.max { $0.speech < $1.speech }?.speaker
            return [Piece(start: start, end: end, text: text, speaker: main)]
        }
        func endsSentence(_ w: String) -> Bool { w.hasSuffix(".") || w.hasSuffix("?") || w.hasSuffix("!") }
        var cuts: [Int] = []   // word index where each next run begins
        var before = 0.0
        let window = max(2, n / 5)
        for k in 0..<(runs.count - 1) {
            before += runs[k].speech
            let target = Int((Double(n) * before / total).rounded())
            let lo = max((cuts.last ?? 0) + 1, 1), hi = n - (runs.count - 1 - k)
            guard lo <= hi else { break }
            var best = min(max(target, lo), hi)
            var bestDist = Int.max
            for i in max(lo, target - window)...min(hi, target + window) where endsSentence(words[i - 1]) {
                if abs(i - target) < bestDist { best = i; bestDist = abs(i - target) }
            }
            cuts.append(best)
        }
        var out: [Piece] = []
        var from = 0
        for (k, run) in runs.enumerated() {
            let to = k < cuts.count ? cuts[k] : n
            guard to > from else { continue }
            let piece = words[from..<to].joined(separator: " ")
            if let last = out.last, last.speaker == run.speaker {
                out[out.count - 1].text += " " + piece; out[out.count - 1].end = run.end
            } else {
                out.append(Piece(start: k == 0 ? start : run.start, end: k == runs.count - 1 ? end : run.end,
                                 text: piece, speaker: run.speaker))
            }
            from = to
            if k == cuts.count { break }
        }
        return out
    }

    /// Splits `"Speaker 2: text"` / `"Me: text"` into label and text (saved transcripts).
    public static func split(_ line: String) -> (speaker: String?, text: String) {
        guard let colon = line.range(of: ": ") else { return (nil, line) }
        let head = String(line[..<colon.lowerBound])
        let isLabel = head == "Me" || (head.hasPrefix("Speaker ") && Int(head.dropFirst(8)) != nil)
        return isLabel ? (head, String(line[colon.upperBound...])) : (nil, line)
    }

    /// Diarization quality: fraction of spans whose label matches `truth` under the
    /// best one-to-one mapping of labels (greedy by co-occurrence; for tests/eval).
    public static func accuracy(predicted: [String?], truth: [String]) -> Double {
        guard !truth.isEmpty, predicted.count == truth.count else { return 0 }
        var co: [String: [String: Int]] = [:]
        for (p, t) in zip(predicted, truth) { if let p { co[p, default: [:]][t, default: 0] += 1 } }
        var pairs: [(String, String, Int)] = []
        for (p, m) in co { for (t, c) in m { pairs.append((p, t, c)) } }
        // Ties broken by name: dictionary order is random per run, and a greedy pick
        // on a tie could otherwise score the same labels differently (a flaky selftest).
        pairs.sort { ($0.2, $1.0, $1.1) > ($1.2, $0.0, $0.1) }
        var usedP = Set<String>(), usedT = Set<String>(), correct = 0
        for (p, t, c) in pairs where !usedP.contains(p) && !usedT.contains(t) {
            usedP.insert(p); usedT.insert(t); correct += c
        }
        return Double(correct) / Double(truth.count)
    }
}

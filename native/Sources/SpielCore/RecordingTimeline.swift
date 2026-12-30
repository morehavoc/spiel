import Foundation

/// Where a saved transcript's timestamps are in its recording.
///
/// A stamp is time into the meeting, pauses included; the recording has no audio for
/// the pauses. So a paragraph's place in the recording is its stamp less the pauses
/// marked above it: `TranscriptDocument` added exactly those when it stamped it.
public struct RecordingTimeline: Sendable, Equatable {
    /// Paused seconds above a paragraph with 0, 1, 2… pause markers before it.
    private let pausedBefore: [TimeInterval]
    /// False for a transcript saved before `pauses:` was written, where the lengths are worked out from the rounded markers.
    public let isExact: Bool
    /// Stamps are whole seconds, so one can be up to half a second after its first
    /// word. Playback starts this much earlier.
    public static let leadIn: TimeInterval = 0.5

    /// `recordingSeconds`: the recording's length, for transcripts without `pauses:`.
    public init(fields: [String: String], body: String, recordingSeconds: TimeInterval?) {
        var ranges: [ClosedRange<TimeInterval>] = []
        // A pause can't be longer than the time between the stamps around it.
        var lastStamp: TimeInterval = 0, sinceStamp: [Int] = []
        for paragraph in body.components(separatedBy: "\n\n").map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }) {
            if let range = Self.pausedRange(marker: paragraph) {
                sinceStamp.append(ranges.count)
                ranges.append(range)
            } else if let stamp = Self.stamp(of: paragraph) {
                for i in sinceStamp {
                    let most = max(ranges[i].lowerBound, stamp - lastStamp + 1)  // both stamps are rounded
                    ranges[i] = ranges[i].lowerBound...min(ranges[i].upperBound, most)
                }
                sinceStamp = []
                lastStamp = stamp
            }
        }
        let exact = fields["pauses"].map(Self.parse) ?? []
        let spans: [TimeInterval]
        if exact.count == ranges.count {
            spans = exact
            isExact = true
        } else {
            spans = Self.estimate(ranges, total: fields["duration_s"].flatMap(Double.init).flatMap { d in recordingSeconds.map { d - $0 } })
            isExact = false
        }
        pausedBefore = spans.reduce(into: [0]) { $0.append($0.last! + $1) }
    }

    /// Where to start playing for a paragraph stamped `stamp` with `pauses` markers above it.
    public func position(stamp: TimeInterval, pausesAbove pauses: Int) -> TimeInterval {
        max(0, stamp - pausedBefore[min(max(0, pauses), pausedBefore.count - 1)] - Self.leadIn)
    }

    /// The seconds in a paragraph's `[MM:SS]`; nil for markers and unstamped text.
    public static func stamp(of paragraph: String) -> TimeInterval? {
        guard paragraph.hasPrefix("["), let close = paragraph.firstIndex(of: "]") else { return nil }
        let inside = paragraph[paragraph.index(after: paragraph.startIndex)..<close]
        let parts = inside.split(separator: ":").map { Double($0) }
        guard parts.count > 1, inside.allSatisfy({ $0.isNumber || $0 == ":" }) else { return nil }
        return parts.reduce(0) { sum, part in sum.flatMap { s in part.map { s * 60 + $0 } } }
    }

    public static func isPause(_ marker: String) -> Bool { pausedRange(marker: marker) != nil }

    /// What `[paused 4 min]` can stand for: `formatDuration` rounds to a second below a
    /// minute and drops the seconds above it.
    static func pausedRange(marker: String) -> ClosedRange<TimeInterval>? {
        guard marker.hasPrefix("[paused "), marker.hasSuffix("]") else { return nil }
        let words = marker.dropFirst(8).dropLast().split(separator: " ")
        guard !words.isEmpty, words.count % 2 == 0 else { return nil }
        var seconds = 0.0
        for i in stride(from: 0, to: words.count, by: 2) {
            // Double() also reads "-2", "nan" and "inf".
            guard let n = Double(words[i]), n.isFinite, n >= 0 else { return nil }
            switch words[i + 1] {
            case "s": seconds += n
            case "min": seconds += n * 60
            case "h": seconds += n * 3600
            default: return nil
            }
        }
        guard seconds.isFinite else { return nil }
        return max(0, seconds - 0.5)...(seconds + (words.last == "s" ? 0.5 : 59.5))
    }

    /// Best guess at each pause when only the rounded markers were saved. All of them
    /// together are the meeting's length less the recording's, so one pause comes out
    /// a few seconds long (that length includes finishing up after Stop) and playback
    /// starts early; with several, what the rounding hid is shared out.
    static func estimate(_ ranges: [ClosedRange<TimeInterval>], total: TimeInterval?) -> [TimeInterval] {
        let least = ranges.reduce(0) { $0 + $1.lowerBound }
        let slack = ranges.reduce(0) { $0 + $1.upperBound - $1.lowerBound }
        guard slack > 0 else { return ranges.map(\.lowerBound) }
        let share = total.map { min(max(($0 - least) / slack, 0), 1) } ?? 0.5
        return ranges.map { $0.lowerBound + ($0.upperBound - $0.lowerBound) * share }
    }

    /// `[241.38, 65.02]`, the frontmatter's `pauses:` value.
    static func format(_ spans: [TimeInterval]) -> String {
        "[" + spans.map { String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), $0) }.joined(separator: ", ") + "]"
    }

    /// Empty if any part of the list is not a pause length, or missing (`[5,,10]`).
    static func parse(_ value: String) -> [TimeInterval] {
        let parts = value.trimmingCharacters(in: CharacterSet(charactersIn: "[] ")).split(separator: ",", omittingEmptySubsequences: false)
        let spans = parts.compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }.filter { $0 >= 0 && $0.isFinite }
        return spans.count == parts.count ? spans : []
    }
}

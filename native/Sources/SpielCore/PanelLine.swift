import Foundation

/// One paragraph as the Mac's Listen panel shows it: `[12:34] Speaker 1: text`, with
/// each part styled differently. Unlabelled and marker paragraphs have no name. Pure.
public struct PanelLine: Sendable, Equatable {
    /// `[12:34] `, empty for a marker.
    public let stamp: String
    /// `Speaker 1: ` as in the saved file, empty when unlabelled.
    public let name: String
    public let text: String

    public init(_ p: TranscriptDocument.Paragraph) {
        stamp = p.isMarker ? "" : "[\(TranscriptDocument.formatOffset(p.offset))] "
        name = p.isMarker ? "" : p.speaker.map { "\($0): " } ?? ""
        text = p.text
    }

    /// What is on screen, so comparing it says whether the line must be drawn again:
    /// a new offset or a new speaker counts as much as new words.
    public var string: String { stamp + name + text }
    /// UTF-16 length of everything before the words.
    public var prefixLength: Int { (stamp + name).utf16.count }

    // Labelling re-cuts paragraphs and adds names, so neither a line number nor a
    // character offset survives it. The words do: a reading position is the number of
    // non-space characters of transcript above it.

    /// Transcript characters before UTF-16 offset `offset` of line `index`.
    public static func position(in lines: [PanelLine], line index: Int, offset: Int) -> Int {
        guard lines.indices.contains(index) else { return 0 }
        let l = lines[index]
        let inText = max(0, min(offset - l.prefixLength, l.text.utf16.count))
        return lines[..<index].reduce(0) { $0 + solid($1.text) } + solid(String(decoding: Array(l.text.utf16.prefix(inText)), as: UTF16.self))
    }

    /// The line and UTF-16 offset where that position is now.
    public static func find(_ position: Int, in lines: [PanelLine]) -> (line: Int, offset: Int)? {
        var left = position
        for (i, l) in lines.enumerated() {
            let n = solid(l.text)
            guard left < n else { left -= n; continue }
            if left == 0 { return (i, 0) }
            var utf16 = 0
            for c in l.text {
                if !c.isWhitespace { if left == 0 { break }; left -= 1 }
                utf16 += c.utf16.count
            }
            return (i, l.prefixLength + utf16)
        }
        return lines.isEmpty ? nil : (lines.count - 1, 0)
    }

    private static func solid(_ s: String) -> Int { s.reduce(0) { $1.isWhitespace ? $0 : $0 + 1 } }
}

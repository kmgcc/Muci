// Millisecond projection for Muci's persisted TTML profile. Parsing,
// encoding detection and syntax-specific repairs belong to MelismaFormats.
// This is not a second playback model; the renderer uses LyricsDocument.
import Foundation
import MelismaFormats
import MelismaModel

nonisolated struct ParsedLyrics: Equatable, Sendable {
    nonisolated struct Word: Equatable, Sendable {
        var text: String
        var startMs: Int
        var endMs: Int

        /// Whitespace between timed words; written as plain text, its times are ignored.
        var isSpacing: Bool { text.allSatisfy(\.isWhitespace) }
    }

    nonisolated struct Line: Equatable, Sendable {
        var words: [Word]
        var startMs: Int
        var endMs: Int
        var translation: String?
        var romanization: String?
        /// Background vocals; written into the preceding line as an `x-bg` span.
        var isBackground = false
        /// Right-aligned duet line; written with the `v2` agent.
        var isDuet = false

        var text: String { words.map(\.text).joined() }
    }

    var lines: [Line]
}

nonisolated extension ParsedLyrics {
    /// Project raw lines before background grouping. Muci's editor needs the
    /// original source order, and the writer assigns its own agent/key pairs.
    static func parse(_ format: LyricsFormat, _ text: String) throws -> ParsedLyrics {
        let document: LyricsDocument
        do {
            document = try LyricsParser().parseDocument(text, options: .init(format: format))
        } catch LyricsFormatError.emptyLyrics {
            throw LyricsConversionError.noLyricLines
        }
        func milliseconds(_ seconds: Double) throws -> Int {
            // Leave headroom for offsets and the open-tail fallback. Never trap
            // on a syntactically valid but unrepresentable decimal timestamp.
            guard let result = Int(exactly: (seconds * 1_000).rounded()),
                  result >= 0, result <= Int.max / 4 else { throw LyricsConversionError.noLyricLines }
            return result
        }
        func project(_ line: LyricLine) throws -> Line {
            let words = try line.words.map { word in
                try Word(text: word.text, startMs: milliseconds(word.range.start),
                         endMs: milliseconds(word.range.end ?? word.range.start))
            }
            return try Line(words: words, startMs: milliseconds(line.range.start),
                            endMs: milliseconds(line.range.end ?? line.range.start),
                            translation: line.translations.first?.text,
                            romanization: line.romanizations.first?.text,
                            isBackground: line.isBackground, isDuet: line.isDuet)
        }
        var lines: [Line] = []
        lines.reserveCapacity(document.groups.count)
        for group in document.groups {
            try Task.checkCancellation()
            lines.append(try project(group.main))
            if let background = group.background { lines.append(try project(background)) }
        }
        return ParsedLyrics(lines: lines)
    }

    /// Lines that carry no usable end (line-timed sources) are shown until the next line,
    /// or for this long when they are the last line.
    static let fallbackLastLineDurationMs = 4_000

    /// Attaches line-timed side texts to the lines that start at the same time, in order.
    mutating func attachTranslation(_ entries: [LyricsTimestamp.TimedText]) {
        var pendingByTime = Dictionary(grouping: entries, by: \.ms)
        for index in lines.indices {
            guard var pending = pendingByTime[lines[index].startMs], !pending.isEmpty else { continue }
            let text = pending.removeFirst().text
            pendingByTime[lines[index].startMs] = pending
            lines[index].translation = text
        }
    }

    func shifted(byMs delta: Int) -> ParsedLyrics {
        guard delta != 0 else { return self }
        var result = self
        for lineIndex in result.lines.indices {
            result.lines[lineIndex].startMs += delta
            result.lines[lineIndex].endMs += delta
            for wordIndex in result.lines[lineIndex].words.indices {
                result.lines[lineIndex].words[wordIndex].startMs += delta
                result.lines[lineIndex].words[wordIndex].endMs += delta
            }
        }
        return result
    }

    /// Lyrics ready for TTML: empty lines dropped, negative or inverted times repaired,
    /// line ranges widened to cover their words, and missing line ends filled in.
    func normalized() -> ParsedLyrics {
        var result = lines.compactMap(Self.normalizedLine)
        for index in result.indices where result[index].endMs <= result[index].startMs {
            let start = result[index].startMs
            let nextStart = result[(index + 1)...].first { $0.startMs > start }?.startMs
            result[index].endMs = nextStart ?? start + Self.fallbackLastLineDurationMs
            // A line-timed source stores the whole line as one zero-length word.
            if result[index].words.count == 1 {
                result[index].words[0].endMs = result[index].endMs
            }
        }
        return ParsedLyrics(lines: result)
    }

    private static func normalizedLine(_ source: Line) -> Line? {
        var line = source
        line.words = line.words.filter { !$0.text.isEmpty }.map { word in
            var word = word
            word.startMs = max(0, word.startMs)
            word.endMs = max(word.startMs, word.endMs)
            return word
        }
        while line.words.first?.isSpacing == true { line.words.removeFirst() }
        while line.words.last?.isSpacing == true { line.words.removeLast() }
        if let firstIndex = line.words.firstIndex(where: { !$0.isSpacing }) {
            line.words[firstIndex].text = line.words[firstIndex].text.replacingOccurrences(of: "^\\s+", with: "", options: .regularExpression)
        }
        if let lastIndex = line.words.lastIndex(where: { !$0.isSpacing }) {
            line.words[lastIndex].text = line.words[lastIndex].text.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
        }
        guard !line.words.isEmpty else { return nil }
        for i in 1..<line.words.count {
            if !line.words[i].isSpacing && line.words[i].text.hasPrefix(" ") {
                let trimmed = line.words[i].text.replacingOccurrences(of: "^\\s+", with: "", options: .regularExpression)
                line.words[i].text = trimmed
                if !line.words[i - 1].isSpacing && !line.words[i - 1].text.hasSuffix(" ") {
                    line.words[i - 1].text += " "
                }
            }
        }

        let timedWords = line.words.filter { !$0.isSpacing }
        guard let firstStart = timedWords.map(\.startMs).min(),
              let lastEnd = timedWords.map(\.endMs).max() else { return nil }
        line.startMs = min(max(0, line.startMs), firstStart)
        line.endMs = max(line.endMs, lastEnd)
        line.translation = nonEmpty(line.translation)
        line.romanization = nonEmpty(line.romanization)
        return line
    }

    private static func nonEmpty(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

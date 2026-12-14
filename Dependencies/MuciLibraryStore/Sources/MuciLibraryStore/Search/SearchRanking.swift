import Foundation

public enum SearchField: String, CaseIterable, Sendable, Hashable {
    case title, artist, album, albumArtist, path, format, lyrics
}

/// A part of a lyric line, in characters.
public struct SearchHighlight: Sendable, Hashable {
    public var location: Int
    public var length: Int
}

public struct LyricMatch: Sendable, Equatable {
    public var line: String
    public var time: Double?
    public var highlights: [SearchHighlight]
}

public struct SearchHit: Sendable, Equatable, Identifiable {
    public var id: String
    public var score: Double
    public var lyric: LyricMatch?
}

/// Scores one candidate (v1's formula; prototype report §8): exact, prefix
/// and substring matches by field, shared runs and small typos for the
/// rest, then a little for what is played often or liked.
struct SearchRanking {
    let query: SearchQuery
    let fields: Set<SearchField>
    private let all: Bool

    init(query: SearchQuery, fields: Set<SearchField>) {
        self.query = query
        self.fields = fields
        all = fields.count == SearchField.allCases.count
    }

    var minimumScore: Double { query.count <= 1 ? 120 : 55 }

    /// One song's search text: normalized, spaces removed.
    struct Candidate {
        var title: [UInt8], artist: [UInt8], credits: [UInt8], album: [UInt8], albumArtist: [UInt8], path: [UInt8], format: [UInt8], lyrics: [UInt8]
    }

    /// A field's points for an exact, prefix, substring and similar match,
    /// and for each query run it has.
    private struct Weights { var exact: Double, prefix: Double, contains: Double, fuzzy: Double, run: Double }

    /// `lyrics`: whether the lyrics themselves match.
    func score(_ candidate: Candidate) -> (score: Double, lyrics: Bool) {
        var score = 0.0, runs = 0.0, runHits = 0
        func add(_ field: SearchField, _ text: [UInt8], _ weights: Weights) {
            guard fields.contains(field), !text.isEmpty else { return }
            let matches = text.withUnsafeBufferPointer { query.grams.matches(in: $0) }
            runs += Double(matches.hits) * weights.run
            runHits += matches.hits
            score += self.score(text, matches, weights)
        }
        add(.title, candidate.title, Weights(exact: 1000, prefix: 760, contains: 460, fuzzy: 240, run: 12))
        add(.artist, candidate.artist, Weights(exact: 420, prefix: 320, contains: 220, fuzzy: 140, run: 8))
        add(.artist, candidate.credits, Weights(exact: 390, prefix: 290, contains: 200, fuzzy: 125, run: 8))
        add(.album, candidate.album, Weights(exact: 220, prefix: 160, contains: 110, fuzzy: 70, run: 4))
        add(.albumArtist, candidate.albumArtist, Weights(exact: 300, prefix: 230, contains: 150, fuzzy: 100, run: 4))
        add(.path, candidate.path, Weights(exact: 160, prefix: 120, contains: 90, fuzzy: 60, run: 2))
        add(.format, candidate.format, Weights(exact: 180, prefix: 130, contains: 90, fuzzy: 50, run: 2))

        if fields.contains(.title), fields.contains(.artist) { score += combined(candidate, &runs, &runHits) }
        var lyrics = false
        if fields.contains(.lyrics), query.count > 1, !candidate.lyrics.isEmpty {
            let points = lyricScore(candidate.lyrics)
            lyrics = points > 0
            score += points
            let hits = candidate.lyrics.withUnsafeBufferPointer { query.grams.matches(in: $0).hits }
            runs += Double(hits)
            runHits += hits
        }
        // A whole word somewhere, rather than parts of other words.
        let words = query.tokens.filter { $0.count > 1 }
        if !words.isEmpty, named(candidate).contains(where: { text in words.contains { Self.contains(text, $0) } }) { score += 40 }
        if runs > 0 { score += runs * (0.55 + min(1, Double(runHits) / Double(max(query.grams.count, 1)))) }
        return (score, lyrics)
    }

    private func named(_ candidate: Candidate) -> [[UInt8]] {
        [(SearchField.title, candidate.title), (.artist, candidate.artist), (.artist, candidate.credits), (.album, candidate.album),
         (.albumArtist, candidate.albumArtist), (.path, candidate.path), (.lyrics, candidate.lyrics)].filter { fields.contains($0.0) }.map(\.1)
    }

    /// Plays, taste and how recently it was played.
    static func habit(playCount: Int, preference: Double, lastPlayedAt: Int64?, now: Int64) -> Double {
        var score = min(16, log(Double(max(playCount, 0)) + 1) * 3) + max(-8, min(8, preference * 2))
        if let lastPlayedAt { score += max(0, 5 - min(5, Double(max(0, now - lastPlayedAt)) / 86_400_000 / 14)) }
        return score
    }

    private func score(_ text: [UInt8], _ matches: (hits: Int, total: Int), _ weights: Weights) -> Double {
        if text == query.compact { return weights.exact }
        if text.starts(with: query.compact) { return weights.prefix }
        if Self.contains(text, query.compact) { return weights.contains }
        var score = 0.0
        let hits = query.tokens.filter { Self.contains(text, $0) }.count
        if hits > 0 { score += weights.contains * 0.45 * Double(hits) / Double(query.tokens.count) }
        guard query.count >= 3 else { return score }
        let similarity = Double(2 * matches.hits) / Double(max(1, query.grams.count + matches.total))
        if similarity >= 0.42 { score += weights.fuzzy * similarity }
        if query.count <= 32, text.count <= 64 * 4 {
            let scalars = Self.scalars(text)
            let limit = query.count <= 4 ? 1 : query.count <= 8 ? 2 : 3
            if scalars.count <= 64, let distance = Self.distance(query.compactScalars, scalars, limit: limit) {
                score += weights.fuzzy * max(0, 1 - Double(distance) / Double(max(query.count, scalars.count)))
            }
        }
        return score
    }

    /// Title and artist typed together, in either order.
    private func combined(_ candidate: Candidate, _ runs: inout Double, _ runHits: inout Int) -> Double {
        let title = candidate.title, artist = candidate.artist
        let joined = title + artist + candidate.credits + candidate.albumArtist + candidate.album
        let matches = joined.withUnsafeBufferPointer { query.grams.matches(in: $0) }
        runs += Double(matches.hits) * 10
        runHits += matches.hits
        var score = 0.0
        if all, query.count >= 2, Self.contains(joined, query.compact) { score += 360 }
        if query.tokens.count >= 2 {
            let titleHits = query.tokens.filter { Self.contains(title, $0) }.count
            let artistHits = query.tokens.filter { Self.contains(artist, $0) }.count
            if titleHits > 0, artistHits > 0 { score += 340 }
            score += 160 * Double(titleHits + artistHits) / Double(query.tokens.count)
        }
        if query.count >= 2, splits(title, artist) || splits(artist, title) { score += 300 }
        if Double(2 * matches.hits) / Double(max(1, query.grams.count + matches.total)) >= 0.52 { score += 130 }
        return score
    }

    /// The query is the start of `a` followed by the start of `b`.
    private func splits(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        let shared = zip(query.compact, a).prefix { $0 == $1 }.count
        guard shared > 0, !b.isEmpty else { return false }
        for split in stride(from: min(shared, query.compact.count - 1), to: 0, by: -1) {
            let rest = query.compact[split...]
            // Not inside a character.
            if let byte = rest.first, byte & 0xC0 == 0x80 { continue }
            if rest.count <= b.count, zip(rest, b).allSatisfy(==) { return true }
        }
        return false
    }

    private func lyricScore(_ lyrics: [UInt8]) -> Double {
        // A line typed as it is sung outweighs a title that is merely alike.
        var score = Self.contains(lyrics, query.compact) ? (query.count < 4 ? 115.0 : 180) : 0
        let hits = zip(query.tokens, query.tokenScalars).filter { $1.count > 1 && Self.contains(lyrics, $0) }.count
        if hits > 0 { score += 55 * Double(hits) / Double(query.tokens.count) }
        return score
    }

    // MARK: Lyric line

    /// The line that matches best, with what to highlight in it.
    func lyricMatch(lines: [String], times: [Double?]) -> LyricMatch? {
        guard query.count > 1 else { return nil }
        var best: (score: Double, match: LyricMatch)?
        let normalized = Self.scalars(query.normalized)
        for (index, line) in lines.enumerated() {
            let mapped = SearchText.mapped(line)
            guard !mapped.compact.isEmpty else { continue }
            var ranges = Self.ranges(of: normalized, in: mapped.normalized, at: mapped.normalizedAt)
            let whole = !ranges.isEmpty
            let compact = Self.ranges(of: query.compactScalars, in: mapped.compact, at: mapped.compactAt)
            ranges += compact
            var tokenHits = 0
            for token in query.tokenScalars where token.count > 1 {
                let found = Self.ranges(of: token, in: mapped.normalized, at: mapped.normalizedAt)
                if !found.isEmpty { tokenHits += 1 }
                ranges += found
            }
            let merged = Self.merge(ranges)
            guard !merged.isEmpty else { continue }
            let score = Double(merged.reduce(0) { $0 + $1.length }) + (whole ? 120 : 0) + (compact.isEmpty ? 0 : 90)
                + Double(tokenHits) * 18 - min(30, Double(line.count) * 0.08)
            if score > best?.score ?? 0 {
                best = (score, LyricMatch(line: line, time: times.indices.contains(index) ? times[index] : nil, highlights: merged))
            }
        }
        return best?.match
    }

    private static func ranges(of needle: [UInt32], in text: [UInt32], at offsets: [Int]) -> [SearchHighlight] {
        guard !needle.isEmpty, needle.count <= text.count else { return [] }
        return (0...(text.count - needle.count)).compactMap { start in
            guard text[start] == needle[0], text[start..<(start + needle.count)].elementsEqual(needle) else { return nil }
            return SearchHighlight(location: offsets[start], length: offsets[start + needle.count - 1] - offsets[start] + 1)
        }
    }

    private static func merge(_ ranges: [SearchHighlight]) -> [SearchHighlight] {
        var merged: [SearchHighlight] = []
        for range in ranges.sorted(by: { ($0.location, -$0.length) < ($1.location, -$1.length) }) {
            if let last = merged.last, range.location <= last.location + last.length {
                merged[merged.count - 1].length = max(last.location + last.length, range.location + range.length) - last.location
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    // MARK: Bytes

    private static func contains(_ text: [UInt8], _ part: [UInt8]) -> Bool {
        guard !part.isEmpty, part.count <= text.count else { return false }
        return text.withUnsafeBytes { text in part.withUnsafeBytes { part in memmem(text.baseAddress!, text.count, part.baseAddress!, part.count) != nil } }
    }

    private static func scalars(_ text: [UInt8]) -> [UInt32] { String(decoding: text, as: UTF8.self).unicodeScalars.map(\.value) }

    /// Edits between two texts; nil above `limit`.
    private static func distance(_ a: [UInt32], _ b: [UInt32], limit: Int) -> Int? {
        guard abs(a.count - b.count) <= limit else { return nil }
        var previous = Array(0...b.count), current = Array(repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            current[0] = i
            var least = i
            for j in stride(from: 1, through: b.count, by: 1) {
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
                least = min(least, current[j])
            }
            if least > limit { return nil }
            swap(&previous, &current)
        }
        return previous[b.count] <= limit ? previous[b.count] : nil
    }
}

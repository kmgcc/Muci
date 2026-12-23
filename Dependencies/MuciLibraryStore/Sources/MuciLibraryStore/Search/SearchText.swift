import Foundation

/// Text as search compares it: compatibility forms, case, accents and width
/// folded; everything but letters, digits and CJK becomes one space.
public enum SearchText {
    private static let locale = Locale(identifier: "en_US_POSIX")

    public static func normalize(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        var gap = false
        for scalar in fold(text).unicodeScalars {
            if isSearchable(scalar) {
                if gap, !result.isEmpty { result.append(" ") }
                gap = false
                result.append(scalar)
            } else {
                gap = true
            }
        }
        return String(result)
    }

    public static func compact(_ normalized: String) -> String { normalized.filter { $0 != " " } }

    static func fold(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: locale).lowercased()
    }

    /// A line with, for every searchable scalar, the character it came from.
    static func mapped(_ line: String) -> (normalized: [UInt32], normalizedAt: [Int], compact: [UInt32], compactAt: [Int]) {
        var normalized: [UInt32] = [], normalizedAt: [Int] = [], compact: [UInt32] = [], compactAt: [Int] = []
        var gap = false
        for (offset, character) in line.enumerated() {
            for scalar in fold(String(character)).unicodeScalars {
                guard isSearchable(scalar) else { gap = true; continue }
                if gap, !normalized.isEmpty {
                    normalized.append(0x20)
                    normalizedAt.append(offset)
                }
                gap = false
                normalized.append(scalar.value)
                normalizedAt.append(offset)
                compact.append(scalar.value)
                compactAt.append(offset)
            }
        }
        return (normalized, normalizedAt, compact, compactAt)
    }

    private static func isSearchable(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.isASCII { return (0x30...0x39).contains(scalar.value) || (0x61...0x7A).contains(scalar.value) || (0x41...0x5A).contains(scalar.value) }
        return switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .decimalNumber, .letterNumber, .otherNumber, .nonspacingMark, .spacingMark, .enclosingMark: true
        default: false
        }
    }
}

/// One search, prepared once and compared with every candidate.
struct SearchQuery {
    let normalized: [UInt8]
    let compact: [UInt8]
    let compactScalars: [UInt32]
    let tokens: [[UInt8]]
    let tokenScalars: [[UInt32]]
    let grams: GramSet

    init?(_ text: String) {
        let normalizedText = SearchText.normalize(text)
        guard !normalizedText.isEmpty else { return nil }
        let compactText = SearchText.compact(normalizedText)
        normalized = Array(normalizedText.utf8)
        compact = Array(compactText.utf8)
        compactScalars = compactText.unicodeScalars.map(\.value)
        let parts = normalizedText.split(separator: " ").map(String.init)
        tokens = parts.map { Array($0.utf8) }
        tokenScalars = parts.map { $0.unicodeScalars.map(\.value) }
        grams = GramSet(compactScalars)
    }

    var count: Int { compactScalars.count }

    func text(_ range: Range<Int>) -> String {
        var view = String.UnicodeScalarView()
        for value in compactScalars[range] { view.append(Unicode.Scalar(value) ?? " ") }
        return String(view)
    }

    /// The query's distinct runs of `size` characters.
    func runs(of size: Int) -> [String] {
        guard count >= size else { return [] }
        var seen = Set<String>()
        return (0...(count - size)).map { text($0..<($0 + size)) }.filter { seen.insert($0).inserted }
    }
}

/// The query's 2- and 3-character runs (1 or 2 for a shorter query), found
/// in a text in one pass without building the text's own runs.
struct GramSet {
    private var slots: [UInt64]
    private var indices: [Int16]
    private let mask: Int
    private let sizes: ClosedRange<Int>
    let count: Int

    init(_ scalars: [UInt32]) {
        sizes = scalars.count >= 3 ? 2...3 : max(1, scalars.count)...max(1, scalars.count)
        var keys: [UInt64] = []
        var seen = Set<UInt64>()
        for size in sizes where scalars.count >= size {
            for start in 0...(scalars.count - size) where keys.count < 256 {
                let key = scalars[start..<(start + size)].reduce(UInt64(0)) { $0 << 21 | UInt64($1) }
                if seen.insert(key).inserted { keys.append(key) }
            }
        }
        count = keys.count
        var capacity = 16
        while capacity < keys.count * 4 { capacity *= 2 }
        mask = capacity - 1
        slots = Array(repeating: 0, count: capacity)
        indices = Array(repeating: -1, count: capacity)
        for (index, key) in keys.enumerated() {
            var slot = Self.hash(key) & mask
            while slots[slot] != 0 { slot = (slot + 1) & mask }
            slots[slot] = key
            indices[slot] = Int16(index)
        }
    }

    private static func hash(_ key: UInt64) -> Int { Int(truncatingIfNeeded: (key &* 0x9E37_79B9_7F4A_7C15) >> 32) }

    /// How many of the query's runs `text` has, and how many runs `text` has in all.
    func matches(in text: UnsafeBufferPointer<UInt8>) -> (hits: Int, total: Int) {
        guard count > 0 else { return (0, 0) }
        var found: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
        var first: UInt64 = 0, second: UInt64 = 0, length = 0
        slots.withUnsafeBufferPointer { slots in
            indices.withUnsafeBufferPointer { indices in
                @inline(__always) func look(_ key: UInt64) {
                    var slot = Self.hash(key) & mask
                    while slots[slot] != 0 {
                        if slots[slot] == key {
                            let index = Int(indices[slot])
                            switch index >> 6 {
                            case 0: found.0 |= 1 << UInt64(index & 63)
                            case 1: found.1 |= 1 << UInt64(index & 63)
                            case 2: found.2 |= 1 << UInt64(index & 63)
                            default: found.3 |= 1 << UInt64(index & 63)
                            }
                            return
                        }
                        slot = (slot + 1) & mask
                    }
                }
                var at = 0
                while at < text.count {
                    let byte = text[at]
                    var scalar: UInt64
                    if byte < 0x80 { scalar = UInt64(byte); at += 1 }
                    else if byte < 0xE0 { scalar = UInt64(byte & 0x1F); at += 1; Self.follow(text, &at, &scalar, 1) }
                    else if byte < 0xF0 { scalar = UInt64(byte & 0x0F); at += 1; Self.follow(text, &at, &scalar, 2) }
                    else { scalar = UInt64(byte & 0x07); at += 1; Self.follow(text, &at, &scalar, 3) }
                    if scalar == 0x20 { continue }
                    length += 1
                    if sizes.lowerBound == 1 { look(scalar) }
                    if sizes.contains(2), length >= 2 { look(second << 21 | scalar) }
                    if sizes.upperBound == 3, length >= 3 { look(first << 42 | second << 21 | scalar) }
                    first = second
                    second = scalar
                }
            }
        }
        let hits = found.0.nonzeroBitCount + found.1.nonzeroBitCount + found.2.nonzeroBitCount + found.3.nonzeroBitCount
        return (hits, sizes.reduce(0) { $0 + max(0, length - $1 + 1) })
    }

    @inline(__always)
    private static func follow(_ text: UnsafeBufferPointer<UInt8>, _ at: inout Int, _ scalar: inout UInt64, _ count: Int) {
        for _ in 0..<count where at < text.count {
            scalar = scalar << 6 | UInt64(text[at] & 0x3F)
            at += 1
        }
    }
}

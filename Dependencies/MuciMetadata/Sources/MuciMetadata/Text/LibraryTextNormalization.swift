import Foundation

/// Shared string-level canonicalization for library identity fields.
///
/// This type deliberately has no `Track` dependency, so credits, external
/// matching and lightweight test targets can use exactly the same rules.
public nonisolated enum LibraryTextNormalization {
    public static let unknownArtist = "未知歌手"

    public static func normalize(_ value: String?, fallback: String) -> String {
        comparisonKey(display(value, fallback: fallback))
    }

    static func display(_ value: String?, fallback: String) -> String {
        let collapsed = collapsedWhitespace(value)
        return collapsed.isEmpty ? fallback : collapsed
    }

    static func collapsedWhitespace(_ value: String?) -> String {
        (value ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
    }

    static func comparisonKey(_ value: String) -> String {
        value
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            .lowercased()
    }
}

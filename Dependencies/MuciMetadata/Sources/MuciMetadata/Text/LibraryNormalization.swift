//
//  LibraryNormalization.swift
//  myPlayer2
//
//  How artist and album names are compared, split and shown.
//

import Foundation
import MuciFoundation

public nonisolated enum LibraryNormalization {
    public static let unknownTitle = "未知歌曲"
    public static let unknownArtist = LibraryTextNormalization.unknownArtist
    public static let unknownAlbum = "未知专辑"

    /// §10.4: an explicit COMPILATION flag is authoritative evidence and is
    /// consulted before any alias-string guessing; `false` is equally
    /// authoritative because TCMP=0 explicitly marks a non-compilation.
    public static func isCompilationAlbumType(
        _ value: String?,
        primaryArtist: String? = nil,
        explicitCompilation: Bool? = nil
    ) -> Bool {
        if let explicitCompilation { return explicitCompilation }
        let candidates = [value, primaryArtist].compactMap { optional in
            optional?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let aliases: Set<String> = [
            "compilation",
            "various artists",
            "variousartists",
            "various artist",
            "合辑",
            "合集",
            "群星",
            "群星合集",
            "杂锦"
        ]
        return candidates.contains { aliases.contains(comparisonKey($0).replacingOccurrences(of: " ", with: ""))
            || aliases.contains(comparisonKey($0)) }
    }

    private static let unknownAlbumAliases = [
        "",
        "unknown album",
        "untitled album",
        "无专辑",
        "未知专辑",
        "未知唱片集",
        "未标注专辑"
    ]

    public static func normalizeArtist(_ value: String?) -> String {
        normalize(value, fallback: unknownArtist)
    }

    public static func normalizeAlbum(_ value: String?) -> String {
        comparisonKey(canonicalAlbumTitle(value))
    }

    public static func normalizedAlbumKey(album: String?) -> String {
        normalizeAlbum(album)
    }

    static func normalizedAlbumKey(album: String?, artist _: String?) -> String {
        normalizedAlbumKey(album: album)
    }

    static func displayArtist(_ value: String?) -> String {
        display(value, fallback: unknownArtist)
    }

    public static func artistComponents(_ value: String?) -> [(canonicalName: String, displayName: String)] {
        let displayName = displayArtist(value)
        let unknownKey = normalizeArtist(nil)
        guard normalizeArtist(displayName) != unknownKey else {
            return [(unknownKey, unknownArtist)]
        }

        let names = splitArtistDisplayNames(displayName)
        var seen: Set<String> = []
        var components: [(canonicalName: String, displayName: String)] = []
        for name in names {
            let key = normalizeArtist(name)
            guard key != unknownKey, !seen.contains(key) else { continue }
            seen.insert(key)
            components.append((key, name))
        }

        if components.isEmpty {
            return [(normalizeArtist(displayName), displayName)]
        }
        return components
    }

    public static func displayAlbum(_ value: String?) -> String {
        let canonical = canonicalAlbumTitle(value)
        return comparisonKey(canonical) == comparisonKey(unknownAlbum)
            ? ""
            : canonical
    }

    public static func isUnknownArtist(_ value: String?) -> Bool {
        guard let value else { return true }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        if unknownArtistNames.contains(trimmed.lowercased())
            || unknownArtistNames.contains(placeholderKey(trimmed))
        { return true }
        return normalizeArtist(value) == normalizeArtist(nil)
    }

    public static func isUnknownAlbum(_ value: String?) -> Bool {
        guard let value else { return true }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        if unknownAlbumNames.contains(trimmed.lowercased())
            || unknownAlbumNames.contains(placeholderKey(trimmed))
        { return true }
        return comparisonKey(canonicalAlbumTitle(value)) == comparisonKey(unknownAlbum)
    }

    /// A provider query built from a placeholder identity is worse than no
    /// query at all: it narrows the search to nothing and lets a bogus artist
    /// veto every candidate. These return "" instead, so callers search by
    /// the fields that do carry information.
    public static func searchSeedArtist(_ value: String?) -> String {
        guard !isUnknownArtist(value) else { return "" }
        return value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    public static func searchSeedAlbum(_ value: String?) -> String {
        guard !isUnknownAlbum(value) else { return "" }
        return value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private static let unknownArtistNames: Set<String> = [
        "未知歌手", "未知艺人", "未知艺术家", "未知", "群星", "合辑",
        "unknown", "unknown artist", "unkown", "unkown artist", "<unknown>",
        "various artists", "various", "v.a.", "va", "none", "n/a", "null",
    ]

    private static let unknownAlbumNames: Set<String> = [
        "未知专辑", "未知唱片", "未知唱片集", "未标注专辑", "未命名专辑", "无专辑",
        "unknown", "unknown album", "untitled", "untitled album", "<unknown>",
        "none", "n/a", "null",
    ]

    /// Comparison key for placeholder names: `未知艺人 (Unknown)` and
    /// `未知专辑、` name the same placeholder as their bare forms.
    private static func placeholderKey(_ value: String) -> String {
        var key = value.lowercased()
        key = key.replacingOccurrences(
            of: #"[\(（\[【<][^\)）\]】>]*[\)）\]】>]"#,
            with: "",
            options: .regularExpression
        )
        key = key.trimmingCharacters(
            in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        )
        return key.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
    }

    private static func normalize(_ value: String?, fallback: String) -> String {
        LibraryTextNormalization.normalize(value, fallback: fallback)
    }

    private static func display(_ value: String?, fallback: String) -> String {
        LibraryTextNormalization.display(value, fallback: fallback)
    }

    private static func collapsedWhitespace(_ value: String?) -> String {
        LibraryTextNormalization.collapsedWhitespace(value)
    }

    // Compiled once: artist matching runs for every track a Home card scans.
    private static let artistSplitPattern: NSRegularExpression? = {
        // "&", "+" and "/" are deliberately absent: plan §10.2/§3 forbids
        // splitting them without explicit user confirmation.
        do {
            return try NSRegularExpression(
                pattern: #"\s*(?:[,;、，；×]|\\|\b(?:feat\.?|ft\.?|featuring|with|vs\.?)\b)\s*"#,
                options: [.caseInsensitive]
            )
        } catch {
            Log.error("Failed to compile artist split pattern: \(error)", category: .library)
            return nil
        }
    }()

    /// Every split artist name, including unknown placeholders, for callers
    /// that must notice a placeholder hidden inside a joined credit.
    public static func artistDisplayNameParts(_ value: String) -> [String] {
        splitArtistDisplayNames(value)
    }

    /// True for an empty title or any recognized unknown-album placeholder.
    public static func isPlaceholderAlbumTitle(_ value: String?) -> Bool {
        canonicalAlbumTitle(value) == unknownAlbum
    }

    private static func splitArtistDisplayNames(_ value: String) -> [String] {
        let prepared = value
            .replacingOccurrences(
                of: "[（(]\\s*(?:feat\\.?|ft\\.?|featuring|with)\\b",
                with: "; ",
                options: [.regularExpression, .caseInsensitive]
            )
        let matches = artistSplitPattern?.matches(
            in: prepared,
            range: NSRange(prepared.startIndex..., in: prepared)
        ) ?? []
        guard !matches.isEmpty else { return [collapsedArtistComponent(prepared)].filter { !$0.isEmpty } }

        var names: [String] = []
        var cursor = prepared.startIndex
        for match in matches {
            guard let range = Range(match.range, in: prepared) else { continue }
            names.append(collapsedArtistComponent(String(prepared[cursor..<range.lowerBound])))
            cursor = range.upperBound
        }
        names.append(collapsedArtistComponent(String(prepared[cursor...])))
        return names.filter { !$0.isEmpty }
    }

    private static func collapsedArtistComponent(_ value: String) -> String {
        collapsedWhitespace(value)
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(
                CharacterSet(charactersIn: "（）()[]【】")
            ))
    }

    private static func canonicalAlbumTitle(_ value: String?) -> String {
        let collapsed = collapsedWhitespace(value)
        guard !collapsed.isEmpty else { return unknownAlbum }
        return unknownAlbumAliases.contains(comparisonKey(collapsed)) ? unknownAlbum : collapsed
    }

    private static func comparisonKey(_ value: String) -> String {
        LibraryTextNormalization.comparisonKey(value)
    }
}

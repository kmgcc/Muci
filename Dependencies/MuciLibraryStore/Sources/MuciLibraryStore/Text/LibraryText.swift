import Foundation

/// Name and key rules kept from v1 `LibraryNormalization` /
/// `LibraryTextNormalization` (design §5.3: "现行规则，保留"). Used by new
/// writes and by the migration's port of v1 grouping, so both agree.
enum LibraryText {
    static let unknownArtist = "未知歌手"
    static let unknownAlbum = "未知专辑"

    enum Disambiguation {
        case none
        case albumArtist(String)
        case artistCluster(String)
        case musicBrainzRelease(String)
        case releaseYear(Int)
        case folder(String)
    }

    // MARK: Text (v1 LibraryTextNormalization)

    static func collapsedWhitespace(_ value: String?) -> String {
        (value ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
    }

    /// v1 `LibraryTextNormalization.comparisonKey`.
    static func comparisonKey(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current).lowercased()
    }

    static func normalize(_ value: String?, fallback: String) -> String {
        let collapsed = collapsedWhitespace(value)
        return comparisonKey(collapsed.isEmpty ? fallback : collapsed)
    }

    static func normalizeArtist(_ value: String?) -> String { normalize(value, fallback: unknownArtist) }

    static func displayArtist(_ value: String?) -> String {
        let collapsed = collapsedWhitespace(value)
        return collapsed.isEmpty ? unknownArtist : collapsed
    }

    private static let unknownAlbumAliases: Set<String> = [
        "", "unknown album", "untitled album", "无专辑", "未知专辑", "未知唱片集", "未标注专辑",
    ]

    static func canonicalAlbumTitle(_ value: String?) -> String {
        let collapsed = collapsedWhitespace(value)
        guard !collapsed.isEmpty else { return unknownAlbum }
        return unknownAlbumAliases.contains(comparisonKey(collapsed)) ? unknownAlbum : collapsed
    }

    static func normalizedAlbumKey(_ album: String?) -> String { comparisonKey(canonicalAlbumTitle(album)) }

    // MARK: Keys

    static func composeAlbumKey(album: String?, disambiguation: Disambiguation = .none,
                                musicBrainzReleaseID: String? = nil, releaseYear: Int? = nil) -> String {
        let base = normalizedAlbumKey(album)
        if let mbid = musicBrainzReleaseID?.trimmingCharacters(in: .whitespacesAndNewlines), !mbid.isEmpty {
            return "\(base)•mbid:\(mbid)"
        }
        switch disambiguation {
        case .none:
            if let releaseYear { return "\(base)•year:\(releaseYear)" }
            return base
        case .albumArtist(let key): return "\(base)•albumartist:\(key)"
        case .artistCluster(let key): return "\(base)•artistcluster:\(key)"
        case .musicBrainzRelease(let id): return "\(base)•mbid:\(id)"
        case .releaseYear(let year): return "\(base)•year:\(year)"
        case .folder(let hint): return "\(base)•folder:\(hint)"
        }
    }

    /// v1 `parseAlbumKey(_:).normalizedAlbumTitle`.
    static func titleKey(ofGroupKey key: String) -> String {
        for marker in ["•albumartist:", "•artistcluster:", "•mbid:"] {
            if let range = key.range(of: marker) { return String(key[..<range.lowerBound]) }
        }
        if let range = key.range(of: "•year:"), Int(String(key[range.upperBound...])) != nil {
            return String(key[..<range.lowerBound])
        }
        if let range = key.range(of: "•folder:") { return String(key[..<range.lowerBound]) }
        return key
    }

    // MARK: Artists

    static func normalizedNonUnknownArtist(_ value: String?) -> String? {
        let collapsed = collapsedWhitespace(value)
        guard !collapsed.isEmpty else { return nil }
        let normalized = normalizeArtist(collapsed)
        return normalized == normalizeArtist(nil) ? nil : normalized
    }

    static func primaryArtistClusterKey(_ value: String?) -> String? {
        let collapsed = collapsedWhitespace(value)
        guard !collapsed.isEmpty else { return nil }
        let simplified = collapsed
            .replacingOccurrences(of: "\\s*(?:\\(|（)?(?:feat\\.?|ft\\.?|featuring|with)\\b.*$", with: "",
                                  options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return normalizedNonUnknownArtist(simplified)
    }

    // MARK: Artist credits (v1 `artistComponents(_:)`)

    /// Compiled once. "&", "+" and "/" are deliberately absent: v1 never
    /// splits them without the user confirming. The word boundary comes
    /// before the optional dot: v1 put it after (`feat\.?\b`), which
    /// backtracked past the dot and split "A feat. B" into "A" and ". B".
    private static let artistSplitPattern = try! NSRegularExpression(
        pattern: #"\s*(?:[,;、，；×]|\\|\b(?:(?:feat|ft|vs)\b\.?|(?:featuring|with)\b))\s*"#,
        options: [.caseInsensitive])

    static func splitArtistDisplayNames(_ value: String) -> [String] {
        let prepared = value.replacingOccurrences(of: "[（(]\\s*(?:(?:feat|ft)\\b\\.?|(?:featuring|with)\\b)", with: "; ",
                                                  options: [.regularExpression, .caseInsensitive])
        let matches = artistSplitPattern.matches(in: prepared, range: NSRange(prepared.startIndex..., in: prepared))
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
        collapsedWhitespace(value).trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "（）()[]【】")))
    }

    /// The artists a display string credits, in order, without duplicates;
    /// an unknown or empty string credits the unknown artist.
    static func artistComponents(_ value: String?) -> [(canonicalName: String, displayName: String)] {
        let display = displayArtist(value)
        let unknownKey = normalizeArtist(nil)
        guard normalizeArtist(display) != unknownKey else { return [(unknownKey, unknownArtist)] }
        var seen: Set<String> = []
        var components: [(canonicalName: String, displayName: String)] = []
        for name in splitArtistDisplayNames(display) {
            let key = normalizeArtist(name)
            guard key != unknownKey, seen.insert(key).inserted else { continue }
            components.append((key, name))
        }
        return components.isEmpty ? [(normalizeArtist(display), display)] : components
    }
}

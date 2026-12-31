//
//  LyricsFontResolver.swift
//  myPlayer2
//
//  Shared font defaults and CSS family ordering for lyric surfaces.
//

import Foundation

public enum LyricsFontDefaults {
    /// Shipped Latin default. macOS provides the SF Pro family.
    public static let english = "SF Pro"

    /// Inter is bundled with the app so this family remains available as a
    /// fallback even when the host Mac does not have the selected family.
    static let bundledEnglish = "Inter"

    /// This is the CoreText family name used by macOS for the Simplified
    /// Chinese PingFang family.
    public static let chinese = "PingFang SC"
    public static let translation = chinese

    /// Decorative families supplied by recent Chinese macOS releases. They
    /// are intentionally not bundled; the app only bundles the open-source
    /// English fallback above.
    public static let skinChinese = "LingWai SC"
    public static let skinEnglish = "LingWai SC"
    public static let skinTranslation = "HanziPen SC"

    /// Font used by the previous defaults. Only exact matches are migrated,
    /// leaving other user-selected families alone.
    static let legacySystemDefault = "SF Pro Text"
}

enum LyricsFontResolver {
    /// Build the main lyric stack with the English family first. The bundled
    /// Inter family is a guaranteed English-capable fallback placed before the
    /// Chinese family, so a Chinese font's Latin glyphs cannot take over when a
    /// user-selected English family is missing on the current Mac.
    static func cssMainFontFamily(english: String, chinese: String) -> String {
        cssFontFamily([english, LyricsFontDefaults.bundledEnglish, chinese])
    }

    static func cssFontFamily(_ names: [String]) -> String {
        var seen = Set<String>()
        let sanitized = names.compactMap { name -> String? in
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }

            let identity = trimmed.lowercased()
            guard seen.insert(identity).inserted else { return nil }

            let escaped = trimmed.replacingOccurrences(of: "\"", with: "\\\"")
            return "\"\(escaped)\""
        }

        return (
            sanitized
            + ["-apple-system", "\"Helvetica Neue\"", "sans-serif"]
        ).joined(separator: ", ")
    }
}

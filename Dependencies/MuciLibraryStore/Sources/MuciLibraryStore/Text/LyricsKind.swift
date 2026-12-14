import Foundation
import GRDB

/// How closely lyrics follow the song.
public enum LyricsKind: String, Sendable, CaseIterable {
    case wordSynced, lineSynced, plain

    public init(format: LyricsFormat, text: String) {
        switch format {
        case .ttml: self = Self.isWordSyncedTTML(text) ? .wordSynced : .lineSynced
        case .lrc, .text: self = Self.looksLikeLRC(text) ? .lineSynced : .plain
        }
    }

    public static func looksLikeLRC(_ text: String) -> Bool {
        text.range(of: #"\[\d{1,3}:[0-5]?\d(?:[\.,]\d{1,3})?\]"#, options: .regularExpression) != nil
    }

    /// Two timed spans in one line; translations and romanisation do not count.
    public static func isWordSyncedTTML(_ text: String) -> Bool {
        guard text.range(of: "<span", options: .caseInsensitive) != nil else { return false }
        let whole = text as NSString
        for line in lineTag.matches(in: text, range: NSRange(location: 0, length: whole.length)) {
            let content = whole.substring(with: line.range(at: 1)) as NSString
            var timed = 0
            for span in spanTag.matches(in: content as String, range: NSRange(location: 0, length: content.length)) {
                let attributes = content.substring(with: span.range(at: 1)).lowercased()
                guard attributes.contains("begin=") || attributes.contains("begin ="),
                      !attributes.contains("x-translation"), !attributes.contains("x-roman") else { continue }
                timed += 1
                if timed > 1 { return true }
            }
        }
        return false
    }

    private static let lineTag = try! NSRegularExpression(pattern: #"<p\b[^>]*>(.*?)</p>"#, options: [.dotMatchesLineSeparators, .caseInsensitive])
    private static let spanTag = try! NSRegularExpression(pattern: #"<span\b([^>]*)>"#, options: [.dotMatchesLineSeparators, .caseInsensitive])
}

/// SQL functions of every library connection.
enum StoreFunctions {
    static func register(_ db: Database) {
        db.add(function: contains)
        db.add(function: lyricsKind)
    }

    /// `muci_contains(text, part)`: case-insensitive in any script (SQLite's LIKE folds ASCII only).
    private static let contains = DatabaseFunction("muci_contains", argumentCount: 2, pure: true) { values in
        guard let text = String.fromDatabaseValue(values[0]), let part = String.fromDatabaseValue(values[1]) else { return false }
        return text.range(of: part, options: .caseInsensitive) != nil
    }

    /// `muci_lyrics_kind(role, data)` of a lyrics link.
    private static let lyricsKind = DatabaseFunction("muci_lyrics_kind", argumentCount: 2, pure: true) { values in
        guard let role = String.fromDatabaseValue(values[0]), let data = Data.fromDatabaseValue(values[1]),
              let format = LyricsFormat(rawValue: String(role.dropFirst("lyrics.".count))) else { return nil }
        return LyricsKind(format: format, text: String(decoding: data, as: UTF8.self)).rawValue
    }
}

import Foundation
import GRDB
import ImageIO

typealias DBValue = (any DatabaseValueConvertible)?

/// SQL collected outside a transaction (file hashing and cloning happen
/// there) and applied inside one short write transaction.
struct Ops {
    private(set) var items: [(sql: String, arguments: StatementArguments)] = []

    mutating func add(_ sql: String, _ values: [DBValue] = []) {
        items.append((sql, StatementArguments(values)))
    }

    func apply(_ db: Database) throws {
        for item in items { try db.execute(sql: item.sql, arguments: item.arguments) }
    }
}

/// The provenance column group (design §5.5).
struct Provenance {
    var origin: String
    var selectedBy: String
    var provider = ""
    var providerItemID: String?
    var sourceURL: String?
    var confidence: Double?
    var matchKind: String?
    var recordedAt: Int64?
    var rawSource: String?

    static let columns = "origin, selected_by, provider, provider_item_id, source_url, confidence, match_kind, recorded_at, raw_source"
    static let placeholders = "?, ?, ?, ?, ?, ?, ?, ?, ?"

    var values: [DBValue] {
        [origin, selectedBy, provider, providerItemID, sourceURL, confidence, matchKind, recordedAt, rawSource]
    }

    static func user(at: Int64?, raw: String?) -> Provenance {
        Provenance(origin: "user", selectedBy: "user", recordedAt: at, rawSource: raw)
    }

    /// D7: the value v1 showed, kept until the user releases it. `raw` names
    /// the v1 source when known, else why it cannot be told.
    static func legacy(provider: String?, raw: String, at: Int64? = nil) -> Provenance {
        Provenance(origin: "legacy", selectedBy: "auto", provider: provider ?? "", recordedAt: at, rawSource: raw)
    }

    static func unknown(_ selectedBy: String = "auto", raw: String) -> Provenance {
        Provenance(origin: "unknown", selectedBy: selectedBy, rawSource: raw)
    }
}

public struct MigrationReport: Codable, Sendable {
    public struct FileStats: Codable, Sendable {
        public var artworkCloned = 0, artworkCopied = 0, artworkDeduped = 0
        public var motionCloned = 0, motionCopied = 0, motionDeduped = 0
        public var mediaCloned = 0, mediaCopied = 0, mediaAlreadyPlaced = 0
        public var mediaCopiedBytes: Int64 = 0
        public var missing = 0
    }

    public struct Anomaly: Codable, Sendable {
        public var count = 0
        public var examples: [String] = []
    }

    public var legacyRoot = ""
    public var targetRoot = ""
    public var totalSeconds = 0.0
    public var stageSeconds: [String: Double] = [:]
    public var counts: [String: Int] = [:]
    public var files = FileStats()
    /// 旧库已有异常 (design §14.4): reported with how they were handled.
    public var anomalies: [String: Anomaly] = [:]
    public var notMigrated: [String] = []
    /// 迁移引入的差异: any entry fails the migration (design §14.5).
    public var failures: [String] = []
    /// Tracks rebuilt by old ID after the old library changed (§14.4).
    public var reprocessedTracks = 0
    /// Unchanged tracks moved to another album by a resume (D9 grouping).
    public var regroupedTracks = 0
    /// Why an earlier attempt was discarded (structural change, > 20 %).
    public var restartedBecause: String?
    public var checks: [String: String] = [:]
    /// table → "origin/selected_by" → rows.
    public var provenance: [String: [String: Int]] = [:]
    public var unknownReasons: [String: Int] = [:]
    /// D10: what was left behind on purpose, by category (cache, finished
    /// job logs, stale analysis), with counts.
    public var dropped: [String: Int] = [:]
    /// D10: user files that could not be migrated or that nothing references.
    public var unmigratedUserFiles: [String] = []
    public var peakFootprintMB = 0.0
    /// Footprint at the end of each stage.
    public var stageFootprintMB: [String: Double] = [:]
    /// Footprint after each committed track batch (flat = no per-track growth).
    public var trackBatchFootprintMB: [Double] = []

    mutating func anomaly(_ kind: String, _ example: String) {
        var entry = anomalies[kind] ?? Anomaly()
        entry.count += 1
        if entry.examples.count < 5 { entry.examples.append(example) }
        anomalies[kind] = entry
    }
}

enum LegacyText {
    /// v1 `LibraryTextNormalization.comparisonKey`.
    static func comparisonKey(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current).lowercased()
    }

    static func collapsed(_ value: String?) -> String {
        (value ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Simplified v1 album key (title part only). Phase 3 reuses
    /// `LibraryNormalization` itself; the prototype reports misses.
    static func albumKey(_ album: String?) -> String? {
        let text = collapsed(album)
        return text.isEmpty ? nil : comparisonKey(text)
    }

    static func sortKey(_ value: String?) -> String { comparisonKey(collapsed(value)) }
}

enum ImageProbe {
    /// Pixel size from the image header only (no decode).
    static func size(of url: URL) -> (Int, Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return (width, height)
    }

    static func mime(ext: String) -> String? {
        switch ext.lowercased() {
        case "jpg", "jpeg": "image/jpeg"
        case "png": "image/png"
        case "heic": "image/heic"
        case "webp": "image/webp"
        default: nil
        }
    }
}

extension LJ {
    /// A v1 scalar or structure as a `metadata_value.value`.
    var databaseValue: DBValue {
        if let bool { return bool }
        if let number = value as? NSNumber {
            return CFNumberIsFloatType(number) ? number.doubleValue : number.int64Value
        }
        if let string { return string }
        return jsonText
    }
}

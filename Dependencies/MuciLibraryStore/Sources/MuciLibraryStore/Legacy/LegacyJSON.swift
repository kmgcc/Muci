import Foundation

/// Tolerant view over v1 JSON (design §14.4: 缺字段按默认值, 损坏记入报告).
/// v1 sidecars went through many schema versions; reading through optional
/// accessors keeps one reader for all of them.
struct LJ {
    let value: Any?

    init(_ value: Any?) { self.value = value is NSNull ? nil : value }

    static func load(_ url: URL) throws -> LJ {
        LJ(try JSONSerialization.jsonObject(with: Data(contentsOf: url), options: [.fragmentsAllowed]))
    }

    subscript(_ key: String) -> LJ { LJ((value as? [String: Any])?[key]) }

    var exists: Bool { value != nil }
    var string: String? { value as? String }
    var nonEmpty: String? {
        guard let string, !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return string
    }
    var int: Int? {
        if let number = value as? NSNumber { return number.intValue }
        return string.flatMap { Int($0) }
    }
    var double: Double? { (value as? NSNumber)?.doubleValue }
    var bool: Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }
    var array: [LJ] { (value as? [Any])?.map(LJ.init) ?? [] }
    var strings: [String] { array.compactMap(\.string) }
    var keys: [String] { (value as? [String: Any]).map { Array($0.keys) } ?? [] }
    var base64: Data? { string.flatMap { Data(base64Encoded: $0) } }

    /// Re-encoded JSON text of this value (sorted keys, so equal content
    /// compares equal).
    var jsonText: String? {
        guard let value, JSONSerialization.isValidJSONObject(value) || value is String || value is NSNumber else { return nil }
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// v1 dates: ISO 8601 strings (with or without fractional seconds).
    /// Returns milliseconds since 1970, the v2 time unit.
    var isoMs: Int64? {
        guard let string else { return nil }
        if let date = try? Date(string, strategy: .iso8601) { return date.ms }
        if let date = try? Date(string, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) { return date.ms }
        return nil
    }
}

extension Date {
    var ms: Int64 { Int64((timeIntervalSince1970 * 1000).rounded()) }
}

/// v1 `FileIdentity`: volume UUID plus an archived 16-byte resource
/// identifier whose first 8 bytes (little endian) are the file ID.
struct LegacyFileIdentity {
    var volumeUUID: String?
    var fileID: Int64?

    init(_ json: LJ) {
        volumeUUID = json["volumeUUID"].string
        if let data = json["resourceIdentifierArchive"].base64, data.count >= 8 {
            fileID = data.prefix(8).enumerated().reduce(Int64(0)) { $0 | Int64($1.element) << (8 * Int64($1.offset)) }
        }
    }
}

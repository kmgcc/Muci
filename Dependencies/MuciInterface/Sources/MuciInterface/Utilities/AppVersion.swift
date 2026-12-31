//
//  AppVersion.swift
//  myPlayer2
//
//  kmgccc_player - App build helpers
//

import Foundation

/// Monotonic app build number (`CFBundleVersion`).
///
/// Use this for internal release gates: update checks, What's New seen state,
/// Feature Tip introduction gates, and one-time migrations.
public struct AppBuild: Comparable, Codable, Hashable {
    public static let legacyBaseline = AppBuild(0)

    public let rawValue: Int

    public init(_ rawValue: Int) {
        self.rawValue = rawValue
    }

    public init?(from string: String) {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int(trimmed) else { return nil }
        self.rawValue = value
    }

    public static var current: AppBuild {
        let buildString = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        return buildString.flatMap { AppBuild(from: $0) } ?? .legacyBaseline
    }

    var stringValue: String {
        String(rawValue)
    }

    public static func < (lhs: AppBuild, rhs: AppBuild) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

extension AppBuild: CustomStringConvertible {
    public var description: String {
        stringValue
    }
}

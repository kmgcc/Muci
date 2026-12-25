//
//  BundledChangelog.swift
//  kmgccc_player
//
//  The changelog that ships inside the App.
//

import Foundation

enum BundledChangelog {
    /// The full notes of one release; nil while the changelog has none.
    static func notice(for version: String, bundle: Bundle = .main) -> UpdateReleaseNotesNotice? {
        guard let url = bundle.url(forResource: "CHANGELOG", withExtension: "md"),
              let changelog = try? String(contentsOf: url, encoding: .utf8),
              let markdown = section(of: version, in: changelog) else { return nil }
        return UpdateReleaseNotesNotice(version: version, build: "changelog-\(version)", markdown: markdown)
    }

    /// Everything under `## [v<version>]`, up to the next release.
    static func section(of version: String, in changelog: String) -> String? {
        let lines = changelog.components(separatedBy: .newlines)
        guard let title = lines.firstIndex(where: { $0.hasPrefix("## [v\(version)]") }) else { return nil }
        let body = lines[(title + 1)...].prefix { !$0.hasPrefix("## [") }
        let markdown = body.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return markdown.isEmpty ? nil : markdown
    }
}

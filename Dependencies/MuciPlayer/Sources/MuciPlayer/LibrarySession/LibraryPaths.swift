//
//  LibraryPaths.swift
//  kmgccc_player
//
//  Names and paths rooted in one folder: a library, or the caches made for it.
//

import Foundation

public nonisolated struct LibraryPaths: Sendable, Equatable {
    static let rootDirectoryName = "Muci Library"
    static let legacyRootDirectoryName = "kmgccc_player Library"

    /// Naming applies only when creating a library. Existing roots keep their
    /// captured path, independently of their manifest's display name.
    static func newLibraryDirectoryName(for displayName: String) -> String {
        let separators = CharacterSet(charactersIn: "/\\:").union(.controlCharacters)
        let sanitizedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: separators)
            .joined(separator: "-")
        // Leave room for the fixed prefix and collision suffix, including for
        // names whose characters occupy multiple UTF-8 bytes.
        var nameComponent = ""
        for character in sanitizedName {
            guard nameComponent.utf8.count + String(character).utf8.count <= 180 else { break }
            nameComponent.append(character)
        }
        return "\(rootDirectoryName) - \(nameComponent)"
    }

    let rootURL: URL

    init(rootURL: URL) {
        self.rootURL = rootURL.standardizedFileURL
    }

    /// Records and media found for songs that play from outside the library.
    public var musicEnrichmentRootURL: URL { rootURL.appendingPathComponent("Enrichment", isDirectory: true) }
    var cacheRootURL: URL { rootURL.appendingPathComponent("Cache", isDirectory: true) }

    func libraryURL(from relativePath: String) -> URL? {
        guard !relativePath.isEmpty, !relativePath.hasPrefix("/") else { return nil }
        let candidate = rootURL.appendingPathComponent(relativePath).standardizedFileURL
        return contains(candidate) ? candidate : nil
    }

    func contains(_ candidateURL: URL) -> Bool {
        let rootPath = rootURL.standardizedFileURL.path
        let candidatePath = candidateURL.standardizedFileURL.path
        return candidatePath == rootPath || candidatePath.hasPrefix(rootPath + "/")
    }
}

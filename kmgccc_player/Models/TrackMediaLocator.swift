//
//  TrackMediaLocator.swift
//  myPlayer2
//
//  Where a song's file is: inside the library, or in a folder the listener added.
//

import Foundation

nonisolated enum LocalTrackStorageKind: Sendable {
    case managed
    case referenced
}

nonisolated enum TrackMediaLocator: Sendable, Equatable {
    case managed(libraryRelativePath: String)
    case referenced(ReferencedFileLocator)

    var storageKind: LocalTrackStorageKind {
        switch self {
        case .managed: return .managed
        case .referenced: return .referenced
        }
    }

    var managedLibraryRelativePath: String? {
        guard case let .managed(path) = self else { return nil }
        return path
    }

    var referencedFile: ReferencedFileLocator? {
        guard case let .referenced(locator) = self else { return nil }
        return locator
    }

    static func isSafeRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.hasPrefix("~") else { return false }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        return !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." })
    }
}

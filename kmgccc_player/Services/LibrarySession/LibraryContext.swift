//
//  LibraryContext.swift
//  kmgccc_player
//
//  Immutable identity captured by every library-scoped operation.
//

import Foundation

/// v1 sidecar library, or a v2 database library (design §16.1).
nonisolated enum LibraryFormat: String, Sendable, Equatable {
    case legacy, v2
}

nonisolated struct LibraryContext: Sendable, Equatable {
    let id: UUID
    let mode: MusicLibraryMode
    let rootURL: URL
    let rootBookmarkData: Data
    let generation: UInt64
    let paths: LibraryPaths
    let format: LibraryFormat

    init(
        id: UUID,
        mode: MusicLibraryMode,
        rootURL: URL,
        rootBookmarkData: Data,
        generation: UInt64,
        format: LibraryFormat = .legacy
    ) {
        let paths = LibraryPaths(rootURL: rootURL)
        self.id = id
        self.mode = mode
        self.rootURL = paths.rootURL
        self.rootBookmarkData = rootBookmarkData
        self.generation = generation
        self.paths = paths
        self.format = format
    }

    init(
        manifest: MusicLibraryManifest,
        rootURL: URL,
        rootBookmarkData: Data,
        generation: UInt64
    ) {
        self.init(
            id: manifest.libraryID,
            mode: manifest.mode,
            rootURL: rootURL,
            rootBookmarkData: rootBookmarkData,
            generation: generation
        )
    }

    func isCurrent(generation candidate: UInt64) -> Bool {
        generation == candidate
    }
}

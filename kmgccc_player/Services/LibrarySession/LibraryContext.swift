//
//  LibraryContext.swift
//  kmgccc_player
//
//  Immutable identity captured by every library-scoped operation.
//

import Foundation

nonisolated struct LibraryContext: Sendable, Equatable {
    let id: UUID
    let mode: MusicLibraryMode
    let rootURL: URL
    /// Grows with every library opened in this process.
    let generation: UInt64

    init(id: UUID, mode: MusicLibraryMode, rootURL: URL, generation: UInt64) {
        self.id = id
        self.mode = mode
        self.rootURL = rootURL.standardizedFileURL
        self.generation = generation
    }
}

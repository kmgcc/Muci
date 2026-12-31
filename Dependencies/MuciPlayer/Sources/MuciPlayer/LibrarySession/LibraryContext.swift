//
//  LibraryContext.swift
//  kmgccc_player
//
//  Immutable identity captured by every library-scoped operation.
//

import Foundation

public nonisolated struct LibraryContext: Sendable, Equatable {
    public let id: UUID
    public let rootURL: URL
    /// Grows with every library opened in this process.
    let generation: UInt64

    init(id: UUID, rootURL: URL, generation: UInt64) {
        self.id = id
        self.rootURL = rootURL.standardizedFileURL
        self.generation = generation
    }
}

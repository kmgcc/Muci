//
//  LibraryMode.swift
//  kmgccc_player
//
//  How a library keeps its music, and what it does with the listener's files.
//

import Foundation

public nonisolated enum MusicLibraryMode: String, Codable, Sendable, CaseIterable {
    case managed
    case referenced
    /// No local song yet; asked for when the first one comes.
    case undecided

    public static let choices: [MusicLibraryMode] = [.referenced, .managed]
}

public nonisolated enum ReferencedTrackDeletePolicy: String, Codable, Sendable, CaseIterable {
    case onlyLibrary
    case recycleSource
}

public nonisolated enum ReferencedSourceMode: String, Codable, Sendable {
    case directory
    /// A single audio file added as its own source (not a folder).
    case file
}

public nonisolated enum ReferencedSourceStatus: String, Codable, Sendable {
    case available
    case stale
    case permissionDenied
    case offline
}

public nonisolated enum ReferencedSourceMonitorPolicy: String, Codable, Sendable, CaseIterable {
    case inherit
    case on
    case off
}

/// What importing into a library that plays songs in place does with the
/// chosen files.
public nonisolated enum ImportFilePlacement: String, Codable, Sendable, CaseIterable {
    case inPlace
    /// Into the listener's music folder; the originals stay.
    case copy
    case move
}

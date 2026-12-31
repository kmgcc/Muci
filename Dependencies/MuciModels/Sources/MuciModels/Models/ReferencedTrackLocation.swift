//
//  ReferencedTrackLocation.swift
//  kmgccc_player
//
//  Where a song's copies outside the library are.
//

import Foundation
import MuciAudio
import MuciFoundation

/// Original movie associated with an extracted, playable audio location.
public nonisolated struct ReferencedVideoSource: Codable, Equatable, Hashable, Sendable {
    public var path: String
    public var fingerprint: ReferencedFileFingerprint
    public var bookmarkData: Data? = nil

    public init(path: String, fingerprint: ReferencedFileFingerprint, bookmarkData: Data? = nil) {
        self.path = path
        self.fingerprint = fingerprint
        self.bookmarkData = bookmarkData
    }
}

/// A file as one source folder names it.
public nonisolated struct ReferencedSourceMembership: Sendable, Hashable {
    public var sourceID: UUID
    public var relativePath: String

    public init(sourceID: UUID, relativePath: String) {
        self.sourceID = sourceID
        self.relativePath = relativePath
    }
}

/// One copy of a song's file. The player tries a song's copies in order.
public nonisolated struct ReferencedTrackLocation: Sendable, Hashable, Identifiable {
    public let id: UUID
    public var fileBookmarkData: Data
    public var sourceMemberships: [ReferencedSourceMembership] = []
    public var lastKnownPath = ""
    public var videoSource: ReferencedVideoSource?
    /// `TrackAvailability` raw value of this copy alone.
    public var availabilityRaw: String?

    public init(
        id: UUID,
        fileBookmarkData: Data,
        sourceMemberships: [ReferencedSourceMembership] = [],
        lastKnownPath: String = "",
        videoSource: ReferencedVideoSource? = nil,
        availabilityRaw: String? = nil
    ) {
        self.id = id
        self.fileBookmarkData = fileBookmarkData
        self.sourceMemberships = sourceMemberships
        self.lastKnownPath = lastKnownPath
        self.videoSource = videoSource
        self.availabilityRaw = availabilityRaw
    }
}

/// A song's file outside the library: the preferred copy, then the others.
public nonisolated struct ReferencedFileLocator: Sendable, Equatable {
    public var fileBookmarkData: Data
    public var sourceMemberships: [ReferencedSourceMembership] = []
    public var primarySourceID: UUID?
    public var lastKnownPath = ""
    public var videoSource: ReferencedVideoSource?
    public var alternateLocations: [ReferencedTrackLocation] = []
    public var primaryLocationID = UUID()
    public var primaryAudioProperties: TrackAudioProperties?
    public var primaryAvailabilityRaw: String?

    public init(
        fileBookmarkData: Data,
        sourceMemberships: [ReferencedSourceMembership] = [],
        primarySourceID: UUID? = nil,
        lastKnownPath: String = "",
        videoSource: ReferencedVideoSource? = nil,
        alternateLocations: [ReferencedTrackLocation] = [],
        primaryLocationID: UUID = UUID(),
        primaryAudioProperties: TrackAudioProperties? = nil,
        primaryAvailabilityRaw: String? = nil
    ) {
        self.fileBookmarkData = fileBookmarkData
        self.sourceMemberships = sourceMemberships
        self.primarySourceID = primarySourceID
        self.lastKnownPath = lastKnownPath
        self.videoSource = videoSource
        self.alternateLocations = alternateLocations
        self.primaryLocationID = primaryLocationID
        self.primaryAudioProperties = primaryAudioProperties
        self.primaryAvailabilityRaw = primaryAvailabilityRaw
    }

    public var locations: [ReferencedTrackLocation] {
        [ReferencedTrackLocation(
            id: primaryLocationID, fileBookmarkData: fileBookmarkData, sourceMemberships: sourceMemberships,
            lastKnownPath: lastKnownPath, videoSource: videoSource, availabilityRaw: primaryAvailabilityRaw)]
            + alternateLocations
    }
}

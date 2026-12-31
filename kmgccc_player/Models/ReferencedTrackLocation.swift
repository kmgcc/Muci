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
nonisolated struct ReferencedVideoSource: Codable, Equatable, Hashable, Sendable {
    var path: String
    var fingerprint: ReferencedFileFingerprint
    var bookmarkData: Data? = nil
}

/// A file as one source folder names it.
nonisolated struct ReferencedSourceMembership: Sendable, Hashable {
    var sourceID: UUID
    var relativePath: String
}

/// One copy of a song's file. The player tries a song's copies in order.
nonisolated struct ReferencedTrackLocation: Sendable, Hashable, Identifiable {
    let id: UUID
    var fileBookmarkData: Data
    var sourceMemberships: [ReferencedSourceMembership] = []
    var lastKnownPath = ""
    var videoSource: ReferencedVideoSource?
    /// `TrackAvailability` raw value of this copy alone.
    var availabilityRaw: String?
}

/// A song's file outside the library: the preferred copy, then the others.
nonisolated struct ReferencedFileLocator: Sendable, Equatable {
    var fileBookmarkData: Data
    var sourceMemberships: [ReferencedSourceMembership] = []
    var primarySourceID: UUID?
    var lastKnownPath = ""
    var videoSource: ReferencedVideoSource?
    var alternateLocations: [ReferencedTrackLocation] = []
    var primaryLocationID = UUID()
    var primaryAudioProperties: TrackAudioProperties?
    var primaryAvailabilityRaw: String?

    var locations: [ReferencedTrackLocation] {
        [ReferencedTrackLocation(
            id: primaryLocationID, fileBookmarkData: fileBookmarkData, sourceMemberships: sourceMemberships,
            lastKnownPath: lastKnownPath, videoSource: videoSource, availabilityRaw: primaryAvailabilityRaw)]
            + alternateLocations
    }
}

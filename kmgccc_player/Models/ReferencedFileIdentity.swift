//
//  ReferencedFileIdentity.swift
//  myPlayer2
//
//  Identity of files outside the library, and where a song's copies are.
//

import Foundation

/// Original movie associated with an extracted, playable audio location.
nonisolated struct ReferencedVideoSource: Codable, Equatable, Hashable, Sendable {
    var path: String
    var fingerprint: ReferencedFileFingerprint
    var bookmarkData: Data? = nil
}

nonisolated struct ReferencedFileIdentity: Codable, Sendable, Hashable {
    var volumeUUID: String?
    var resourceIdentifierArchive: Data?

    enum CodingKeys: String, CodingKey {
        case volumeUUID
        case resourceIdentifierArchive
    }

    init(volumeUUID: String? = nil, resourceIdentifierArchive: Data? = nil) {
        self.volumeUUID = volumeUUID
        self.resourceIdentifierArchive = resourceIdentifierArchive
    }
}

nonisolated struct ReferencedFileFingerprint: Codable, Sendable, Equatable, Hashable {
    var identity: ReferencedFileIdentity?
    var fileSize: Int64
    var modifiedAt: TimeInterval

    enum CodingKeys: String, CodingKey {
        case identity
        case fileSize
        case modifiedAt
    }

    init(identity: ReferencedFileIdentity? = nil, fileSize: Int64, modifiedAt: TimeInterval) {
        self.identity = identity
        self.fileSize = fileSize
        self.modifiedAt = modifiedAt
    }
}

nonisolated extension ReferencedFileFingerprint {
    /// The same file, untouched since: identity where both have a usable
    /// one, size and modification time. A file changed in place never counts,
    /// so a converted copy is not reused for it.
    ///
    /// The time gets a microsecond of slack: epoch conversions in resource
    /// values, file attributes and JSON can land one ULP apart for the same
    /// file, and a real edit moves it by milliseconds or more.
    func isUnchanged(from other: Self) -> Bool {
        stableIdentity == other.stableIdentity && fileSize == other.fileSize && abs(modifiedAt - other.modifiedAt) <= 1e-6
    }

    /// The same file on disk, edited since or not. Without a usable identity
    /// on both sides, size and time decide.
    func isSameFile(as other: Self) -> Bool {
        if stableIdentity != nil || other.stableIdentity != nil { return stableIdentity == other.stableIdentity }
        return fileSize == other.fileSize && (modifiedAt * 1_000_000).rounded() == (other.modifiedAt * 1_000_000).rounded()
    }

    private var stableIdentity: ReferencedFileIdentity? {
        guard let identity, identity.volumeUUID?.isEmpty == false, identity.resourceIdentifierArchive?.isEmpty == false else { return nil }
        return identity
    }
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

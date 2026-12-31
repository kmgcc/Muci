//
//  ReferencedFileFingerprint.swift
//  kmgccc_player
//
//  Identity of files outside the library.
//

import Foundation

public nonisolated struct ReferencedFileIdentity: Codable, Sendable, Hashable {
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

public nonisolated struct ReferencedFileFingerprint: Codable, Sendable, Equatable, Hashable {
    public var identity: ReferencedFileIdentity?
    public var fileSize: Int64
    public var modifiedAt: TimeInterval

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
    public func isUnchanged(from other: Self) -> Bool {
        stableIdentity == other.stableIdentity && fileSize == other.fileSize && abs(modifiedAt - other.modifiedAt) <= 1e-6
    }

    /// The same file on disk, edited since or not. Without a usable identity
    /// on both sides, size and time decide.
    public func isSameFile(as other: Self) -> Bool {
        if stableIdentity != nil || other.stableIdentity != nil { return stableIdentity == other.stableIdentity }
        return fileSize == other.fileSize && (modifiedAt * 1_000_000).rounded() == (other.modifiedAt * 1_000_000).rounded()
    }

    private var stableIdentity: ReferencedFileIdentity? {
        guard let identity, identity.volumeUUID?.isEmpty == false, identity.resourceIdentifierArchive?.isEmpty == false else { return nil }
        return identity
    }
}

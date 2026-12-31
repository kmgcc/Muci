import Foundation
import MuciModels

/// What every song of an album shows unless it has its own choice.
public nonisolated struct AlbumMotionState: Sendable, Equatable {
    var key: String
    public var assets: [StoredMotionArtwork]
    public var isUserSelected: Bool
}

/// Where catalog records and downloaded motion artwork are kept. Songs of a
/// library use its database (`LibraryMusicEnrichmentStore`); songs playing in
/// other apps use files in the cache (`MusicEnrichmentStore`).
public nonisolated protocol MusicEnrichmentStoring: Actor {
    func load(key: String) async throws -> MusicEnrichmentRecord?
    func save(_ record: MusicEnrichmentRecord) async throws
    /// Read, change and write as one step: a download that took a while
    /// cannot overwrite a choice made in the meantime.
    func updateRecord(key: String, fallbackQuery: MusicEnrichmentQuery, alignQuery: Bool,
                      mutation: @Sendable (inout MusicEnrichmentRecord) throws -> Void) async throws -> MusicEnrichmentRecord
    func listRecords(offset: Int, limit: Int) async throws -> (records: [MusicEnrichmentRecord], nextOffset: Int?)

    func importMotion(from temporaryURL: URL, descriptor: MotionArtworkDescriptor, startTime: Double, duration: Double,
                      queryKey: String?, fileExtension: String, albumIdentity: String?) async throws -> StoredMotionArtwork?
    /// The record with the motion artwork its song shows now.
    func resolveMotion(in record: MusicEnrichmentRecord) async throws -> MusicEnrichmentRecord
    func albumMotionUpdatedAt(for record: MusicEnrichmentRecord) async throws -> Date?
    func albumMotion(for record: MusicEnrichmentRecord, kind: String) async throws -> StoredMotionArtwork?
    func albumMotionState(for record: MusicEnrichmentRecord) async throws -> AlbumMotionState?
    @discardableResult
    func setAlbumMotion(_ assets: [StoredMotionArtwork], userSelected: Bool, for record: MusicEnrichmentRecord) async throws -> String?
    func saveAlbumMotion(_ asset: StoredMotionArtwork, for record: MusicEnrichmentRecord) async throws

    func importArtwork(_ data: Data, key: String) async throws
    func removeArtwork(key: String) async throws
    func snapshot(_ record: MusicEnrichmentRecord) async -> MusicEnrichmentSnapshot
    func close() async
}

extension MusicEnrichmentStoring {
    public func importMotion(from temporaryURL: URL, descriptor: MotionArtworkDescriptor, startTime: Double, duration: Double,
                      queryKey: String? = nil, fileExtension: String = "mp4", albumIdentity: String? = nil) async throws -> StoredMotionArtwork? {
        try await importMotion(from: temporaryURL, descriptor: descriptor, startTime: startTime, duration: duration,
                               queryKey: queryKey, fileExtension: fileExtension, albumIdentity: albumIdentity)
    }

    public func updateRecord(key: String, fallbackQuery: MusicEnrichmentQuery, alignQuery: Bool = false,
                      mutation: @Sendable (inout MusicEnrichmentRecord) throws -> Void) async throws -> MusicEnrichmentRecord {
        try await updateRecord(key: key, fallbackQuery: fallbackQuery, alignQuery: alignQuery, mutation: mutation)
    }
}

//
//  StoreEntityEditor.swift
//  kmgccc_player
//
//  The artist and album editors' data (design §5.3): drafts read from the
//  library database, saves written as one `applyArtistEdit` /
//  `applyAlbumEdit` (rename or merge, then values), and the album's
//  catalog track order.
//

import Foundation
import MuciLibraryStore
import MuciMetadata
import MuciModels

public nonisolated struct ArtistEditDraft: Equatable, Sendable {
    public var name = ""
    public var description = ""
    public var genreTagsText = ""
    public var region = ""
    public var foreignName = ""
    public var qqMusicSingerMid = ""
    public var metadataSource = ""
    public var metadataFetchedAt: Date?
    public var metadataConfidence: Double?
    public var artworkData: Data?

    public init(
        name: String = "",
        description: String = "",
        genreTagsText: String = "",
        region: String = "",
        foreignName: String = "",
        qqMusicSingerMid: String = "",
        metadataSource: String = "",
        metadataFetchedAt: Date? = nil,
        metadataConfidence: Double? = nil,
        artworkData: Data? = nil
    ) {
        self.name = name
        self.description = description
        self.genreTagsText = genreTagsText
        self.region = region
        self.foreignName = foreignName
        self.qqMusicSingerMid = qqMusicSingerMid
        self.metadataSource = metadataSource
        self.metadataFetchedAt = metadataFetchedAt
        self.metadataConfidence = metadataConfidence
        self.artworkData = artworkData
    }
}

public nonisolated struct AlbumEditDraft: Equatable, Sendable {
    public var title = ""
    public var description = ""
    public var releaseYearText = ""
    public var releaseDateText = ""
    public var albumType = ""
    public var genreTagsText = ""
    public var language = ""
    public var labelOrCompany = ""
    public var qqMusicAlbumMid = ""
    public var metadataSource = ""
    public var metadataFetchedAt: Date?
    public var metadataConfidence: Double?
    public var artworkData: Data?
    public var loudnessUnified = false

    public init(
        title: String = "",
        description: String = "",
        releaseYearText: String = "",
        releaseDateText: String = "",
        albumType: String = "",
        genreTagsText: String = "",
        language: String = "",
        labelOrCompany: String = "",
        qqMusicAlbumMid: String = "",
        metadataSource: String = "",
        metadataFetchedAt: Date? = nil,
        metadataConfidence: Double? = nil,
        artworkData: Data? = nil,
        loudnessUnified: Bool = false
    ) {
        self.title = title
        self.description = description
        self.releaseYearText = releaseYearText
        self.releaseDateText = releaseDateText
        self.albumType = albumType
        self.genreTagsText = genreTagsText
        self.language = language
        self.labelOrCompany = labelOrCompany
        self.qqMusicAlbumMid = qqMusicAlbumMid
        self.metadataSource = metadataSource
        self.metadataFetchedAt = metadataFetchedAt
        self.metadataConfidence = metadataConfidence
        self.artworkData = artworkData
        self.loudnessUnified = loudnessUnified
    }
}

public nonisolated struct ArtistEditOriginal: Sendable {
    public let id: String
    public var draft: ArtistEditDraft
}

public nonisolated struct AlbumEditOriginal: Sendable {
    public let id: String
    public var draft: AlbumEditDraft
    public let artist: String
    let trackIDs: [UUID]
    /// Shown, not saved, while the album has no artwork of its own.
    public let fallbackArtworkURL: URL?
    /// The stored switch; nil follows `automaticallyUnified`.
    let storedLoudnessUnified: Bool?
    let loudnessMembers: [LoudnessAlbumMember]
}

@MainActor
public final class StoreEntityEditor {
    private weak var session: StoreLibrarySession?
    private let resolver = AlbumCatalogOrderResolver()

    public init(session: StoreLibrarySession) {
        self.session = session
    }

    // MARK: Artists

    public func loadArtist(_ id: String) async throws -> ArtistEditOriginal? {
        guard let session else { throw StoreLibrarySessionError.closed }
        return try await session.read { store -> ArtistEditOriginal? in
            guard let fields = try store.artistEditFields(id) else { return nil }
            return ArtistEditOriginal(id: id, draft: ArtistEditDraft(
                name: fields.name, description: fields.description, genreTagsText: fields.genreTags.joined(separator: ", "),
                region: fields.region, foreignName: fields.foreignName, qqMusicSingerMid: fields.qqMusicSingerMid ?? "",
                metadataSource: fields.metadataSource ?? "",
                metadataFetchedAt: fields.metadataFetchedAt.flatMap { TrackEditValues.date($0) },
                metadataConfidence: fields.metadataConfidence,
                artworkData: fields.artwork.flatMap { try? Data(contentsOf: $0.url) }))
        }
    }

    /// Writes the draft; a new name another artist has merges into it.
    /// Returns the artist's ID afterwards.
    public func saveArtist(_ draft: ArtistEditDraft, over original: ArtistEditOriginal) async throws -> String {
        guard let session else { throw StoreLibrarySessionError.closed }
        let old = original.draft
        var edit = EntityEdit()
        Self.put(&edit, .description, .text(draft.description), old: .text(old.description))
        Self.put(&edit, .genreTags, .textList(TrackEditValues.genreTags(draft.genreTagsText)),
                 old: .textList(TrackEditValues.genreTags(old.genreTagsText)))
        Self.put(&edit, "region", .text(TrackEditValues.trimmed(draft.region)), old: .text(old.region))
        Self.put(&edit, "foreignName", .text(TrackEditValues.trimmed(draft.foreignName)), old: .text(old.foreignName))
        Self.putRecord(&edit, source: draft.metadataSource, fetchedAt: draft.metadataFetchedAt, confidence: draft.metadataConfidence,
                       old: (old.metadataSource, old.metadataFetchedAt, old.metadataConfidence))
        Self.putExternalID(&edit, draft.qqMusicSingerMid, old: old.qqMusicSingerMid)
        if draft.artworkData != old.artworkData {
            edit.artwork = try await storeArtwork(draft.artworkData, in: session)
        }
        let name = TrackEditValues.trimmed(draft.name)
        let rename = name.isEmpty || name == old.name ? nil : name
        guard rename != nil || !edit.isEmpty else { return original.id }
        let id = original.id
        let finalEdit = edit
        let outcome = try await session.write { try await $0.applyArtistEdit(id, name: rename, finalEdit) }
        if outcome.merged { session.browse?.replace(.artist(id), with: .artist(outcome.id)) }
        for album in outcome.mergedAlbums {
            session.browse?.replace(.album(album.from), with: .album(album.to))
        }
        return outcome.id
    }

    // MARK: Albums

    public func loadAlbum(_ id: String) async throws -> AlbumEditOriginal? {
        guard let session else { throw StoreLibrarySessionError.closed }
        return try await session.read { store -> AlbumEditOriginal? in
            guard let fields = try store.albumEditFields(id) else { return nil }
            let loudness = StoreLoudnessPlanner.decode(try store.loudnessInputs(fields.trackIDs).value)
            let members = fields.trackIDs.compactMap { UUID(uuidString: $0).flatMap { loudness.members[$0] } }
            var draft = AlbumEditDraft(
                title: fields.title, description: fields.description,
                releaseYearText: fields.releaseYear.map(String.init) ?? "", releaseDateText: fields.releaseDate ?? "",
                albumType: fields.albumType, genreTagsText: fields.genreTags.joined(separator: ", "),
                language: fields.language, labelOrCompany: fields.labelOrCompany, qqMusicAlbumMid: fields.qqMusicAlbumMid ?? "",
                metadataSource: fields.metadataSource ?? "",
                metadataFetchedAt: fields.metadataFetchedAt.flatMap { TrackEditValues.date($0) },
                metadataConfidence: fields.metadataConfidence,
                artworkData: fields.artwork.flatMap { try? Data(contentsOf: $0.url) })
            draft.loudnessUnified = fields.loudnessUnified
                ?? (LoudnessAlbumPolicy.automaticExclusion(albumType: fields.albumType, members: members) == nil)
            return AlbumEditOriginal(id: id, draft: draft, artist: fields.artist,
                                     trackIDs: fields.trackIDs.compactMap(UUID.init(uuidString:)),
                                     fallbackArtworkURL: fields.fallbackArtwork?.url,
                                     storedLoudnessUnified: fields.loudnessUnified, loudnessMembers: members)
        }
    }

    /// The automatic "专辑内响度统一" judgement for the draft's album type.
    static func automaticallyUnified(_ draft: AlbumEditDraft, _ original: AlbumEditOriginal) -> Bool {
        LoudnessAlbumPolicy.automaticExclusion(albumType: TrackEditValues.trimmed(draft.albumType),
                                               members: original.loudnessMembers) == nil
    }

    public static func hasChanges(_ draft: AlbumEditDraft, from original: AlbumEditOriginal) -> Bool {
        var compared = draft
        compared.title = TrackEditValues.trimmed(draft.title).isEmpty ? original.draft.title : TrackEditValues.trimmed(draft.title)
        return compared != original.draft
    }

    public static func hasChanges(_ draft: ArtistEditDraft, from original: ArtistEditOriginal) -> Bool {
        var compared = draft
        compared.name = TrackEditValues.trimmed(draft.name).isEmpty ? original.draft.name : TrackEditValues.trimmed(draft.name)
        return compared != original.draft
    }

    /// Writes the draft; a new title another album of the same artist has
    /// merges into it. Returns the album's ID afterwards.
    public func saveAlbum(_ draft: AlbumEditDraft, over original: AlbumEditOriginal) async throws -> String {
        guard let session else { throw StoreLibrarySessionError.closed }
        let old = original.draft
        var edit = EntityEdit()
        Self.put(&edit, .description, .text(draft.description), old: .text(old.description))
        let year = Int(TrackEditValues.trimmed(draft.releaseYearText))
        if year != Int(TrackEditValues.trimmed(old.releaseYearText)) {
            edit.values[.releaseYear] = .some(year.map { .integer(Int64($0)) })
        }
        let date = TrackEditValues.releaseDate(draft.releaseDateText)
        if date != TrackEditValues.releaseDate(old.releaseDateText) {
            edit.values[.releaseDate] = .some(date.map { .text($0) })
        }
        Self.put(&edit, "albumType", .text(TrackEditValues.trimmed(draft.albumType)), old: .text(old.albumType))
        Self.put(&edit, .genreTags, .textList(TrackEditValues.genreTags(draft.genreTagsText)),
                 old: .textList(TrackEditValues.genreTags(old.genreTagsText)))
        Self.put(&edit, .language, .text(TrackEditValues.trimmed(draft.language)), old: .text(old.language))
        Self.put(&edit, .labelOrCompany, .text(TrackEditValues.trimmed(draft.labelOrCompany)), old: .text(old.labelOrCompany))
        Self.putRecord(&edit, source: draft.metadataSource, fetchedAt: draft.metadataFetchedAt, confidence: draft.metadataConfidence,
                       old: (old.metadataSource, old.metadataFetchedAt, old.metadataConfidence))
        Self.putExternalID(&edit, draft.qqMusicAlbumMid, old: old.qqMusicAlbumMid)
        if draft.loudnessUnified != old.loudnessUnified {
            // Matching the automatic judgement stores no choice, so a later
            // change of the album's facts is still followed.
            let automatic = Self.automaticallyUnified(draft, original)
            edit.loudnessUnified = .some(draft.loudnessUnified == automatic ? nil : draft.loudnessUnified)
        }
        if draft.artworkData != old.artworkData {
            edit.artwork = try await storeArtwork(draft.artworkData, in: session)
        }
        let title = TrackEditValues.trimmed(draft.title)
        let rename = title.isEmpty || title == old.title ? nil : title
        guard rename != nil || !edit.isEmpty else { return original.id }
        let id = original.id
        let finalEdit = edit
        let outcome = try await session.write { try await $0.applyAlbumEdit(id, title: rename, finalEdit) }
        if outcome.merged { session.browse?.replace(.album(id), with: .album(outcome.id)) }
        return outcome.id
    }

    /// The first track in the album that has its own cover.
    public func firstTrackArtwork(of original: AlbumEditOriginal) async -> Data? {
        guard let session, !original.trackIDs.isEmpty else { return nil }
        let keys = original.trackIDs.map(\.uuidString)
        return try? await session.read { store -> Data? in
            for fields in try store.trackEditFields(keys) {
                if let url = fields.artwork?.url, let data = try? Data(contentsOf: url), !data.isEmpty {
                    return data
                }
            }
            return nil
        }
    }

    /// The covers of an artist's songs, for the artwork generator.
    public func coverSources(ofArtist id: String) async -> [ArtistArtworkTrackSource] {
        let covers = try? await session?.read { store in
            try store.trackRows(try store.trackIDs(scope: .artist(id), sort: .title, playableOnly: true).value).compactMap { row in
                try row.artworkHash.flatMap { try store.artworkFile($0) }.map {
                    ArtistArtworkTrackSource(orderKey: row.id, artworkData: nil, artworkURL: $0.url)
                }
            }
        }
        return covers ?? []
    }

    /// The album as motion-artwork lookups ask about it: one of its songs,
    /// preferring one that follows the album's artwork.
    public func motionQuery(ofAlbum id: String) async -> MusicEnrichmentQuery? {
        let song = try? await session?.read { store -> EnrichmentTrack? in
            let ids = try store.trackIDs(scope: .album(id), sort: .custom).value
            let follower = try ids.first { try store.enrichmentMotion($0)?.isTrackChosen != true }
            return try (follower ?? ids.first).flatMap { try store.enrichmentTrack($0) }
        }
        return song.flatMap { $0 }.map(LibraryMusicEnrichmentStore.query)
    }

    // MARK: Catalog track order

    public func searchCatalogAlbums(title: String, artist: String) async throws -> [CatalogAlbumCandidate] {
        try await resolver.searchCatalogAlbums(title: title, artist: artist)
    }

    public func organizeTrackOrder(_ albumID: String, catalogAlbumID: String?) async -> AlbumOrderingOutcome {
        guard let session else { return .empty }
        return await StoreAlbumOrdering(session: session, resolver: resolver).organize(albumID, catalogAlbumID: catalogAlbumID)
    }

    // MARK: Helpers

    private func storeArtwork(_ data: Data?, in session: StoreLibrarySession) async throws -> String? {
        guard let data else { return nil }
        let ext = TrackEditValues.imageExtension(data)
        return try await session.read { try $0.storeArtwork(data: data, ext: ext) }
    }

    private static func put(_ edit: inout EntityEdit, _ field: MetadataField, _ new: FieldValue, old: FieldValue) {
        if new != old { edit.values[field] = .some(new) }
    }

    private static func putRecord(_ edit: inout EntityEdit, source: String, fetchedAt: Date?, confidence: Double?,
                                  old: (source: String, fetchedAt: Date?, confidence: Double?)) {
        put(&edit, .metadataSource, .text(TrackEditValues.trimmed(source)), old: .text(TrackEditValues.trimmed(old.source)))
        if fetchedAt != old.fetchedAt {
            edit.values["metadataFetchedAt"] = .some(fetchedAt.map { .text($0.formatted(.iso8601)) })
        }
        if confidence != old.confidence {
            edit.values["metadataConfidence"] = .some(confidence.map { .real($0) })
        }
    }

    private static func putExternalID(_ edit: inout EntityEdit, _ value: String, old: String) {
        let value = TrackEditValues.trimmed(value)
        guard value != TrackEditValues.trimmed(old) else { return }
        edit.externalIDs["qqmusic"] = value.isEmpty ? .some(nil) : value
    }
}

// MARK: - Lookups into drafts

extension ArtistEditDraft {
    /// v1 `applyMissingFields` for an artist: fills the empty fields.
    public mutating func fillEmpty(from detail: ArtistMetadataDetail, minimumConfidence: Double = 0.70) -> Bool {
        guard detail.confidence >= minimumConfidence else { return false }
        var changed = false
        func fill(_ target: inout String, _ value: String?) {
            guard TrackEditValues.trimmed(target).isEmpty, let value = value.map(TrackEditValues.trimmed), !value.isEmpty else { return }
            target = value
            changed = true
        }
        fill(&description, detail.description)
        fill(&genreTagsText, detail.genreTags.joined(separator: ", "))
        fill(&region, detail.region)
        fill(&foreignName, detail.foreignName)
        fill(&qqMusicSingerMid, detail.qqMusicSingerMid)
        if changed {
            metadataSource = detail.source.rawValue
            metadataFetchedAt = detail.fetchedAt ?? Date()
            metadataConfidence = detail.confidence
        }
        return changed
    }
}

extension AlbumEditDraft {
    /// v1 `applyMissingFields` for an album: fills the empty fields.
    public mutating func fillEmpty(from detail: AlbumMetadataDetail, minimumConfidence: Double = 0.70) -> Bool {
        guard detail.confidence >= minimumConfidence else { return false }
        var changed = false
        func fill(_ target: inout String, _ value: String?) {
            guard TrackEditValues.trimmed(target).isEmpty, let value = value.map(TrackEditValues.trimmed), !value.isEmpty else { return }
            target = value
            changed = true
        }
        fill(&description, detail.description)
        fill(&releaseYearText, detail.releaseYear.map(String.init))
        fill(&releaseDateText, detail.releaseDate.map(TrackEditValues.day))
        fill(&albumType, detail.albumType)
        fill(&genreTagsText, detail.genreTags.joined(separator: ", "))
        fill(&language, detail.language)
        fill(&labelOrCompany, detail.labelOrCompany)
        fill(&qqMusicAlbumMid, detail.qqMusicAlbumMid)
        if changed {
            metadataSource = detail.source.rawValue
            metadataFetchedAt = detail.fetchedAt ?? Date()
            metadataConfidence = detail.confidence
        }
        return changed
    }
}

//
//  StoreEnrichmentLookups.swift
//  kmgccc_player
//
//  Looks one song, artist or album up online and writes what it lacked
//  (design §18). The network answer is compared with the library again
//  inside the writing transaction, so what the listener changed meanwhile
//  stays. Imports and the whole-library pass share these.
//

import Foundation
import MuciLibraryStore
import MuciMetadata

@MainActor
struct StoreEnrichmentLookups {
    public enum Outcome: Equatable {
        /// `filled`: values the lookup gave.
        case written(filled: Int)
        /// Nothing was missing, or the listener decided meanwhile.
        case unneeded
        case nothingFound
        case failed(String)
    }

    let session: StoreLibrarySession
    let services: LibraryCacheServices

    /// Only matches at least this sure are written.
    nonisolated static let minimumConfidence = 0.70
    /// Covers smaller than this are looked up again.
    nonisolated static let preferredCoverSide = 800

    static func wantsCover(_ artwork: CurrentArtwork?, cleared: Bool) -> Bool {
        guard !cleared, artwork?.userSelected != true else { return false }
        return artwork.map { ($0.minimumSide ?? 0) < preferredCoverSide } ?? true
    }

    static func wantsLyrics(_ track: EnrichmentTrack) -> Bool { !track.hasLyrics && !track.lyricsCleared }

    private static func duration(_ track: EnrichmentTrack) -> Double? { track.durationMs > 0 ? Double(track.durationMs) / 1000 : nil }

    // MARK: Songs

    func lyrics(_ track: EnrichmentTrack) async throws -> Outcome {
        guard Self.wantsLyrics(track) else { return .unneeded }
        if try await session.servers?.fillLyrics(track.id) == true { return .written(filled: 1) }
        switch await ImportEnrichmentWorker.fetchLyrics(
            title: track.title, artist: track.artist, album: track.album, duration: Self.duration(track),
            lyricsSearchCoordinator: services.lyricsSearchCoordinator, amllDBService: services.amllDBService) {
        case .completed(let text):
            try Task.checkCancellation()
            let source = ValueSource.network(provider: "lyricsSearch", at: LibraryStore.nowMs())
            return Self.outcome(try await session.write {
                try await $0.fillLyrics(track.id, format: .ttml, text: text, source: source, scanKey: track.scanKey)
            })
        case .noResults: return .nothingFound
        case .failed(let message): return .failed(message)
        }
    }

    /// `found`: a cover already fetched for this song's album.
    func cover(_ track: EnrichmentTrack, found: Data? = nil) async throws -> Outcome {
        guard let track = try await settled(track) else { return .failed("音乐服务器暂时无法连接") }
        guard Self.wantsCover(track.artwork, cleared: track.artworkCleared) else { return .unneeded }
        if let found { return try await writeCover(found, to: .track(track.id), scanKey: track.scanKey) }
        switch await fetchCover(track) {
        case .completed(let data): return try await writeCover(data, to: .track(track.id), scanKey: track.scanKey)
        // A song that has some cover lacks nothing.
        case .noResults: return track.artwork == nil ? .nothingFound : .unneeded
        case .failed(let message): return track.artwork == nil ? .failed(message) : .unneeded
        }
    }

    /// The song with its server's cover, if it has one; `nil`: that cannot
    /// be told now.
    func settled(_ track: EnrichmentTrack) async throws -> EnrichmentTrack? {
        guard track.artwork == nil, !track.artworkCleared, let servers = session.servers else { return track }
        guard try await servers.settleCover(of: track.id) else { return nil }
        return try await session.read { try $0.enrichmentTrack(track.id) } ?? track
    }

    /// For a song that has a cover, the same picture in a larger size.
    func fetchCover(_ track: EnrichmentTrack) async -> ImportCoverLookupOutcome {
        let current = await Self.likeness(track.artwork, in: session)
        if track.artwork != nil, current == nil { return .noResults }
        return await ImportEnrichmentWorker.fetchCover(title: track.title, artist: track.artist, album: track.album, duration: Self.duration(track),
                                                       current: current, qqMusicCoverService: services.qqMusicCoverService)
    }

    /// `nil` also when the cover cannot be read.
    static func likeness(_ artwork: CurrentArtwork?, in session: StoreLibrarySession) async -> CoverLikeness? {
        guard let artwork else { return nil }
        return try? await session.read { store in
            try store.artworkFileURL(hash: artwork.hash).flatMap { CoverLikeness(try Data(contentsOf: $0, options: .mappedIfSafe)) }
        }
    }

    func metadata(_ track: EnrichmentTrack) async throws -> Outcome {
        guard !track.missing.isEmpty || track.qqMusicSongMid == nil else { return .unneeded }
        switch await MetadataEnrichmentWorker.fetchTrackMetadata(title: track.title, artist: track.artist, album: track.album, duration: Self.duration(track)) {
        case .completed(let detail):
            try Task.checkCancellation()
            guard let found = EnrichmentValues(detail) else { return .nothingFound }
            let result = try await session.write { try await $0.fillTrackMetadata(track.id, found, scanKey: track.scanKey) }
            return Self.outcome(result, filled: track.missing.intersection(found.values.keys).count)
        case .noResults: return .nothingFound
        case .failed(let message): return .failed(message)
        }
    }

    // MARK: Artists and albums

    func information(_ entity: EnrichmentEntity) async throws -> Outcome {
        guard !entity.missing.isEmpty || entity.externalID == nil else { return .unneeded }
        let found: EnrichmentValues?
        if entity.target.type == "album" {
            switch await MetadataEnrichmentWorker.fetchAlbumMetadata(album: entity.name, artist: entity.artist) {
            case .completed(let detail): found = EnrichmentValues(detail)
            case .noResults: found = nil
            case .failed(let message): return .failed(message)
            }
        } else {
            switch await MetadataEnrichmentWorker.fetchArtistMetadata(name: entity.name) {
            case .completed(let detail): found = EnrichmentValues(detail)
            case .noResults: found = nil
            case .failed(let message): return .failed(message)
            }
        }
        try Task.checkCancellation()
        guard let found else { return .nothingFound }
        let result = try await session.write { try await $0.fillEntityMetadata(entity.target, found) }
        return Self.outcome(result, filled: entity.missing.intersection(found.values.keys).count)
    }

    func artwork(_ entity: EnrichmentEntity) async throws -> Outcome {
        let isAlbum = entity.target.type == "album"
        // An artist's picture is not looked up again for its size.
        guard isAlbum ? Self.wantsCover(entity.artwork, cleared: entity.artworkCleared) : entity.artwork == nil && !entity.artworkCleared
        else { return .unneeded }
        let data: Data
        if isAlbum {
            // An album without its own cover shows a song's.
            var shown = entity.artwork
            if shown == nil {
                let songs = try await session.read { store in try entity.trackIDs.prefix(20).compactMap { try store.enrichmentTrack($0) } }
                shown = songs.lazy.compactMap(\.artwork).first
                if shown == nil, let first = songs.first {
                    guard let song = try await settled(first) else { return .failed("音乐服务器暂时无法连接") }
                    shown = song.artwork
                }
            }
            let current = await Self.likeness(shown, in: session)
            if shown != nil, current == nil { return .unneeded }
            switch await MetadataEnrichmentWorker.fetchAlbumArtwork(album: entity.name, artist: entity.artist, current: current, qqMusicCoverService: services.qqMusicCoverService) {
            case .completed(let found): data = found
            case .noResults: return shown == nil ? .nothingFound : .unneeded
            case .failed(let message): return shown == nil ? .failed(message) : .unneeded
            }
        } else {
            switch await MetadataEnrichmentWorker.fetchArtistArtwork(
                artist: entity.name, artistArtworkProviderCoordinator: services.artistArtworkProviderCoordinator) {
            case .completed(let found): data = found
            case .noResults: return .nothingFound
            case .failed(let message): return .failed(message)
            }
        }
        return try await writeCover(data, to: isAlbum ? .album(entity.id) : .artist(entity.id))
    }

    private func writeCover(_ data: Data, to owner: ResourceOwner, scanKey: String? = nil) async throws -> Outcome {
        try Task.checkCancellation()
        let ext = TrackEditValues.imageExtension(data)
        let hash = try await session.read { try $0.storeArtwork(data: data, ext: ext) }
        let source = ValueSource.network(provider: "coverSearch", at: LibraryStore.nowMs())
        return Self.outcome(try await session.write { try await $0.fillArtwork(owner, hash: hash, source: source, scanKey: scanKey) })
    }

    private static func outcome(_ outcome: EnrichmentOutcome, filled: Int = 1) -> Outcome {
        outcome == .written ? .written(filled: max(1, filled)) : .unneeded
    }
}

// MARK: - What providers said, as library values

nonisolated extension EnrichmentValues {
    init?(_ detail: TrackMetadataDetail) {
        guard detail.confidence >= StoreEnrichmentLookups.minimumConfidence else { return nil }
        var values = Builder()
        if let album = detail.album, !LibraryNormalization.isUnknownAlbum(album) { values.text(.album, album) }
        values.text(.description, detail.description)
        values.list(.genreTags, detail.genreTags)
        values.text(.language, detail.language)
        values.text(.labelOrCompany, detail.labelOrCompany)
        values.date(.releaseDate, detail.releaseDate)
        self.init(values: values.values, externalIDs: Self.ids(detail.qqMusicSongMid), source: Self.source(detail.source, detail.confidence, detail.fetchedAt))
    }

    init?(_ detail: ArtistMetadataDetail) {
        guard detail.confidence >= StoreEnrichmentLookups.minimumConfidence else { return nil }
        var values = Builder()
        values.text(.description, detail.description)
        values.list(.genreTags, detail.genreTags)
        values.text(.region, detail.region)
        values.text(.foreignName, detail.foreignName)
        self.init(values: values.values, externalIDs: Self.ids(detail.qqMusicSingerMid), source: Self.source(detail.source, detail.confidence, detail.fetchedAt))
    }

    init?(_ detail: AlbumMetadataDetail) {
        guard detail.confidence >= StoreEnrichmentLookups.minimumConfidence else { return nil }
        var values = Builder()
        values.text(.description, detail.description)
        if let year = detail.releaseYear { values.values[.releaseYear] = .integer(Int64(year)) }
        values.date(.releaseDate, detail.releaseDate)
        values.text(.albumType, detail.albumType)
        values.list(.genreTags, detail.genreTags)
        values.text(.language, detail.language)
        values.text(.labelOrCompany, detail.labelOrCompany)
        self.init(values: values.values, externalIDs: Self.ids(detail.qqMusicAlbumMid), source: Self.source(detail.source, detail.confidence, detail.fetchedAt))
    }

    private static func ids(_ mid: String?) -> [String: String] {
        guard let mid = mid?.trimmingCharacters(in: .whitespacesAndNewlines), !mid.isEmpty else { return [:] }
        return ["qqmusic": mid]
    }

    private static func source(_ source: MetadataDetailSource, _ confidence: Double, _ fetchedAt: Date?) -> ValueSource {
        .network(provider: source.rawValue, confidence: confidence, at: fetchedAt.map { Int64($0.timeIntervalSince1970 * 1000) } ?? LibraryStore.nowMs())
    }

    private struct Builder {
        var values: [MetadataField: FieldValue] = [:]

        mutating func text(_ field: MetadataField, _ text: String?) {
            guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return }
            values[field] = .text(text)
        }

        mutating func list(_ field: MetadataField, _ list: [String]) {
            let list = list.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if !list.isEmpty { values[field] = .textList(list) }
        }

        mutating func date(_ field: MetadataField, _ date: Date?) {
            if let date { values[field] = .text(TrackEditValues.day(date)) }
        }
    }
}

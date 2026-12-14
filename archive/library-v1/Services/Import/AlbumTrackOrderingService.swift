//
//  AlbumTrackOrderingService.swift
//  myPlayer2
//
//  After an import, asks the catalog for each imported album's track order and
//  stores that order as the album's custom order. A partial import keeps only
//  the tracks it has; an album that already has a custom order receives the
//  new tracks at their catalog positions without disturbing the old order.
//

import Foundation
import MuciLibraryStore

/// One album whose catalog order could not be resolved. The import finishes
/// normally; these are collected and surfaced together after the task.
nonisolated struct AlbumOrderingFailure: Identifiable, Equatable, Sendable {
    nonisolated enum Reason: String, Sendable {
        case albumNotFound
        case artistMismatch
        case trackNumbersUnavailable
        case lowMatch
        case requestFailed
        case writeFailed
        case timedOut
    }

    let albumKey: String
    let albumTitle: String
    let artist: String
    let reason: Reason
    let detail: String

    var id: String { albumKey }
}

/// A catalog album the listener can choose the track order from.
nonisolated struct CatalogAlbumCandidate: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let artist: String
    let artworkURL: URL?
}

nonisolated struct AlbumOrderingOutcome: Sendable {
    var updatedAlbumCount: Int = 0
    var orderedTrackCount: Int = 0
    var updatedAlbumKeys: [String] = []
    var failures: [AlbumOrderingFailure] = []

    static let empty = AlbumOrderingOutcome()
}

/// Pure track/catalog matching. Kept separate from the service so the order
/// decision can be exercised without the helper process or a library.
nonisolated enum AlbumTrackOrderResolver {
    nonisolated struct LocalTrack: Equatable, Sendable {
        let id: UUID
        let title: String
        let duration: Double
        /// Catalog song id captured by metadata enrichment, when available.
        /// A match here outranks every title comparison.
        var songMid: String? = nil
        /// Original embedded title when the listener edited the display title.
        var alternativeTitles: [String] = []
    }

    nonisolated struct CatalogSong: Equatable, Sendable {
        let title: String
        let duration: Double?
        var songMid: String? = nil
        var alternativeTitles: [String] = []
    }

    nonisolated struct Resolution: Equatable, Sendable {
        let orderedTrackIDs: [UUID]
        /// Catalog index + 1 for every matched local track. These are absolute
        /// album positions and intentionally keep gaps for absent tracks.
        let catalogPositionByTrackID: [UUID: Int]
        let matchedCount: Int
    }

    /// Returns the local tracks in the order the album page should show.
    /// `existingOrder` is the album's stored custom order, when present:
    /// tracks already ordered keep their relative positions and new tracks are
    /// inserted at their catalog positions. Nil means the match is not
    /// trustworthy enough to replace the album's current order.
    nonisolated static func orderedTrackIDs(
        localTracks: [LocalTrack],
        catalog: [CatalogSong],
        existingOrder: [UUID]? = nil
    ) -> [UUID]? {
        resolve(
            localTracks: localTracks,
            catalog: catalog,
            existingOrder: existingOrder
        )?.orderedTrackIDs
    }

    nonisolated static func resolve(
        localTracks: [LocalTrack],
        catalog: [CatalogSong],
        existingOrder: [UUID]? = nil
    ) -> Resolution? {
        guard localTracks.count >= 2, catalog.count >= 2 else { return nil }

        let localTitles = localTracks.map { titleVariants(for: $0) }
        let catalogTitles = catalog.map { titleVariants(for: $0) }
        var localToCatalog: [Int: Int] = [:]
        var claimedCatalog = Set<Int>()

        // A persisted QQ Music song id survives user-edited titles and album
        // names, so it is the strongest possible match.
        for (localIndex, track) in localTracks.enumerated() {
            guard let mid = normalizedMid(track.songMid) else { continue }
            let matches = catalog.indices.filter {
                normalizedMid(catalog[$0].songMid) == mid
            }
            guard matches.count == 1, let catalogIndex = matches.first else { continue }
            localToCatalog[localIndex] = catalogIndex
            claimedCatalog.insert(catalogIndex)
        }

        var pairs: [(local: Int, catalog: Int, score: Double)] = []
        for (localIndex, track) in localTracks.enumerated() where localToCatalog[localIndex] == nil {
            for (catalogIndex, song) in catalog.enumerated() where !claimedCatalog.contains(catalogIndex) {
                if let score = matchScore(
                    localTitleVariants: localTitles[localIndex],
                    localDuration: track.duration,
                    catalogTitleVariants: catalogTitles[catalogIndex],
                    catalogDuration: song.duration
                ) {
                    pairs.append((localIndex, catalogIndex, score))
                }
            }
        }
        pairs.sort { lhs, rhs in
            lhs.score == rhs.score ? lhs.local < rhs.local : lhs.score > rhs.score
        }

        for pair in pairs where localToCatalog[pair.local] == nil && !claimedCatalog.contains(pair.catalog) {
            localToCatalog[pair.local] = pair.catalog
            claimedCatalog.insert(pair.catalog)
        }

        let requiredMatches = max(2, Int((Double(localTracks.count) * 0.6).rounded(.up)))
        guard localToCatalog.count >= requiredMatches else { return nil }

        let ranks = Dictionary(
            uniqueKeysWithValues: localToCatalog.map { (localTracks[$0.key].id, $0.value) }
        )
        let catalogPositionByTrackID = Dictionary(
            uniqueKeysWithValues: localToCatalog.map {
                (localTracks[$0.key].id, $0.value + 1)
            }
        )
        let catalogMatchedIDs = localTracks
            .filter { ranks[$0.id] != nil }
            .sorted { ranks[$0.id]! < ranks[$1.id]! }
            .map(\.id)
        let unmatchedIDs = localTracks.filter { ranks[$0.id] == nil }.map(\.id)
        let fullOrder = catalogMatchedIDs + unmatchedIDs
        let matchedCount = localToCatalog.count

        guard let existingOrder else {
            return Resolution(
                orderedTrackIDs: fullOrder,
                catalogPositionByTrackID: catalogPositionByTrackID,
                matchedCount: matchedCount
            )
        }
        let localIDs = Set(localTracks.map(\.id))
        var seen = Set<UUID>()
        let existing = existingOrder.filter {
            localIDs.contains($0) && seen.insert($0).inserted
        }
        guard !existing.isEmpty else {
            return Resolution(
                orderedTrackIDs: fullOrder,
                catalogPositionByTrackID: catalogPositionByTrackID,
                matchedCount: matchedCount
            )
        }

        let existingSet = Set(existing)
        let matchedExisting = existing.filter { ranks[$0] != nil }
        let matchedExistingInCatalogOrder = matchedExisting
            .sorted { ranks[$0]! < ranks[$1]! }
        let lastMatchedIndex = existing.lastIndex(where: { ranks[$0] != nil }) ?? -1
        let unmatchedAreTrailing = existing.indices.allSatisfy { index in
            ranks[existing[index]] != nil || index > lastMatchedIndex
        }

        if matchedExisting.count >= 2,
           matchedExisting == matchedExistingInCatalogOrder,
           unmatchedAreTrailing {
            // The stored order is already catalog order. Recompute it so new
            // tracks land in place while trailing bonus tracks keep their order.
            let existingUnmatched = existing.filter { ranks[$0] == nil }
            let newUnmatched = localTracks
                .filter { !existingSet.contains($0.id) && ranks[$0.id] == nil }
                .map(\.id)
            return Resolution(
                orderedTrackIDs: catalogMatchedIDs + existingUnmatched + newUnmatched,
                catalogPositionByTrackID: catalogPositionByTrackID,
                matchedCount: matchedCount
            )
        }

        return Resolution(
            orderedTrackIDs: mergedOrder(
                existing: existing,
                localTracks: localTracks,
                existingSet: existingSet,
                ranks: ranks
            ),
            catalogPositionByTrackID: catalogPositionByTrackID,
            matchedCount: matchedCount
        )
    }

    /// Keeps the existing relative order and inserts new catalog matches at
    /// their catalog position; new unmatched tracks follow at the end.
    nonisolated private static func mergedOrder(
        existing: [UUID],
        localTracks: [LocalTrack],
        existingSet: Set<UUID>,
        ranks: [UUID: Int]
    ) -> [UUID] {
        var merged = existing
        let newMatched = localTracks
            .filter { !existingSet.contains($0.id) && ranks[$0.id] != nil }
            .sorted { ranks[$0.id]! < ranks[$1.id]! }
        for track in newMatched {
            let rank = ranks[track.id]!
            if let index = merged.firstIndex(where: { ranks[$0].map { $0 > rank } ?? false }) {
                merged.insert(track.id, at: index)
            } else if let lastMatched = merged.lastIndex(where: { ranks[$0] != nil }) {
                merged.insert(track.id, at: lastMatched + 1)
            } else {
                merged.append(track.id)
            }
        }
        let newUnmatched = localTracks
            .filter { !existingSet.contains($0.id) && ranks[$0.id] == nil }
            .map(\.id)
        return merged + newUnmatched
    }

    private struct TitleVariant {
        let text: ExternalPlaybackTextNormalizer.NormalizedText
        /// Pinyin is a fallback for traditional/simplified or translated
        /// variants; it must not outrank an exact title match.
        let phonetic: Bool
    }

    nonisolated private static func titleVariants(for track: LocalTrack) -> [TitleVariant] {
        normalizedVariants([track.title] + track.alternativeTitles)
    }

    nonisolated private static func titleVariants(for song: CatalogSong) -> [TitleVariant] {
        normalizedVariants([song.title] + song.alternativeTitles)
    }

    nonisolated private static func normalizedVariants(_ values: [String]) -> [TitleVariant] {
        var variants: [TitleVariant] = []
        var seen = Set<String>()
        func append(_ text: ExternalPlaybackTextNormalizer.NormalizedText, phonetic: Bool) {
            guard !text.compact.isEmpty else { return }
            let key = "\(phonetic ? "p" : "t"):\(text.compact)"
            guard seen.insert(key).inserted else { return }
            variants.append(TitleVariant(text: text, phonetic: phonetic))
        }

        for value in values {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            append(ExternalPlaybackTextNormalizer.normalize(trimmed), phonetic: false)
            let stripped = strippingLeadingCatalogNumber(trimmed)
            if stripped != trimmed {
                append(ExternalPlaybackTextNormalizer.normalize(stripped), phonetic: false)
            }
            if let pinyin = pinyinVariant(trimmed) {
                append(pinyin, phonetic: true)
            }
        }
        return variants
    }

    /// Strips common file-name prefixes such as `01 -`, `1-01`, `[01]`.
    /// Bare numbers are only stripped when zero-padded so titles like
    /// "7 Rings" and "1979" survive.
    nonisolated static func strippingLeadingCatalogNumber(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        let patterns = [
            #"^\s*(?:(?:cd|disc|disk)\s*)?\d{1,2}\s*[-._–—:]\s*\d{1,3}[\s._–—:-]+"#,
            #"^\s*[\[(（]\s*\d{1,3}\s*[\])）]\s*[-._–—:.]?\s*"#,
            #"^\s*\d{1,3}\s*[-._–—:]\s+"#,
            #"^\s*0\d{1,2}\s+"#
        ]
        for pattern in patterns {
            guard let range = trimmed.range(
                of: pattern,
                options: [.regularExpression, .caseInsensitive]
            ) else { continue }
            let remainder = String(trimmed[range.upperBound...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !remainder.isEmpty { return remainder }
        }
        return trimmed
    }

    nonisolated private static func pinyinVariant(
        _ value: String
    ) -> ExternalPlaybackTextNormalizer.NormalizedText? {
        let hasHan = value.unicodeScalars.contains { scalar in
            (0x3400...0x4DBF).contains(scalar.value)
                || (0x4E00...0x9FFF).contains(scalar.value)
                || (0xF900...0xFAFF).contains(scalar.value)
        }
        guard hasHan,
              let latin = value.applyingTransform(.mandarinToLatin, reverse: false)
        else { return nil }
        let normalized = ExternalPlaybackTextNormalizer.normalize(latin)
        return normalized.compact.isEmpty ? nil : normalized
    }

    nonisolated private static func normalizedMid(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty ?? true) ? nil : trimmed
    }

    nonisolated private static func matchScore(
        localTitleVariants: [TitleVariant],
        localDuration: Double,
        catalogTitleVariants: [TitleVariant],
        catalogDuration: Double?
    ) -> Double? {
        let durationScore: Double
        if localDuration > 0, let catalogDuration, catalogDuration > 0 {
            durationScore = ExternalPlaybackTextNormalizer.durationScore(
                source: localDuration,
                candidate: catalogDuration
            )
            guard durationScore >= 0.5 else { return nil }
        } else {
            durationScore = 0.5
        }

        var best: Double?
        for localTitle in localTitleVariants {
            for catalogTitle in catalogTitleVariants {
                if ExternalPlaybackTextNormalizer.hasShortTitleConflict(
                    localTitle.text,
                    catalogTitle.text
                ) {
                    continue
                }
                var titleScore = ExternalPlaybackTextNormalizer.stringSimilarity(
                    localTitle.text,
                    catalogTitle.text
                )
                if localTitle.phonetic || catalogTitle.phonetic {
                    titleScore *= 0.94
                }
                guard titleScore >= 0.68 else { continue }
                let score = titleScore * 0.78 + durationScore * 0.22
                if score >= 0.65 {
                    best = max(best ?? 0, score)
                }
            }
        }
        return best
    }
}

/// Picks the catalog albums that can be the local album. The catalog ranks
/// search results by popularity, so its first row is often another album.
nonisolated enum AlbumCatalogMatcher {
    nonisolated struct Candidate: Equatable, Sendable {
        let mid: String
        let title: String
        let artist: String
    }

    static let titleThreshold = 0.72
    static let artistThreshold = 0.86

    nonisolated static func normalizedTitle(
        _ value: String
    ) -> ExternalPlaybackTextNormalizer.NormalizedText {
        ExternalPlaybackTextNormalizer.normalize(simplified(value))
    }

    nonisolated static func normalizedArtist(
        _ value: String
    ) -> ExternalPlaybackTextNormalizer.NormalizedArtist {
        ExternalPlaybackTextNormalizer.normalizeArtist(simplified(value))
    }

    nonisolated static func titleSimilarity(_ title: String, to titles: [String]) -> Double {
        let normalized = normalizedTitle(title)
        return titles.map {
            ExternalPlaybackTextNormalizer.stringSimilarity(normalizedTitle($0), normalized)
        }.max() ?? 0
    }

    nonisolated static func artistSimilarity(_ artist: String, to artists: [String]) -> Double {
        let normalized = normalizedArtist(artist)
        return artists.map {
            ExternalPlaybackTextNormalizer.artistSimilarity(normalizedArtist($0), normalized)
        }.max() ?? 0
    }

    /// Candidates whose title and artist both agree, best first. An empty
    /// `artists` skips the artist comparison.
    nonisolated static func ranked(
        _ candidates: [Candidate],
        titles: [String],
        artists: [String]
    ) -> [Candidate] {
        candidates.enumerated()
            .compactMap { index, candidate -> (index: Int, score: Double, candidate: Candidate)? in
                let title = titleSimilarity(candidate.title, to: titles)
                guard title >= titleThreshold else { return nil }
                let artist = artists.isEmpty ? 1 : artistSimilarity(candidate.artist, to: artists)
                guard artist >= artistThreshold else { return nil }
                return (index, title + artist, candidate)
            }
            .sorted { $0.score == $1.score ? $0.index < $1.index : $0.score > $1.score }
            .map(\.candidate)
    }

    /// Traditional and simplified spellings name the same album and artist.
    nonisolated private static func simplified(_ value: String) -> String {
        value.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? value
    }
}

/// One album as the catalog lookup reads it: from v1 sidecars during an
/// import, or from the library database in the album editor.
nonisolated struct AlbumOrderingSubject: Sendable {
    nonisolated struct Member: Sendable {
        let id: UUID
        let title: String
        let duration: Double
        let songMid: String?
        let albumArtist: String?
        /// Original embedded title, or the listener's edit, when it differs.
        let alternativeTitles: [String]
    }

    let key: String
    let title: String
    let artist: String
    let isCompilation: Bool
    let localAlbumTitles: [String]
    let localAlbumArtists: [String]
    /// The album's saved custom order, when present.
    let customOrder: [UUID]?
    let sortKey: String?
    let catalogNumbers: [UUID: Int]
    let qqMusicAlbumMid: String?
    let members: [Member]

    /// Artists a catalog album has to agree with. Empty for compilations.
    var matchableArtists: [String] {
        guard !isCompilation else { return [] }
        return localAlbumArtists.filter {
            !LibraryNormalization.isCompilationAlbumType(nil, primaryArtist: $0)
        }
    }

    /// v1 import input: an album sidecar and its tracks.
    @MainActor
    init(sidecar: AlbumSidecar, tracks: [Track]) {
        let artist = trimmed(sidecar.primaryArtistDisplayName)
            ?? trimmed(tracks.first?.albumArtist)
            ?? trimmed(tracks.first?.artist)
            ?? ""
        self.init(
            key: sidecar.canonicalKey,
            title: sidecar.displayTitle,
            artist: artist,
            isCompilation: tracks.contains { $0.embeddedCompilation == true }
                || LibraryNormalization.isCompilationAlbumType(sidecar.albumType, primaryArtist: artist),
            localAlbumTitles: uniqueNonEmpty(
                [sidecar.displayTitle, tracks.first?.album] + tracks.compactMap { $0.embeddedMetadataSnapshot?.album }),
            localAlbumArtists: uniqueNonEmpty(
                [artist]
                    + tracks.compactMap { $0.albumArtist }
                    + tracks.compactMap { $0.embeddedMetadataSnapshot?.albumArtist }
                    + tracks.compactMap { $0.embeddedMetadataSnapshot?.artistDisplay }),
            customOrder: sidecar.customTrackOrder,
            sortKey: sidecar.trackSortKey,
            catalogNumbers: sidecar.catalogTrackNumbers ?? [:],
            qqMusicAlbumMid: trimmed(sidecar.qqMusicAlbumMid),
            members: tracks.map { track in
                Member(
                    id: track.id, title: track.title, duration: track.duration, songMid: track.qqMusicSongMid,
                    albumArtist: track.albumArtist,
                    alternativeTitles: uniqueNonEmpty([
                        track.embeddedMetadataSnapshot?.title,
                        track.userMetadataOverride?.title,
                    ].filter { trimmed($0) != trimmed(track.title) }))
            })
    }

    /// The album editor's input, read from the library database.
    init(_ input: AlbumOrderingInput) {
        let tracks = input.tracks
        let artist = trimmed(input.artist)
            ?? trimmed(tracks.first?.albumArtist)
            ?? trimmed(tracks.first?.artist)
            ?? ""
        func uuids(_ ids: [String]) -> [UUID] { ids.compactMap(UUID.init(uuidString:)) }
        self.init(
            key: input.albumID,
            title: input.title,
            artist: artist,
            isCompilation: tracks.contains(where: \.compilation)
                || LibraryNormalization.isCompilationAlbumType(input.albumType, primaryArtist: artist),
            localAlbumTitles: uniqueNonEmpty([input.title] + tracks.map(\.embeddedAlbum)),
            localAlbumArtists: uniqueNonEmpty(
                [artist] + tracks.map(\.albumArtist) + tracks.map(\.embeddedAlbumArtist) + tracks.map(\.embeddedArtist)),
            customOrder: input.customOrder.map(uuids),
            sortKey: input.sortKey,
            catalogNumbers: Dictionary(
                input.catalogNumbers.compactMap { key, value in UUID(uuidString: key).map { ($0, value) } },
                uniquingKeysWith: { first, _ in first }),
            qqMusicAlbumMid: trimmed(input.qqMusicAlbumMid),
            members: tracks.compactMap { track in
                guard let id = UUID(uuidString: track.id) else { return nil }
                return Member(
                    id: id, title: track.title, duration: Double(track.durationMs) / 1000, songMid: track.qqMusicSongMid,
                    albumArtist: track.albumArtist,
                    alternativeTitles: uniqueNonEmpty([track.embeddedTitle, track.userTitle].filter { trimmed($0) != trimmed(track.title) }))
            })
    }

    init(key: String, title: String, artist: String, isCompilation: Bool, localAlbumTitles: [String],
         localAlbumArtists: [String], customOrder: [UUID]?, sortKey: String?, catalogNumbers: [UUID: Int],
         qqMusicAlbumMid: String?, members: [Member]) {
        self.key = key
        self.title = title
        self.artist = artist
        self.isCompilation = isCompilation
        self.localAlbumTitles = localAlbumTitles
        self.localAlbumArtists = localAlbumArtists
        self.customOrder = customOrder
        self.sortKey = sortKey
        self.catalogNumbers = catalogNumbers
        self.qqMusicAlbumMid = qqMusicAlbumMid
        self.members = members
    }
}

nonisolated enum AlbumOrderingResolution: Sendable {
    case ordered(order: [UUID], positions: [UUID: Int])
    case ignored
    case failed(AlbumOrderingFailure)
}

/// The catalog lookup itself: search, fetch and match one album against the
/// online catalog. Reads and writes nothing in the library.
final class AlbumCatalogOrderResolver {
    private struct CatalogMatch {
        let order: [UUID]
        let positions: [UUID: Int]
        let matchedCount: Int
    }

    private enum CatalogEvaluation {
        case matched(CatalogMatch)
        case rejected(AlbumOrderingFailure)
    }

    private struct CatalogQuery: Hashable {
        let album: String
        let artist: String
    }

    private let helper: QQMusicHelperProcess
    /// Short searches return incomplete results, so ask for a full page.
    private let searchLimit = 10
    private let maxCandidatesPerQuery = 3

    static let notFoundDetail = "未在网络上找到这张专辑"
    static let requestFailedDetail = "网络连接失败，请稍后重试"

    init(helper: QQMusicHelperProcess = .shared) {
        self.helper = helper
    }

    /// An album the listener explicitly sorted by something other than custom
    /// order keeps that choice. Unknown legacy keys are ignored as before.
    static func allowsCatalogOrder(sortKey: String?) -> Bool {
        let trimmed = sortKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty, let knownSort = TrackSortKey(rawValue: trimmed) else { return true }
        return knownSort == .custom
    }

    func searchCatalogAlbums(title: String, artist: String) async throws -> [CatalogAlbumCandidate] {
        var seen = Set<String>()
        return try await helper.searchAlbumArtwork(album: title, artist: artist, limit: searchLimit)
            .compactMap { result in
                guard let mid = trimmed(result.albumMid), seen.insert(mid).inserted else { return nil }
                return CatalogAlbumCandidate(
                    id: mid,
                    title: result.album ?? "",
                    artist: result.artist ?? "",
                    artworkURL: result.imageURL.flatMap { URL(string: $0) }
                )
            }
    }

    func resolve(
        _ candidate: AlbumOrderingSubject,
        force: Bool,
        catalogAlbumID: String?
    ) async -> AlbumOrderingResolution {
        let sortKey = candidate.sortKey?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !force, !Self.allowsCatalogOrder(sortKey: sortKey) {
            // The listener chose this album's sort explicitly; leave it alone.
            Log.info(
                "[AlbumTrackOrdering] event=album-order-user-sort album=\(candidate.title) sort=\(sortKey)",
                category: .import
            )
            return .ignored
        }
        // The listener's own choice stands in for the identity checks; the
        // tracks still have to match.
        let isChosen = catalogAlbumID != nil
        if !isChosen, let conflict = artistConflictFailure(for: candidate) {
            return .failed(conflict)
        }

        let queries = isChosen ? [] : catalogQueries(for: candidate)
        let knownMid = catalogAlbumID ?? candidate.qqMusicAlbumMid
        guard !queries.isEmpty || knownMid != nil else {
            return .failed(
                failure(
                    candidate: candidate,
                    reason: .albumNotFound,
                    detail: "专辑名或艺人信息为空，无法查询"
                )
            )
        }

        var best: CatalogMatch?
        var rejection: AlbumOrderingFailure?
        var triedMids = Set<String>()
        func record(_ evaluation: CatalogEvaluation) {
            switch evaluation {
            case .matched(let match):
                if match.matchedCount > (best?.matchedCount ?? 0) { best = match }
            case .rejected(let failure):
                // A reason about the right album explains more than "not found".
                if rejection == nil || rejection?.reason == .albumNotFound { rejection = failure }
            }
        }

        do {
            if let knownMid {
                triedMids.insert(knownMid)
                let songs = try await helper.fetchAlbumSongs(albumMid: knownMid)
                record(await evaluate(songs, for: candidate, isChosen: isChosen))
            }
            for query in queries where best == nil {
                if Task.isCancelled { return .ignored }
                let results = try await helper.searchAlbumArtwork(
                    album: query.album,
                    artist: query.artist,
                    limit: searchLimit
                )
                let ranked = AlbumCatalogMatcher.ranked(
                    results.compactMap { result in
                        guard let mid = trimmed(result.albumMid),
                              !triedMids.contains(mid) else { return nil }
                        return AlbumCatalogMatcher.Candidate(
                            mid: mid,
                            title: result.album ?? "",
                            artist: result.artist ?? ""
                        )
                    },
                    titles: candidate.localAlbumTitles,
                    artists: candidate.matchableArtists
                )
                // Several releases can share a title and artist (a single and
                // its album); the one holding the most local tracks wins.
                for result in ranked.prefix(maxCandidatesPerQuery) {
                    if Task.isCancelled { return .ignored }
                    guard triedMids.insert(result.mid).inserted else { continue }
                    let songs = try await helper.fetchAlbumSongs(albumMid: result.mid)
                    record(await evaluate(songs, for: candidate))
                    if best?.matchedCount == candidate.members.count { break }
                }
            }
        } catch is CancellationError {
            return .ignored
        } catch {
            Log.warning(
                "[AlbumTrackOrdering] event=album-order-failed album=\(candidate.title) errorType=\(String(describing: type(of: error)))",
                category: .import
            )
            if best == nil {
                return .failed(
                    failure(
                        candidate: candidate,
                        reason: .requestFailed,
                        detail: Self.requestFailedDetail
                    )
                )
            }
        }

        if let best {
            Log.info(
                "[AlbumTrackOrdering] event=album-order-resolved album=\(candidate.title) matched=\(best.matchedCount) local=\(candidate.members.count)",
                category: .import
            )
            return .ordered(order: best.order, positions: best.positions)
        }
        return .failed(
            rejection ?? failure(
                candidate: candidate,
                reason: .albumNotFound,
                detail: Self.notFoundDetail
            )
        )
    }

    private func evaluate(
        _ songs: [QQMusicAlbumSong],
        for candidate: AlbumOrderingSubject,
        isChosen: Bool = false
    ) async -> CatalogEvaluation {
        if isChosen, songs.count < 2 {
            return .rejected(
                failure(
                    candidate: candidate,
                    reason: .lowMatch,
                    detail: "所选专辑不足两首歌曲"
                )
            )
        }
        guard songs.count >= 2,
              isChosen
                || (catalogMatchesLocalAlbum(songs, titles: candidate.localAlbumTitles)
                    && catalogMatchesLocalArtist(songs, localArtists: candidate.matchableArtists))
        else {
            return .rejected(
                failure(
                    candidate: candidate,
                    reason: .albumNotFound,
                    detail: Self.notFoundDetail
                )
            )
        }

        // Without distinct catalog track numbers the payload order is not
        // authoritative (some compilations tag every row as track 1).
        let trackNumbers = songs.compactMap { $0.trackNumber }.filter { $0 > 0 }
        guard trackNumbers.count >= 2, Set(trackNumbers).count >= 2 else {
            return .rejected(
                failure(
                    candidate: candidate,
                    reason: .trackNumbersUnavailable,
                    detail: "网络上的专辑缺少曲目序号"
                )
            )
        }

        let orderedSongs = songs.sorted { lhs, rhs in
            let lhsDisc = lhs.discNumber ?? 0
            let rhsDisc = rhs.discNumber ?? 0
            if lhsDisc != rhsDisc { return lhsDisc < rhsDisc }
            let lhsTrack = lhs.trackNumber.flatMap { $0 > 0 ? $0 : nil } ?? Int.max
            let rhsTrack = rhs.trackNumber.flatMap { $0 > 0 ? $0 : nil } ?? Int.max
            return lhsTrack < rhsTrack
        }
        let catalog = orderedSongs.map {
            AlbumTrackOrderResolver.CatalogSong(
                title: $0.title ?? "",
                duration: $0.duration.map { Double($0) },
                songMid: $0.songMid
            )
        }
        let local = candidate.members.map { member in
            AlbumTrackOrderResolver.LocalTrack(
                id: member.id,
                title: member.title,
                duration: member.duration,
                songMid: member.songMid,
                alternativeTitles: member.alternativeTitles
            )
        }
        // Large compilations make the pairwise title comparison expensive;
        // keep it off the main actor during the import dialog.
        // A chosen album replaces the stored order instead of merging into it.
        let existingOrder = isChosen ? nil : candidate.customOrder
        let resolution = await Task.detached(priority: .utility) {
            AlbumTrackOrderResolver.resolve(
                localTracks: local,
                catalog: catalog,
                existingOrder: existingOrder
            )
        }.value
        guard let resolution else {
            return .rejected(
                failure(
                    candidate: candidate,
                    reason: .lowMatch,
                    detail: "曲目匹配不足，未改动曲序"
                )
            )
        }
        let discNumbers = Set(orderedSongs.compactMap(\.discNumber).filter { $0 > 0 })
        let usesPerDiscNumbers = discNumbers.count <= 1
        let catalogPositions = orderedSongs.enumerated().map { index, song -> Int in
            if usesPerDiscNumbers, let trackNumber = song.trackNumber, trackNumber > 0 {
                return trackNumber
            }
            return index + 1
        }
        let positions = resolution.catalogPositionByTrackID.mapValues { position in
            let index = position - 1
            guard catalogPositions.indices.contains(index) else { return position }
            return catalogPositions[index]
        }
        return .matched(
            CatalogMatch(
                order: resolution.orderedTrackIDs,
                positions: positions,
                matchedCount: resolution.matchedCount
            )
        )
    }

    /// Same-title albums by different artists must not share one catalog
    /// lookup. The album group itself is already artist-aware when tags allow;
    /// this guard also catches partially tagged merges.
    private func artistConflictFailure(
        for candidate: AlbumOrderingSubject
    ) -> AlbumOrderingFailure? {
        guard !candidate.isCompilation else { return nil }
        let values = uniqueNonEmpty(
            [candidate.artist] + candidate.members.compactMap { $0.albumArtist }
        )
        guard values.count > 1 else { return nil }
        let normalized = values.map { AlbumCatalogMatcher.normalizedArtist($0) }
        for index in normalized.indices {
            for other in normalized.indices where other > index {
                if ExternalPlaybackTextNormalizer.artistSimilarity(
                    normalized[index],
                    normalized[other]
                ) < 0.9 {
                    return failure(
                        candidate: candidate,
                        reason: .artistMismatch,
                        detail: "专辑内的艺人信息不一致，未整理曲序"
                    )
                }
            }
        }
        return nil
    }

    private func catalogQueries(for candidate: AlbumOrderingSubject) -> [CatalogQuery] {
        let albumValues = candidate.localAlbumTitles
        let artistValues = candidate.localAlbumArtists
        guard !albumValues.isEmpty else { return [] }
        let primaryAlbum = albumValues[0]
        let primaryArtist = artistValues.first ?? ""

        var queries: [CatalogQuery] = []
        var seen = Set<String>()
        func append(album: String, artist: String) {
            let album = album.trimmingCharacters(in: .whitespacesAndNewlines)
            let artist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !album.isEmpty || !artist.isEmpty else { return }
            let key = "\(LibraryNormalization.normalizeAlbum(album))|\(LibraryNormalization.normalizeArtist(artist))"
            guard seen.insert(key).inserted else { return }
            queries.append(CatalogQuery(album: album, artist: artist))
        }

        append(album: primaryAlbum, artist: primaryArtist)
        for artist in artistValues.prefix(3) where artist != primaryArtist {
            append(album: primaryAlbum, artist: artist)
        }
        for album in albumValues.dropFirst().prefix(2) {
            append(album: album, artist: primaryArtist)
        }
        // A combined keyword can bury the album under covers and compilations;
        // each name alone often brings it back.
        append(album: primaryAlbum, artist: "")
        if !candidate.matchableArtists.isEmpty {
            append(album: "", artist: primaryArtist)
        }
        return queries
    }

    /// Search-resolved album mids can name a different release with the same
    /// title. The returned album name must agree before the order is stored.
    private func catalogMatchesLocalAlbum(
        _ songs: [QQMusicAlbumSong],
        titles: [String]
    ) -> Bool {
        guard !titles.isEmpty else { return true }
        let albums = Set(songs.compactMap { trimmed($0.album) })
        return albums.isEmpty || albums.contains {
            AlbumCatalogMatcher.titleSimilarity($0, to: titles) >= AlbumCatalogMatcher.titleThreshold
        }
    }

    private func catalogMatchesLocalArtist(
        _ songs: [QQMusicAlbumSong],
        localArtists: [String]
    ) -> Bool {
        guard !localArtists.isEmpty else { return true }
        let songArtists = songs.compactMap { trimmed($0.artist) }
        guard !songArtists.isEmpty else { return true }
        let matchCount = songArtists.filter {
            AlbumCatalogMatcher.artistSimilarity($0, to: localArtists)
                >= AlbumCatalogMatcher.artistThreshold
        }.count
        guard matchCount > 0 else { return false }
        if songs.count >= 3,
           Double(matchCount) / Double(songArtists.count) < 0.25 {
            return false
        }
        return true
    }

    private func failure(
        candidate: AlbumOrderingSubject,
        reason: AlbumOrderingFailure.Reason,
        detail: String
    ) -> AlbumOrderingFailure {
        failure(
            key: candidate.key,
            title: candidate.title,
            artist: candidate.artist,
            reason: reason,
            detail: detail
        )
    }

    private func failure(
        key: String,
        title: String,
        artist: String,
        reason: AlbumOrderingFailure.Reason,
        detail: String
    ) -> AlbumOrderingFailure {
        AlbumOrderingFailure(
            albumKey: key,
            albumTitle: title,
            artist: artist,
            reason: reason,
            detail: detail
        )
    }
}

/// The import pass over v1 album sidecars: resolves each imported album
/// with `AlbumCatalogOrderResolver` and writes the order to its sidecar.
final class AlbumTrackOrderingService {
    private let libraryService: LocalLibraryService
    private let repository: LibraryRepositoryProtocol
    private let resolver: AlbumCatalogOrderResolver

    /// The import dialog waits for this pass; the budget grows with the number
    /// of albums so ones late in the list are reached.
    private static func maxDuration(albumCount: Int) -> TimeInterval {
        min(120, max(15, TimeInterval(albumCount) * 3))
    }

    static func allowsCatalogOrder(sortKey: String?) -> Bool {
        AlbumCatalogOrderResolver.allowsCatalogOrder(sortKey: sortKey)
    }

    init(
        libraryService: LocalLibraryService,
        repository: LibraryRepositoryProtocol,
        helper: QQMusicHelperProcess = .shared
    ) {
        self.libraryService = libraryService
        self.repository = repository
        self.resolver = AlbumCatalogOrderResolver(helper: helper)
    }

    func applyCatalogOrder(
        toImportedTracks importedTracks: [Track],
        force: Bool = false,
        isCancelled: (() -> Bool)? = nil,
        progress: ((_ completed: Int, _ total: Int, _ albumTitle: String) -> Void)? = nil
    ) async -> AlbumOrderingOutcome {
        let importedAlbumKeys = Set(importedTracks.map(\.albumGroupKey).filter { !$0.isEmpty })
        return await applyCatalogOrder(
            toAlbumKeys: importedAlbumKeys,
            force: force,
            isCancelled: isCancelled,
            progress: progress
        )
    }

    func searchCatalogAlbums(title: String, artist: String) async throws -> [CatalogAlbumCandidate] {
        try await resolver.searchCatalogAlbums(title: title, artist: artist)
    }

    /// Resolves catalog order for the given album keys. Used by the import
    /// pipeline and by the album editor's manual action. `catalogAlbumID` is
    /// the album the listener chose; it replaces the search.
    func applyCatalogOrder(
        toAlbumKeys albumKeys: Set<String>,
        force: Bool = false,
        catalogAlbumID: String? = nil,
        isCancelled: (() -> Bool)? = nil,
        progress: ((_ completed: Int, _ total: Int, _ albumTitle: String) -> Void)? = nil
    ) async -> AlbumOrderingOutcome {
        // XCTest imports use synthetic libraries; never reach QQ Music from them.
        guard !KmgcccPlayerApp.isRunningTests else { return .empty }
        guard !albumKeys.isEmpty else { return .empty }

        let allTracks = await repository.fetchTracks(in: nil)
        let tracksByAlbum = Dictionary(grouping: allTracks, by: \.albumGroupKey)
        let sidecars = libraryService.loadAlbumSidecarsFromDisk().map(\.sidecar)
        var candidates: [(sidecar: AlbumSidecar, subject: AlbumOrderingSubject)] = []
        var outcome = AlbumOrderingOutcome()

        for key in albumKeys.sorted() {
            guard let tracks = tracksByAlbum[key], !tracks.isEmpty else { continue }
            guard let first = tracks.first else { continue }
            let title = trimmed(first.album) ?? key
            let artist = trimmed(first.albumArtist) ?? trimmed(first.artist) ?? ""
            guard !LibraryNormalization.isUnknownAlbum(first.album) else { continue }
            guard tracks.count >= 2 else {
                if force {
                    outcome.failures.append(
                        failure(
                            key: key,
                            title: title,
                            artist: artist,
                            reason: .albumNotFound,
                            detail: "专辑内不足两首歌曲，未整理曲序"
                        )
                    )
                }
                continue
            }
            let matchingSidecars = sidecars.filter { $0.canonicalKey == key }
            let sidecar = matchingSidecars.first {
                sidecarArtistMatches($0, tracks: tracks)
            } ?? matchingSidecars.first
            guard let sidecar else {
                outcome.failures.append(
                    failure(
                        key: key,
                        title: title,
                        artist: artist,
                        reason: .albumNotFound,
                        detail: "没有找到这张专辑的本地记录"
                    )
                )
                continue
            }
            candidates.append((sidecar, AlbumOrderingSubject(sidecar: sidecar, tracks: tracks)))
        }

        candidates.sort {
            $0.subject.title.localizedStandardCompare($1.subject.title) == .orderedAscending
        }
        guard !candidates.isEmpty else { return outcome }

        var consecutiveRequestFailures = 0
        let deadline = Date().addingTimeInterval(Self.maxDuration(albumCount: candidates.count))

        albums: for (index, (sidecar, candidate)) in candidates.enumerated() {
            if Task.isCancelled || isCancelled?() == true { break }
            if Date() >= deadline {
                outcome.failures += candidates[index...].map {
                    failure(
                        candidate: $0.subject,
                        reason: .timedOut,
                        detail: "查询超时，曲序待整理"
                    )
                }
                break
            }
            progress?(index, candidates.count, candidate.title)
            let resolution = await resolver.resolve(
                candidate,
                force: force,
                catalogAlbumID: catalogAlbumID
            )
            switch resolution {
            case .ignored:
                continue
            case .failed(let failure):
                outcome.failures.append(failure)
                if failure.reason == .requestFailed {
                    consecutiveRequestFailures += 1
                } else {
                    consecutiveRequestFailures = 0
                }
                if consecutiveRequestFailures >= 2 {
                    // The network is down; the rest would fail the same way.
                    outcome.failures += candidates[(index + 1)...].map {
                        self.failure(
                            candidate: $0.subject,
                            reason: .requestFailed,
                            detail: AlbumCatalogOrderResolver.requestFailedDetail
                        )
                    }
                    break albums
                }
            case .ordered(let order, let positions):
                consecutiveRequestFailures = 0
                if Task.isCancelled || isCancelled?() == true { break albums }
                if candidate.customOrder == order,
                   candidate.sortKey == TrackSortKey.custom.rawValue,
                   candidate.catalogNumbers == positions {
                    // A retry that finds the album already correct still
                    // resolves any older failure for it.
                    outcome.updatedAlbumKeys.append(candidate.key)
                    continue
                }
                let availableTrackIDs = candidate.members.map(\.id)
                guard libraryService.updateAlbumTrackOrdering(
                    albumID: sidecar.id,
                    orderedTrackIDs: order,
                    sortOrder: TrackSortOrder.ascending.rawValue,
                    availableTrackIDs: availableTrackIDs,
                    catalogTrackNumbers: positions
                ) else {
                    outcome.failures.append(
                        failure(
                            candidate: candidate,
                            reason: .writeFailed,
                            detail: "专辑曲序写入失败"
                        )
                    )
                    continue
                }
                outcome.updatedAlbumCount += 1
                outcome.orderedTrackCount += order.count
                outcome.updatedAlbumKeys.append(candidate.key)
                await repository.updateAlbumCatalogTrackNumbers(
                    albumKey: candidate.key,
                    numbers: positions
                )
                Log.info(
                    "[AlbumTrackOrdering] event=album-order-applied album=\(candidate.title) tracks=\(order.count) positions=\(positions.count)",
                    category: .import
                )
            }
        }

        return outcome
    }

    private func sidecarArtistMatches(
        _ sidecar: AlbumSidecar,
        tracks: [Track]
    ) -> Bool {
        let sidecarArtist = trimmed(sidecar.primaryArtistDisplayName)
            ?? trimmed(sidecar.primaryArtistCanonicalName)
        guard let sidecarArtist else { return true }
        let trackArtists = uniqueNonEmpty(
            tracks.compactMap { $0.albumArtist }
        )
        guard !trackArtists.isEmpty else { return true }
        return AlbumCatalogMatcher.artistSimilarity(sidecarArtist, to: trackArtists)
            >= AlbumCatalogMatcher.artistThreshold
    }

    private func failure(
        candidate: AlbumOrderingSubject,
        reason: AlbumOrderingFailure.Reason,
        detail: String
    ) -> AlbumOrderingFailure {
        failure(
            key: candidate.key,
            title: candidate.title,
            artist: candidate.artist,
            reason: reason,
            detail: detail
        )
    }

    private func failure(
        key: String,
        title: String,
        artist: String,
        reason: AlbumOrderingFailure.Reason,
        detail: String
    ) -> AlbumOrderingFailure {
        AlbumOrderingFailure(
            albumKey: key,
            albumTitle: title,
            artist: artist,
            reason: reason,
            detail: detail
        )
    }
}

nonisolated private func trimmed(_ value: String?) -> String? {
    let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
    return (trimmed?.isEmpty ?? true) ? nil : trimmed
}

nonisolated private func uniqueNonEmpty(_ values: [String?]) -> [String] {
    var seen = Set<String>()
    var result: [String] = []
    for value in values {
        guard let value = trimmed(value) else { continue }
        let key = value.folding(
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
            locale: .current
        )
        guard seen.insert(key).inserted else { continue }
        result.append(value)
    }
    return result
}

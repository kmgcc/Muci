//
//  LibraryDiskScanner.swift
//  myPlayer2
//
//  Sendable background disk scanner. Returns pure-data snapshot.
//  All FileManager I/O happens off-MainActor.
//

import Foundation

nonisolated enum LibraryScanFailure: LocalizedError, Equatable, Sendable {
    case unavailable
    case unreadableRecords(Int)

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return "资料库目录读取失败，请检查连接和访问权限后重试。"
        case .unreadableRecords(let count):
            return "有 \(count) 条资料库记录无法读取，请检查资料库后重试。"
        }
    }
}

nonisolated struct LibraryDiskSnapshot: Sendable {
    let trackMetas: [ScannedTrackMeta]
    let playlistSidecars: [PlaylistSidecar]
    let artistSidecars: [(sidecar: ArtistSidecar, folderURL: URL)]
    let albumSidecars: [(sidecar: AlbumSidecar, folderURL: URL)]
    let failure: LibraryScanFailure?
    /// Track records written by a build that uses a newer sidecar schema.
    /// They are not damaged: this build must leave them alone and stop source
    /// reconciliation instead of re-importing their files as new tracks.
    let newerSchemaTrackCount: Int
    fileprivate let manifest: LibraryManifest
}

nonisolated struct LibraryDiskScanner: Sendable {
    private let paths: LibraryPaths
    private static let manifestSchemaVersion = 2

    init(paths: LibraryPaths) {
        self.paths = paths
    }

    func scanAll() -> LibraryDiskSnapshot {
        scanIncremental(persistManifest: false)
    }

    func scanIncremental(persistManifest: Bool = true) -> LibraryDiskSnapshot {
        let start = Date()
        let rootURL = paths.rootURL
        let manifestLoad = loadPreferredManifest()
        let previousManifest = manifestLoad.manifest
        let now = Date()

        let tracks = scanTracks(using: previousManifest, rootURL: rootURL, now: now)
        let playlists = scanPlaylists(using: previousManifest, rootURL: rootURL, now: now)
        let artists = scanArtists(using: previousManifest, rootURL: rootURL, now: now)
        let albums = scanAlbums(using: previousManifest, rootURL: rootURL, now: now)

        let enumerationFailure = tracks.enumerationFailed
            || playlists.enumerationFailed
            || artists.enumerationFailed
            || albums.enumerationFailed

        let newManifest = LibraryManifest(
            schemaVersion: Self.manifestSchemaVersion,
            generatedAt: now,
            tracks: tracks.manifestEntries,
            playlists: playlists.manifestEntries,
            artists: artists.manifestEntries,
            albums: albums.manifestEntries
        )
        let elapsed = Date().timeIntervalSince(start)
        let totalRescanned = tracks.stats.rescanned + playlists.stats.rescanned + artists.stats.rescanned + albums.stats.rescanned
        let totalRemoved = tracks.stats.removed + playlists.stats.removed + artists.stats.removed + albums.stats.removed
        let totalMissingMeta = tracks.stats.missingMeta + playlists.stats.missingMeta + artists.stats.missingMeta + albums.stats.missingMeta
        let failure: LibraryScanFailure? = if enumerationFailure {
            .unavailable
        } else if totalMissingMeta > 0 {
            .unreadableRecords(totalMissingMeta)
        } else {
            nil
        }
        let snapshot = LibraryDiskSnapshot(
            trackMetas: tracks.values,
            playlistSidecars: playlists.values,
            artistSidecars: artists.values,
            albumSidecars: albums.values,
            failure: failure,
            newerSchemaTrackCount: tracks.stats.newerSchema,
            manifest: newManifest
        )
        if persistManifest { saveAcceptedManifest(snapshot) }

        let isSlow = elapsed > 2.0
        let hasChangesOrIssues = totalRescanned > 0 || totalRemoved > 0 || totalMissingMeta > 0 || isSlow

        if hasChangesOrIssues {
            logSummary(kind: "tracks", stats: tracks.stats)
            logSummary(kind: "playlists", stats: playlists.stats)
            logSummary(kind: "artists", stats: artists.stats)
            logSummary(kind: "albums", stats: albums.stats)
            Log.info(
                "[LibraryIncrementalScan] details: elapsed=\(String(format: "%.2f", elapsed))s manifest=\(manifestLoad.status)",
                category: .library
            )
        }

        Log.info(
            "[LibraryIncrementalScan] \(failure == nil ? "complete" : "incomplete") tracks=\(tracks.stats.total) playlists=\(playlists.stats.total) artists=\(artists.stats.total) albums=\(albums.stats.total) elapsed=\(String(format: "%.2f", elapsed))s",
            category: .library
        )

        return snapshot
    }

    func saveAcceptedManifest(_ snapshot: LibraryDiskSnapshot) {
        guard snapshot.failure == nil, !Task.isCancelled else { return }
        writeManifest(snapshot.manifest, at: paths.libraryScanManifestURL)
    }

    func scanTracksOnly() -> [ScannedTrackMeta] {
        scanTracks(using: loadManifestForActiveRoot(), rootURL: paths.rootURL, now: Date()).values
    }

    // MARK: - Tracks

    private func scanTracks(
        using manifest: LibraryManifest?,
        rootURL: URL,
        now: Date
    ) -> ScanResult<ScannedTrackMeta, ManifestTrackEntry> {
        let scanner = MusicLibraryScanner(paths: paths)
        let folders = directDirectories(at: paths.tracksRootURL)
        var values: [ScannedTrackMeta] = []
        var manifestEntries: [String: ManifestTrackEntry] = [:]
        var cached = 0
        var rescanned = 0
        var missingMeta = 0
        var newerSchema = 0
        var seen = Set<String>()
        let pendingPrograms: Set<UUID>
        do { pendingPrograms = try AudioProgramImportTransaction.pendingTrackIDs(paths: paths) }
        catch {
            Log.error("[LibraryScan] program recovery records unreadable: \(error.localizedDescription)", category: .library)
            return ScanResult(values: [], manifestEntries: [:],
                stats: ScanStats(total: 0, cached: 0, rescanned: 0, removed: 0, missingMeta: 0), enumerationFailed: true)
        }

        for folderURL in folders.urls {
            guard let id = UUID(uuidString: folderURL.lastPathComponent), !pendingPrograms.contains(id) else { continue }
            let folderRelativePath = "Tracks/\(folderURL.lastPathComponent)"
            let metaRelativePath = "\(folderRelativePath)/meta.json"
            seen.insert(folderRelativePath)

            guard let fingerprint = fingerprint(for: rootURL.appendingPathComponent(metaRelativePath)) else {
                missingMeta += 1
                continue
            }

            if let entry = manifest?.tracks[folderRelativePath],
               entry.fingerprint.matches(fingerprint),
               let meta = entry.cachedMeta.makeScannedMeta(rootURL: rootURL) {
                values.append(meta)
                manifestEntries[folderRelativePath] = entry.updatingLastScannedAt(now)
                cached += 1
                continue
            }

            guard let meta = scanner.scanTrackFolder(folderURL) else {
                // A record written by a newer build decodes as nil here, but it
                // is intact. Counting it as damaged would let the reconciler
                // re-import its file and duplicate the track.
                if let version = MusicLibraryScanner.declaredSchemaVersion(
                    inMetaURL: rootURL.appendingPathComponent(metaRelativePath)
                ), version > TrackSidecar.currentSchemaVersion {
                    newerSchema += 1
                    Log.warning(
                        "[LibraryIncrementalScan] skipped track meta from a newer schema v\(version): \(metaRelativePath)",
                        category: .library
                    )
                    continue
                }
                Log.warning(
                    "[LibraryIncrementalScan] skipped damaged track meta: \(metaRelativePath)",
                    category: .library
                )
                missingMeta += 1
                continue
            }

            values.append(meta)
            manifestEntries[folderRelativePath] = ManifestTrackEntry(
                relativePath: folderRelativePath,
                modifiedAt: fingerprint.modifiedAt,
                fileSize: fingerprint.fileSize,
                lastScannedAt: now,
                cachedMeta: CachedScannedTrackMeta(meta)
            )
            rescanned += 1
        }

        let removed = max(0, (manifest?.tracks.keys.filter { !seen.contains($0) }.count) ?? 0)
        return ScanResult(
            values: values,
            manifestEntries: manifestEntries,
            stats: ScanStats(total: values.count, cached: cached, rescanned: rescanned, removed: removed, missingMeta: missingMeta, newerSchema: newerSchema),
            enumerationFailed: folders.failed
        )
    }

    // MARK: - Playlist Sidecars

    func loadCollectionSidecars(artistIDs: [UUID], albumIDs: [UUID]) -> (
        artists: [(sidecar: ArtistSidecar, folderURL: URL)],
        albums: [(sidecar: AlbumSidecar, folderURL: URL)],
        incomplete: Bool
    ) {
        let decoder = makeDecoder()
        let artists = artistIDs.compactMap { id -> (ArtistSidecar, URL)? in
            let folder = paths.artistFolderURL(for: id)
            guard let data = try? Data(contentsOf: paths.artistMetaURL(for: id)),
                  let sidecar = try? decoder.decode(ArtistSidecar.self, from: data),
                  sidecar.id == id else { return nil }
            return (sidecar, folder)
        }
        let albums = albumIDs.compactMap { id -> (AlbumSidecar, URL)? in
            let folder = paths.albumFolderURL(for: id)
            guard let data = try? Data(contentsOf: paths.albumMetaURL(for: id)),
                  let sidecar = try? decoder.decode(AlbumSidecar.self, from: data),
                  sidecar.id == id else { return nil }
            return (sidecar, folder)
        }
        return (artists, albums, artists.count != artistIDs.count || albums.count != albumIDs.count)
    }

    func loadPlaylistSidecars() -> [PlaylistSidecar] {
        scanPlaylists(using: loadManifestForActiveRoot(), rootURL: paths.rootURL, now: Date()).values
    }

    private func scanPlaylists(
        using manifest: LibraryManifest?,
        rootURL: URL,
        now: Date
    ) -> ScanResult<PlaylistSidecar, ManifestSidecarEntry<PlaylistSidecar>> {
        let decoder = makeDecoder()
        let listing = directFiles(at: paths.playlistsRootURL)
        let files = listing.urls
            .filter { $0.pathExtension.lowercased() == "json" }

        return scanJSONSidecars(
            files: files,
            rootURL: rootURL,
            sectionName: "playlist",
            previousEntries: manifest?.playlists ?? [:],
            now: now,
            enumerationFailed: listing.failed
        ) { data in
            try decoder.decode(PlaylistSidecar.self, from: data)
        }
        .mappingValues { sidecar, _ in
            sidecar
        }
    }

    // MARK: - Artist Sidecars

    /// Sidecars plus whether the Artists root could be listed at all. Callers
    /// that merge the sidecars into the library must not treat a failed listing
    /// as "no artist has metadata".
    func loadArtistSidecars() -> (
        sidecars: [(sidecar: ArtistSidecar, folderURL: URL)],
        listingFailed: Bool
    ) {
        let result = scanArtists(using: loadManifestForActiveRoot(), rootURL: paths.rootURL, now: Date())
        return (result.values, result.enumerationFailed || result.stats.missingMeta > 0)
    }

    private func scanArtists(
        using manifest: LibraryManifest?,
        rootURL: URL,
        now: Date
    ) -> ScanResult<(sidecar: ArtistSidecar, folderURL: URL), ManifestSidecarEntry<ArtistSidecar>> {
        let decoder = makeDecoder()
        let listing = directDirectories(at: paths.artistsRootURL)
        let files = listing.urls
            .map { $0.appendingPathComponent("meta.json") }

        return scanJSONSidecars(
            files: files,
            rootURL: rootURL,
            sectionName: "artist",
            previousEntries: manifest?.artists ?? [:],
            now: now,
            enumerationFailed: listing.failed
        ) { data in
            try decoder.decode(ArtistSidecar.self, from: data)
        }
        .mappingValues { sidecar, fileURL in
            (sidecar, fileURL.deletingLastPathComponent())
        }
    }

    // MARK: - Album Sidecars

    func loadAlbumSidecars() -> (
        sidecars: [(sidecar: AlbumSidecar, folderURL: URL)],
        listingFailed: Bool
    ) {
        let result = scanAlbums(using: loadManifestForActiveRoot(), rootURL: paths.rootURL, now: Date())
        return (result.values, result.enumerationFailed || result.stats.missingMeta > 0)
    }

    private func scanAlbums(
        using manifest: LibraryManifest?,
        rootURL: URL,
        now: Date
    ) -> ScanResult<(sidecar: AlbumSidecar, folderURL: URL), ManifestSidecarEntry<AlbumSidecar>> {
        let decoder = makeDecoder()
        let listing = directDirectories(at: paths.albumsRootURL)
        let files = listing.urls
            .map { $0.appendingPathComponent("meta.json") }

        return scanJSONSidecars(
            files: files,
            rootURL: rootURL,
            sectionName: "album",
            previousEntries: manifest?.albums ?? [:],
            now: now,
            enumerationFailed: listing.failed
        ) { data in
            try decoder.decode(AlbumSidecar.self, from: data)
        }
        .mappingValues { sidecar, fileURL in
            (sidecar, fileURL.deletingLastPathComponent())
        }
    }

    // MARK: - Generic JSON Sidecars

    private func scanJSONSidecars<T: Codable & Sendable>(
        files: [URL],
        rootURL: URL,
        sectionName: String,
        previousEntries: [String: ManifestSidecarEntry<T>],
        now: Date,
        enumerationFailed: Bool = false,
        decode: (Data) throws -> T
    ) -> ScanResult<(sidecar: T, fileURL: URL), ManifestSidecarEntry<T>> {
        var values: [(sidecar: T, fileURL: URL)] = []
        var manifestEntries: [String: ManifestSidecarEntry<T>] = [:]
        var cached = 0
        var rescanned = 0
        var missingMeta = 0
        var seen = Set<String>()

        for fileURL in files {
            guard let relativePath = relativePath(for: fileURL, rootURL: rootURL) else { continue }
            seen.insert(relativePath)

            guard let fingerprint = fingerprint(for: fileURL) else {
                missingMeta += 1
                continue
            }

            if let entry = previousEntries[relativePath],
               entry.fingerprint.matches(fingerprint) {
                values.append((entry.cachedValue, fileURL))
                manifestEntries[relativePath] = entry.updatingLastScannedAt(now)
                cached += 1
                continue
            }

            do {
                let data = try Data(contentsOf: fileURL)
                let sidecar = try decode(data)
                values.append((sidecar, fileURL))
                manifestEntries[relativePath] = ManifestSidecarEntry(
                    relativePath: relativePath,
                    modifiedAt: fingerprint.modifiedAt,
                    fileSize: fingerprint.fileSize,
                    lastScannedAt: now,
                    cachedValue: sidecar
                )
                rescanned += 1
            } catch {
                missingMeta += 1
                Log.warning(
                    "[LibraryIncrementalScan] skipped damaged \(sectionName) sidecar: \(relativePath)",
                    category: .library
                )
            }
        }

        let removed = max(0, previousEntries.keys.filter { !seen.contains($0) }.count)
        return ScanResult(
            values: values,
            manifestEntries: manifestEntries,
            stats: ScanStats(total: values.count, cached: cached, rescanned: rescanned, removed: removed, missingMeta: missingMeta),
            enumerationFailed: enumerationFailed
        )
    }

    // MARK: - Manifest

    private func loadManifestForActiveRoot() -> LibraryManifest? {
        loadPreferredManifest().manifest
    }

    private func loadPreferredManifest() -> ManifestLoad {
        loadManifest(at: paths.libraryScanManifestURL)
    }

    private func loadManifest(at url: URL) -> ManifestLoad {
        let fileManager = FileManager()
        guard fileManager.fileExists(atPath: url.path) else {
            return ManifestLoad(manifest: nil, status: "miss")
        }

        do {
            let data = try Data(contentsOf: url)
            let manifest = try makeDecoder().decode(LibraryManifest.self, from: data)
            guard manifest.schemaVersion == Self.manifestSchemaVersion else {
                Log.warning("[LibraryIncrementalScan] schema mismatch; rebuilding manifest", category: .library)
                return ManifestLoad(manifest: nil, status: "schema-mismatch")
            }
            return ManifestLoad(manifest: manifest, status: "hit")
        } catch {
            Log.warning("[LibraryIncrementalScan] damaged manifest; rebuilding manifest", category: .library)
            return ManifestLoad(manifest: nil, status: "damaged")
        }
    }

    @discardableResult
    private func writeManifest(_ manifest: LibraryManifest, at url: URL) -> Bool {
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(manifest)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            Log.warning(
                "[LibraryIncrementalScan] failed to write manifest: \(error.localizedDescription)",
                category: .library
            )
            return false
        }
    }

    // MARK: - File Helpers

    private func directDirectories(at url: URL) -> DirectoryListing {
        listEntries(at: url, key: .isDirectoryKey, matching: \.isDirectory)
    }

    private func directFiles(at url: URL) -> DirectoryListing {
        listEntries(at: url, key: .isRegularFileKey, matching: \.isRegularFile)
    }

    private func listEntries(
        at url: URL,
        key: URLResourceKey,
        matching property: KeyPath<URLResourceValues, Bool?>
    ) -> DirectoryListing {
        do {
            let keys: Set<URLResourceKey> = [key]
            let contents = try FileManager.default.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: [key],
                options: [.skipsHiddenFiles]
            )
            return DirectoryListing(
                urls: try contents.filter {
                    guard let matches = try $0.resourceValues(forKeys: keys)[keyPath: property] else {
                        throw CocoaError(.fileReadUnknown)
                    }
                    return matches
                }
                    .sorted { $0.lastPathComponent < $1.lastPathComponent },
                failed: false
            )
        } catch {
            Log.error(
                "[LibraryScan] failed to enumerate directory \(url.path): \(error.localizedDescription)",
                category: .library
            )
            return DirectoryListing(urls: [], failed: true)
        }
    }

    private func fingerprint(for url: URL) -> FileFingerprint? {
        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let modifiedAt = values.contentModificationDate
        else {
            return nil
        }
        return FileFingerprint(
            modifiedAt: modifiedAt.timeIntervalSince1970,
            fileSize: Int64(values.fileSize ?? 0)
        )
    }

    private func relativePath(for url: URL, rootURL: URL) -> String? {
        let rootPath = rootURL.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        guard path == rootPath || path.hasPrefix(rootPath + "/") else { return nil }
        if path == rootPath { return "" }
        return String(path.dropFirst(rootPath.count + 1))
    }

    private func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private func logSummary(kind: String, stats: ScanStats) {
        Log.info(
            "[LibraryIncrementalScan] \(kind) total=\(stats.total) cached=\(stats.cached) rescanned=\(stats.rescanned) removed=\(stats.removed) missingMeta=\(stats.missingMeta)",
            category: .library
        )
    }
}

// MARK: - Manifest Models

nonisolated private struct ManifestLoad {
    let manifest: LibraryManifest?
    let status: String
}

nonisolated private struct ScanStats {
    let total: Int
    let cached: Int
    let rescanned: Int
    let removed: Int
    let missingMeta: Int
    var newerSchema: Int = 0
}

nonisolated private struct DirectoryListing {
    let urls: [URL]
    let failed: Bool
}

nonisolated private struct ScanResult<Value, Entry> {
    let values: [Value]
    let manifestEntries: [String: Entry]
    let stats: ScanStats
    let enumerationFailed: Bool
}

private extension ScanResult {
    nonisolated func mappingValues<Sidecar, MappedValue>(
        _ transform: (Sidecar, URL) -> MappedValue
    ) -> ScanResult<MappedValue, Entry> where Value == (sidecar: Sidecar, fileURL: URL) {
        ScanResult<MappedValue, Entry>(
            values: values.map { transform($0.sidecar, $0.fileURL) },
            manifestEntries: manifestEntries,
            stats: stats,
            enumerationFailed: enumerationFailed
        )
    }
}

nonisolated private struct FileFingerprint: Codable {
    let modifiedAt: TimeInterval
    let fileSize: Int64

    func matches(_ other: FileFingerprint) -> Bool {
        modifiedAt == other.modifiedAt && fileSize == other.fileSize
    }
}

nonisolated fileprivate struct LibraryManifest: Codable, Sendable {
    let schemaVersion: Int
    let generatedAt: Date
    let tracks: [String: ManifestTrackEntry]
    let playlists: [String: ManifestSidecarEntry<PlaylistSidecar>]
    let artists: [String: ManifestSidecarEntry<ArtistSidecar>]
    let albums: [String: ManifestSidecarEntry<AlbumSidecar>]
}

nonisolated private struct ManifestTrackEntry: Codable {
    let relativePath: String
    let modifiedAt: TimeInterval
    let fileSize: Int64
    let lastScannedAt: Date
    let cachedMeta: CachedScannedTrackMeta

    var fingerprint: FileFingerprint {
        FileFingerprint(modifiedAt: modifiedAt, fileSize: fileSize)
    }

    func updatingLastScannedAt(_ date: Date) -> ManifestTrackEntry {
        ManifestTrackEntry(
            relativePath: relativePath,
            modifiedAt: modifiedAt,
            fileSize: fileSize,
            lastScannedAt: date,
            cachedMeta: cachedMeta
        )
    }
}

nonisolated private struct ManifestSidecarEntry<T: Codable & Sendable>: Codable, Sendable {
    let relativePath: String
    let modifiedAt: TimeInterval
    let fileSize: Int64
    let lastScannedAt: Date
    let cachedValue: T

    var fingerprint: FileFingerprint {
        FileFingerprint(modifiedAt: modifiedAt, fileSize: fileSize)
    }

    func updatingLastScannedAt(_ date: Date) -> ManifestSidecarEntry<T> {
        ManifestSidecarEntry(
            relativePath: relativePath,
            modifiedAt: modifiedAt,
            fileSize: fileSize,
            lastScannedAt: date,
            cachedValue: cachedValue
        )
    }
}

nonisolated private struct CachedScannedTrackMeta: Codable {
    let schemaVersion: Int
    let id: UUID
    let title: String
    let artist: String
    let artistCredits: [TrackCredit]?
    let album: String
    let albumArtist: String?
    let description: String
    let genreTags: [String]
    let language: String
    let labelOrCompany: String
    let releaseDate: Date?
    let qqMusicSongMid: String?
    let metadataSource: String?
    let metadataFetchedAt: Date?
    let metadataConfidence: Double?
    let musicBrainzReleaseID: String?
    let motionArtwork: TrackMotionArtwork?
    let artworkIsUserSelected: Bool?
    let duration: Double
    let addedAt: Date
    let importedAt: Date
    let lyricsTimeOffsetMs: Double
    let originalFilePath: String
    let mediaLocator: TrackMediaLocator
    let availability: TrackAvailability
    let embeddedMetadataSnapshot: EmbeddedMetadataSnapshot?
    let userMetadataOverride: UserMetadataOverride?
    let enrichmentSuggestions: [EnrichmentSuggestion]?
    let importProvenance: ImportProvenance?
    let audioProperties: TrackAudioProperties?
    let audioFileName: String
    let artworkFileName: String?
    let lyricsFileName: String?
    let ttmlLyricsFileName: String?
    let ncmConversionAssociation: NCMConversionAssociation?
    let playCount: Int?
    let preferenceStats: TrackPreferenceStats?
    let folderRelativePath: String

    enum CodingKeys: String, CodingKey {
        case schemaVersion
        case id
        case title
        case artist
        case artistCredits
        case album
        case albumArtist
        case description
        case genreTags
        case language
        case labelOrCompany
        case releaseDate
        case qqMusicSongMid
        case metadataSource
        case metadataFetchedAt
        case metadataConfidence
        case musicBrainzReleaseID
        case motionArtwork
        case artworkIsUserSelected
        case duration
        case addedAt
        case importedAt
        case lyricsTimeOffsetMs
        case originalFilePath
        case mediaLocator
        case availability
        case embeddedMetadataSnapshot
        case userMetadataOverride
        case enrichmentSuggestions
        case importProvenance
        case audioProperties
        case audioFileName
        case artworkFileName
        case lyricsFileName
        case ttmlLyricsFileName
        case ncmConversionAssociation
        case playCount
        case preferenceStats
        case folderRelativePath
    }

    init(_ meta: ScannedTrackMeta) {
        schemaVersion = meta.schemaVersion
        id = meta.id
        title = meta.title
        artist = meta.artist
        artistCredits = meta.artistCredits
        album = meta.album
        albumArtist = meta.albumArtist
        description = meta.description
        genreTags = meta.genreTags
        language = meta.language
        labelOrCompany = meta.labelOrCompany
        releaseDate = meta.releaseDate
        qqMusicSongMid = meta.qqMusicSongMid
        metadataSource = meta.metadataSource
        metadataFetchedAt = meta.metadataFetchedAt
        metadataConfidence = meta.metadataConfidence
        musicBrainzReleaseID = meta.musicBrainzReleaseID
        motionArtwork = meta.motionArtwork
        artworkIsUserSelected = meta.artworkIsUserSelected
        duration = meta.duration
        addedAt = meta.addedAt
        importedAt = meta.importedAt
        lyricsTimeOffsetMs = meta.lyricsTimeOffsetMs
        originalFilePath = meta.originalFilePath
        mediaLocator = meta.mediaLocator
        availability = meta.availability
        embeddedMetadataSnapshot = meta.embeddedMetadataSnapshot
        userMetadataOverride = meta.userMetadataOverride
        enrichmentSuggestions = meta.enrichmentSuggestions.isEmpty ? nil : meta.enrichmentSuggestions
        importProvenance = meta.importProvenance
        audioProperties = meta.audioProperties
        audioFileName = meta.audioFileName
        artworkFileName = meta.artworkFileName
        lyricsFileName = meta.lyricsFileName
        ttmlLyricsFileName = meta.ttmlLyricsFileName
        ncmConversionAssociation = meta.ncmConversionAssociation
        playCount = meta.playCount
        preferenceStats = meta.preferenceStats
        folderRelativePath = "Tracks/\(meta.id.uuidString)"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decode(Int.self, forKey: .schemaVersion)
        id = try c.decode(UUID.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        artist = try c.decode(String.self, forKey: .artist)
        artistCredits = try c.decodeIfPresent([TrackCredit].self, forKey: .artistCredits)
        album = try c.decode(String.self, forKey: .album)
        albumArtist = try c.decodeIfPresent(String.self, forKey: .albumArtist)
        description = try c.decode(String.self, forKey: .description)
        genreTags = try c.decodeIfPresent([String].self, forKey: .genreTags) ?? []
        language = try c.decodeIfPresent(String.self, forKey: .language) ?? ""
        labelOrCompany = try c.decodeIfPresent(String.self, forKey: .labelOrCompany) ?? ""
        releaseDate = try c.decodeIfPresent(Date.self, forKey: .releaseDate)
        qqMusicSongMid = try c.decodeIfPresent(String.self, forKey: .qqMusicSongMid)
        metadataSource = try c.decodeIfPresent(String.self, forKey: .metadataSource)
        metadataFetchedAt = try c.decodeIfPresent(Date.self, forKey: .metadataFetchedAt)
        metadataConfidence = try c.decodeIfPresent(Double.self, forKey: .metadataConfidence)
        musicBrainzReleaseID = try c.decodeIfPresent(String.self, forKey: .musicBrainzReleaseID)
        motionArtwork = try c.decodeIfPresent(TrackMotionArtwork.self, forKey: .motionArtwork)
        artworkIsUserSelected = try c.decodeIfPresent(Bool.self, forKey: .artworkIsUserSelected)
        duration = try c.decode(Double.self, forKey: .duration)
        addedAt = try c.decode(Date.self, forKey: .addedAt)
        importedAt = try c.decode(Date.self, forKey: .importedAt)
        lyricsTimeOffsetMs = try c.decode(Double.self, forKey: .lyricsTimeOffsetMs)
        originalFilePath = try c.decode(String.self, forKey: .originalFilePath)
        mediaLocator = try c.decode(TrackMediaLocator.self, forKey: .mediaLocator)
        availability = try c.decode(TrackAvailability.self, forKey: .availability)
        embeddedMetadataSnapshot = try c.decodeIfPresent(EmbeddedMetadataSnapshot.self, forKey: .embeddedMetadataSnapshot)
        userMetadataOverride = try c.decodeIfPresent(UserMetadataOverride.self, forKey: .userMetadataOverride)
        enrichmentSuggestions = try c.decodeIfPresent([EnrichmentSuggestion].self, forKey: .enrichmentSuggestions)
        importProvenance = try c.decodeIfPresent(ImportProvenance.self, forKey: .importProvenance)
        audioProperties = try c.decodeIfPresent(TrackAudioProperties.self, forKey: .audioProperties)
        audioFileName = try c.decode(String.self, forKey: .audioFileName)
        artworkFileName = try c.decodeIfPresent(String.self, forKey: .artworkFileName)
        lyricsFileName = try c.decodeIfPresent(String.self, forKey: .lyricsFileName)
        ttmlLyricsFileName = try c.decodeIfPresent(String.self, forKey: .ttmlLyricsFileName)
        ncmConversionAssociation = try c.decodeIfPresent(NCMConversionAssociation.self, forKey: .ncmConversionAssociation)
        playCount = try c.decodeIfPresent(Int.self, forKey: .playCount)
        preferenceStats = try c.decodeIfPresent(TrackPreferenceStats.self, forKey: .preferenceStats)
        folderRelativePath = try c.decode(String.self, forKey: .folderRelativePath)
    }

    func makeScannedMeta(rootURL: URL) -> ScannedTrackMeta? {
        guard folderRelativePath == "Tracks/\(id.uuidString)" else { return nil }
        return ScannedTrackMeta(
            schemaVersion: schemaVersion,
            id: id,
            title: title,
            artist: artist,
            artistCredits: artistCredits,
            album: album,
            albumArtist: albumArtist,
            description: description,
            genreTags: genreTags,
            language: language,
            labelOrCompany: labelOrCompany,
            releaseDate: releaseDate,
            qqMusicSongMid: qqMusicSongMid,
            metadataSource: metadataSource,
            metadataFetchedAt: metadataFetchedAt,
            metadataConfidence: metadataConfidence,
            musicBrainzReleaseID: musicBrainzReleaseID,
            duration: duration,
            addedAt: addedAt,
            importedAt: importedAt,
            lyricsTimeOffsetMs: lyricsTimeOffsetMs,
            originalFilePath: originalFilePath,
            mediaLocator: mediaLocator,
            availability: availability,
            embeddedMetadataSnapshot: embeddedMetadataSnapshot,
            userMetadataOverride: userMetadataOverride,
            enrichmentSuggestions: enrichmentSuggestions ?? [],
            importProvenance: importProvenance,
            audioProperties: audioProperties,
            audioFileName: audioFileName,
            artworkFileName: artworkFileName,
            lyricsFileName: lyricsFileName,
            ttmlLyricsFileName: ttmlLyricsFileName,
            ncmConversionAssociation: ncmConversionAssociation,
            playCount: playCount,
            preferenceStats: preferenceStats,
            folderURL: rootURL.appendingPathComponent(folderRelativePath, isDirectory: true),
            motionArtwork: motionArtwork,
            artworkIsUserSelected: artworkIsUserSelected
        )
    }
}

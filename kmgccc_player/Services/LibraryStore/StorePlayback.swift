//
//  StorePlayback.swift
//  kmgccc_player
//
//  4a playback on a v2 library (design §8.5). The playback engine still
//  works on `Track`; for a v2 library a `Track` exists only for what is
//  queued, built from a playback snapshot read by ID. Nothing loads the
//  whole library.
//

import Foundation
import MuciLibraryStore

nonisolated enum StorePlaybackTracks {
    /// The playback `Track` of one snapshot. Managed media resolves under
    /// the library root (`Media/…`); referenced media through its source
    /// memberships first, then its file bookmarks, primary location first.
    static func track(_ item: PlaybackSnapshot, libraryRoot: URL) -> Track? {
        guard let id = UUID(uuidString: item.id), let locator = locator(item) else { return nil }
        var properties = TrackAudioProperties(
            format: item.format, codec: item.codec, bitrateKbps: item.bitrate,
            sampleRateHz: item.sampleRate.map { Int($0.rounded()) }, bitDepth: item.bitDepth,
            channelCount: item.channels)
        properties.decodedSampleRateHz = item.decodedSampleRate.map { Int($0.rounded()) }
        properties.isLossless = item.isLossless
        properties.mediaSelection = item.segment.map { selection($0, assetID: item.assetID) }
        return Track(
            id: id,
            title: item.title,
            artist: item.artist,
            album: item.album,
            albumArtist: item.albumArtist,
            genreTags: item.genre.map { [$0] } ?? [],
            releaseDate: item.releaseDate.flatMap(releaseDate),
            albumGroupKey: item.albumID ?? "",
            duration: Double(item.durationMs) / 1000,
            addedAt: Date(timeIntervalSince1970: Double(item.addedAt) / 1000),
            importedAt: item.importedAt.map { Date(timeIntervalSince1970: Double($0) / 1000) },
            lyricsTimeOffsetMs: Double(item.lyricsOffsetMs),
            mediaLocator: locator,
            availability: TrackAvailability(rawValue: item.availability) ?? .missing,
            libraryRootSnapshot: libraryRoot.path,
            audioProperties: properties
        )
    }

    static func locator(_ item: PlaybackSnapshot) -> TrackMediaLocator? {
        guard let primary = item.locations.first else { return nil }
        if primary.isManaged {
            guard let path = primary.managedPath else { return nil }
            return .managed(libraryRelativePath: "Media/" + path)
        }
        let referenced = item.locations.filter { !$0.isManaged }
        guard let first = referenced.first else { return nil }
        let alternates = referenced.dropFirst().map { location in
            ReferencedTrackLocation(
                id: UUID(uuidString: location.id) ?? UUID(),
                fileBookmarkData: location.bookmark ?? Data(),
                sourceMemberships: memberships(location),
                lastKnownPath: location.lastKnownPath ?? "",
                videoSource: videoSource(location.videoSource),
                availabilityRaw: location.availability)
        }
        let primaryMemberships = memberships(first)
        return .referenced(ReferencedFileLocator(
            fileBookmarkData: first.bookmark ?? Data(),
            sourceMemberships: primaryMemberships,
            primarySourceID: primaryMemberships.first?.sourceID,
            lastKnownPath: first.lastKnownPath ?? "",
            videoSource: videoSource(first.videoSource),
            alternateLocations: Array(alternates),
            primaryLocationID: UUID(uuidString: first.id) ?? UUID(),
            primaryAvailabilityRaw: first.availability))
    }

    /// v1 groups a program's tracks by a UUID; migration kept it as the
    /// asset ID.
    static func selection(_ segment: PlaybackSegment, assetID: String) -> AudioMediaSelection {
        AudioMediaSelection(
            kind: segment.kind == .sacd ? .sacd : .cue,
            groupID: UUID(uuidString: assetID) ?? UUID(),
            trackNumber: segment.index,
            start: segment.start,
            length: segment.length,
            timeScale: segment.timescale,
            area: segment.area)
    }

    static func stats(_ stats: PlaybackStats) -> TrackPreferenceStats {
        func date(_ ms: Int64?) -> Date? { ms.map { Date(timeIntervalSince1970: Double($0) / 1000) } }
        var result = TrackPreferenceStats()
        result.playCount = stats.playCount
        result.completePlayCount = stats.completePlayCount
        result.skipCount = stats.skipCount
        result.quickSkipCount = stats.quickSkipCount
        result.totalPlayedSeconds = Double(stats.totalPlayedMs) / 1000
        result.lastPlayedAt = date(stats.lastPlayedAt)
        result.lastCompletedAt = date(stats.lastCompletedAt)
        result.lastSkippedAt = date(stats.lastSkippedAt)
        result.manualLikeState = ManualLikeState(rawValue: stats.likeState) ?? .none
        result.preferenceScoreCache = stats.preferenceScore ?? 0
        result.effectiveWeightCache = stats.effectiveWeight ?? 1
        return result
    }

    private static func memberships(_ location: PlaybackLocation) -> [ReferencedSourceMembership] {
        guard let source = location.sourceID.flatMap(UUID.init(uuidString:)),
              let relative = location.relativePath else { return [] }
        return [ReferencedSourceMembership(sourceID: source, relativePath: relative)]
    }

    /// Migration stored the v1 value as JSON.
    private static func videoSource(_ text: String?) -> ReferencedVideoSource? {
        guard let text else { return nil }
        return try? JSONDecoder().decode(ReferencedVideoSource.self, from: Data(text.utf8))
    }

    private static func releaseDate(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate]
        return formatter.date(from: String(text.prefix(10)))
    }
}

/// Source roots of a referenced v2 library, resolved and held open for the
/// session so playback can read files below them.
nonisolated struct StoreSourceAccess: Sendable {
    let roots: [UUID: AuthorizedSourceRoot]
    let unavailable: [String]

    /// Resolves bookmarks; blocking on a slow volume is why this runs off
    /// the main thread with the rest of opening.
    static func resolve(_ sources: [PlaybackSourceRoot],
                        resolver: any BookmarkResolving = SystemBookmarkResolver(),
                        requiresSecurityScope: Bool = false) -> StoreSourceAccess {
        var roots: [UUID: AuthorizedSourceRoot] = [:]
        var unavailable: [String] = []
        for source in sources {
            guard let id = UUID(uuidString: source.id) else { unavailable.append(source.id); continue }
            var url: URL?
            if let bookmark = source.bookmark, let resolved = try? resolver.resolve(bookmark) {
                url = resolved.url
            } else if !requiresSecurityScope, let path = source.lastKnownPath, FileManager.default.isReadableFile(atPath: path) {
                url = URL(fileURLWithPath: path, isDirectory: source.kind == "directory")
            }
            guard let url, !url.pathComponents.contains(".Trash") else { unavailable.append(source.id); continue }
            let didStart = resolver.startAccessing(url)
            guard didStart || (!requiresSecurityScope && FileManager.default.isReadableFile(atPath: url.path)) else {
                unavailable.append(source.id)
                continue
            }
            let lease = didStart ? SecurityScopedResourceLease { resolver.stopAccessing(url) } : .none
            roots[id] = AuthorizedSourceRoot(url: url, scopeOwner: lease)
        }
        return StoreSourceAccess(roots: roots, unavailable: unavailable)
    }
}

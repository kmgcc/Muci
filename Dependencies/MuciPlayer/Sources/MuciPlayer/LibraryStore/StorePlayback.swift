//
//  StorePlayback.swift
//  kmgccc_player
//
//  Playback on a library (design §8.5). The playback engine still
//  works on `Track`; for a library a `Track` exists only for what is
//  queued, built from a playback snapshot read by ID. Nothing loads the
//  whole library.
//

import Foundation
import MuciAudio
import MuciLibraryStore
import MuciModels
import PluginKit

nonisolated enum StorePlaybackTracks {
    /// The playback `Track` of one snapshot. Managed media resolves under
    /// the library root (`Media/…`); referenced media through its source
    /// memberships first, then its file bookmarks, primary location first;
    /// a song on a server through its connection.
    static func track(_ item: PlaybackSnapshot, libraryRoot: URL) -> Track? {
        guard let id = UUID(uuidString: item.id), let locator = locator(item) else { return nil }
        let others = item.versions.compactMap(version)
        let isAvailableElsewhere = others.contains(where: \.isAvailable)
        let track = Track(
            id: id,
            title: item.title,
            artist: item.artist,
            album: item.album,
            albumArtist: item.albumArtist,
            genreTags: item.genre.map { [$0] } ?? [],
            releaseDate: item.releaseDate.flatMap(releaseDate),
            albumGroupKey: item.albumID ?? "",
            programScope: item.segment == nil ? nil : "program:\(item.assetID)",
            duration: Double(item.durationMs) / 1000,
            addedAt: Date(timeIntervalSince1970: Double(item.addedAt) / 1000),
            importedAt: item.importedAt.map { Date(timeIntervalSince1970: Double($0) / 1000) },
            lyricsTimeOffsetMs: Double(item.lyricsOffsetMs),
            artworkHash: item.artworkHash,
            hasLyrics: item.hasLyrics,
            mediaLocator: locator,
            availability: isAvailableElsewhere ? .available : TrackAvailability(rawValue: item.availability) ?? .missing,
            audioProperties: properties(item),
            libraryRootSnapshot: libraryRoot.path
        )
        if !others.isEmpty, let own = version(item) { track.versions = AudioVersionOrder.ordered([own] + others, for: id) }
        return track
    }

    private static func version(_ item: PlaybackSnapshot) -> TrackAudioVersion? {
        guard let id = UUID(uuidString: item.id), let locator = locator(item) else { return nil }
        return TrackAudioVersion(trackID: id, locator: locator, audioProperties: properties(item),
                                 isAvailable: (TrackAvailability(rawValue: item.availability) ?? .missing).isPlayable,
                                 duration: Double(item.durationMs) / 1000)
    }

    private static func properties(_ item: PlaybackSnapshot) -> TrackAudioProperties {
        var properties = TrackAudioProperties(
            format: item.format, codec: item.codec, bitrateKbps: item.bitrate,
            sampleRateHz: item.sampleRate.map { Int($0.rounded()) }, bitDepth: item.bitDepth,
            channelCount: item.channels)
        properties.decodedSampleRateHz = item.decodedSampleRate.map { Int($0.rounded()) }
        properties.isLossless = item.isLossless
        properties.mediaSelection = item.segment.map { selection($0, assetID: item.assetID) }
        return properties
    }

    /// v1 queues shared the library's mutable `Track`s, so an edit showed
    /// up in the queue at once. A v2 queue owns its `Track`s; a re-read
    /// copies the snapshot fields into them the same way.
    @MainActor
    static func adopt(_ new: Track, into track: Track) {
        track.title = new.title
        track.artist = new.artist
        track.artistCredits = new.artistCredits
        track.album = new.album
        track.albumArtist = new.albumArtist
        track.genreTags = new.genreTags
        track.releaseDate = new.releaseDate
        track.albumGroupKey = new.albumGroupKey
        track.duration = new.duration
        track.addedAt = new.addedAt
        track.importedAt = new.importedAt
        track.lyricsTimeOffsetMs = new.lyricsTimeOffsetMs
        track.mediaLocator = new.mediaLocator
        track.versions = new.versions
        track.availability = new.availability
        track.audioProperties = new.audioProperties
        track.artworkHash = new.artworkHash
        track.hasLyrics = new.hasLyrics
        track.programScope = new.programScope
    }

    static func locator(_ item: PlaybackSnapshot) -> TrackMediaLocator? {
        guard let primary = item.locations.first else { return nil }
        if primary.isManaged {
            guard let path = primary.managedPath else { return nil }
            return .managed(libraryRelativePath: "Media/" + path)
        }
        if let remote = primary.remote {
            return .remote(RemoteTrackID(source: SourceInstanceID(remote.serverID), item: remote.itemID))
        }
        let referenced = item.locations.filter { !$0.isManaged && $0.remote == nil }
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

/// Loudness playback uses for a library: the stored measurements
/// (`audio_analysis`, D11) of the queued songs and their albums, judged by
/// the v1 rules. Songs without a current one are measured soon.
@MainActor
public final class StoreLoudnessPlanner {
    private struct Album {
        var type: String?
        var unified: Bool?
        var memberIDs: [UUID]
    }

    private var records: [UUID: LoudnessTrackRecord] = [:]
    private var members: [UUID: LoudnessAlbumMember] = [:]
    private var albumOfTrack: [UUID: String] = [:]
    private var albums: [String: Album] = [:]
    /// Songs playback misses a measurement of.
    var onMissing: (([UUID]) -> Void)?

    /// Decoded off the main thread together with the snapshots.
    nonisolated struct Loaded: Sendable {
        var records: [UUID: LoudnessTrackRecord] = [:]
        var members: [UUID: LoudnessAlbumMember] = [:]
        var albumOfTrack: [UUID: String] = [:]
        var albums: [String: (type: String?, unified: Bool?, memberIDs: [UUID])] = [:]
    }

    nonisolated static func decode(_ inputs: LoudnessInputs) -> Loaded {
        var loaded = Loaded()
        let decoder = JSONDecoder()
        for (key, member) in inputs.tracks {
            guard let id = UUID(uuidString: key) else { continue }
            loaded.members[id] = LoudnessAlbumMember(
                trackID: id, album: member.album, albumArtist: member.albumArtist, artist: member.artist,
                codec: member.codec ?? member.format, sampleRateHz: member.sampleRate.map { Int($0.rounded()) })
            if let albumID = member.albumID { loaded.albumOfTrack[id] = albumID }
            // A record measured from a file that has since changed is not used.
            if member.measurementMatchesInput, let data = member.measurement,
               let record = try? decoder.decode(LoudnessTrackRecord.self, from: data) {
                loaded.records[id] = record
            }
        }
        for (key, album) in inputs.albums {
            loaded.albums[key] = (album.albumType, album.unified, album.memberIDs.compactMap(UUID.init(uuidString:)))
        }
        return loaded
    }

    /// Whether each album plays with one gain, for pages that only show it.
    public nonisolated static func judgements(_ inputs: LoudnessInputs) -> [String: LoudnessAlbumJudgement] {
        let loaded = decode(inputs)
        return loaded.albums.reduce(into: [:]) { result, entry in
            let (key, album) = entry
            result[key] = LoudnessAlbumPolicy.judge(albumKey: key, albumType: album.type, members: album.memberIDs.compactMap { loaded.members[$0] },
                                                    override: album.unified)
        }
    }

    func absorb(_ loaded: Loaded) {
        records.merge(loaded.records) { _, new in new }
        members.merge(loaded.members) { _, new in new }
        albumOfTrack.merge(loaded.albumOfTrack) { _, new in new }
        for (key, album) in loaded.albums {
            albums[key] = Album(type: album.type, unified: album.unified, memberIDs: album.memberIDs)
        }
    }

    /// Loaded tracks that belong to `albumIDs`, as stored IDs.
    func knownTracks(inAlbums albumIDs: Set<String>) -> Set<String> {
        guard !albumIDs.isEmpty else { return [] }
        return Set(albumOfTrack.compactMap { albumIDs.contains($0.value) ? $0.key.uuidString : nil })
    }

    func knows(_ id: UUID) -> Bool { members[id] != nil }
    func album(of id: UUID) -> String? { albumOfTrack[id] }

    func forget(_ ids: Set<UUID>) {
        for id in ids {
            records[id] = nil
            members[id] = nil
            albumOfTrack[id] = nil
        }
    }

    func plan(track: Track, configuration: AudioLoudnessConfiguration) -> LoudnessPlaybackPlan {
        guard configuration.enabled else { return .disabled }
        // The file that is heard, which may be another one of the recording.
        let id = track.playing.trackID
        let trimEnabled = AppSettings.shared.audioAACGaplessTrimEnabled
        let record = currentRecord(id, trimEnabled: trimEnabled)
        let trackDecision = LoudnessGainSelector.trackGain(configuration: configuration, measurement: record?.measurement)
        let trackMeasured = record?.measurement?.isUsable == true
        var missing: [UUID] = []
        if record == nil, !isUndecodable(id) { missing.append(id) }
        defer { if !missing.isEmpty { onMissing?(missing) } }
        let trackOnly = LoudnessPlaybackPlan(decision: trackDecision, albumKey: nil, awaitingAlbum: false, trackMeasured: trackMeasured)

        guard let albumID = albumOfTrack[id], let album = albums[albumID] else { return trackOnly }
        let judgement = LoudnessAlbumPolicy.judge(
            albumKey: albumID, albumType: album.type,
            members: album.memberIDs.compactMap { members[$0] }, override: album.unified)
        guard judgement.unifies, judgement.memberIDs.count > 1 else { return trackOnly }

        var measurements: [LoudnessMeasurement] = []
        var isComplete = true
        for member in judgement.memberIDs {
            if let memberRecord = currentRecord(member, trimEnabled: trimEnabled) {
                if let measurement = memberRecord.measurement, measurement.isUsable { measurements.append(measurement) }
            } else if isUndecodable(member) {
                // Measured, but the file could not be decoded: left out.
                continue
            } else {
                isComplete = false
                if member != id { missing.append(member) }
            }
        }
        if isComplete, let albumDecision = LoudnessGainSelector.albumGain(configuration: configuration, measurements: measurements) {
            return LoudnessPlaybackPlan(decision: albumDecision, albumKey: albumID, awaitingAlbum: false, trackMeasured: trackMeasured)
        }
        return LoudnessPlaybackPlan(decision: trackDecision, albumKey: albumID, awaitingAlbum: true, trackMeasured: trackMeasured)
    }

    private func isUndecodable(_ id: UUID) -> Bool {
        guard let stored = records[id] else { return false }
        return stored.measurement == nil && stored.cacheRecordVersion == LoudnessTrackRecord.currentCacheRecordVersion
    }

    /// v1's `isCurrentVersion`: same record format, analyzer, trim policy
    /// and gapless-trim setting.
    private func currentRecord(_ id: UUID, trimEnabled: Bool) -> LoudnessTrackRecord? {
        guard let record = records[id],
              record.cacheRecordVersion == LoudnessTrackRecord.currentCacheRecordVersion,
              record.playbackAACGaplessTrimEnabled == trimEnabled,
              let measurement = record.measurement,
              measurement.analyzerVersion == LoudnessMeasurement.currentAnalyzerVersion,
              measurement.trimPolicyVersion == LoudnessMeasurement.currentTrimPolicyVersion else { return nil }
        return record
    }
}

/// Which queued songs one change batch touches.
nonisolated struct StoreQueueChange: Equatable {
    var deleted: Set<String> = []
    /// Shown values, playability or stats changed: read again.
    var reread: Set<String> = []

    var isEmpty: Bool { deleted.isEmpty && reread.isEmpty }

    init(reread: Set<String>) { self.reread = reread }

    init(batch: LibraryChangeBatch, queued: Set<String>) {
        deleted = batch.tracksDeleted.intersection(queued)
        let changed = Set(batch.tracksUpdated.keys).union(batch.media).union(batch.stats)
        reread = changed.intersection(queued).subtracting(deleted)
    }
}

//
//  StoreTrackEditor.swift
//  kmgccc_player
//
//  The track editors' data (design §5.2, §7.2): drafts read from
//  `trackEditFields`, saves written as one `applyTrackEdit`. The editors
//  hold drafts as the user typed them; this type turns them back into
//  user values.
//

import Foundation
import MuciAudio
import MuciLibraryStore
import MuciModels

/// The editor's fields as the user types them.
public nonisolated struct TrackEditDraft: Equatable, Sendable {
    public var title = ""
    public var artist = ""
    public var album = ""
    public var description = ""
    public var genreTagsText = ""
    public var language = ""
    public var labelOrCompany = ""
    public var releaseDateText = ""
    public var qqMusicSongMid = ""
    public var metadataSource = ""
    public var metadataFetchedAt: Date?
    public var metadataConfidence: Double?
    public var lyricsText = ""
    public var artworkData: Data?
    public var lyricsOffsetMs: Double = 0

    public init(
        title: String = "",
        artist: String = "",
        album: String = "",
        description: String = "",
        genreTagsText: String = "",
        language: String = "",
        labelOrCompany: String = "",
        releaseDateText: String = "",
        qqMusicSongMid: String = "",
        metadataSource: String = "",
        metadataFetchedAt: Date? = nil,
        metadataConfidence: Double? = nil,
        lyricsText: String = "",
        artworkData: Data? = nil,
        lyricsOffsetMs: Double = 0
    ) {
        self.title = title
        self.artist = artist
        self.album = album
        self.description = description
        self.genreTagsText = genreTagsText
        self.language = language
        self.labelOrCompany = labelOrCompany
        self.releaseDateText = releaseDateText
        self.qqMusicSongMid = qqMusicSongMid
        self.metadataSource = metadataSource
        self.metadataFetchedAt = metadataFetchedAt
        self.metadataConfidence = metadataConfidence
        self.lyricsText = lyricsText
        self.artworkData = artworkData
        self.lyricsOffsetMs = lyricsOffsetMs
    }
}

/// One track as the editor opened it.
public nonisolated struct TrackEditOriginal: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var draft: TrackEditDraft
    public let durationSeconds: Double
    public let albumArtist: String?
    public let albumDescription: String?
    var artworkIsUserSelected: Bool
    public var motionIsUserSelected: Bool
    /// Lyrics formats the track has; a save that replaces the lyrics clears
    /// the others (v1 keeps one TTML document).
    var lyricsFormats: Set<LyricsFormat>
    /// Format of the text loaded into `draft.lyricsText`, if any.
    var loadedLyricsFormat: LyricsFormat? = nil
    public var audioQuality: AudioQuality? = nil
}

@MainActor
public final class StoreTrackEditor {
    private weak var session: StoreLibrarySession?

    public init(session: StoreLibrarySession) {
        self.session = session
    }

    // MARK: Reading

    /// The tracks in the order asked; missing ones are left out.
    public func load(_ ids: [UUID]) async throws -> [TrackEditOriginal] {
        guard let session else { throw StoreLibrarySessionError.closed }
        let keys = ids.map(\.uuidString)
        return try await session.read { store in
            try store.trackEditFields(keys).compactMap(Self.original)
        }
    }

    // MARK: Sources

    public func sources(of id: UUID) async throws -> TrackSources {
        guard let session else { throw StoreLibrarySessionError.closed }
        return try await session.read { try $0.trackSources(id.uuidString).value }
    }

    /// Whether the song `track` is playing from `version`.
    public func isPlaying(_ version: String, of track: UUID) -> Bool {
        guard let current = session?.playback?.playerViewModel.currentTrack, current.id == track else { return false }
        return current.playing.trackID.uuidString == version
    }

    public func merge(_ ids: [String]) async throws {
        guard let session else { throw StoreLibrarySessionError.closed }
        try await session.write { try await $0.linkRecording(ids) }
    }

    public func separate(_ id: String) async throws {
        guard let session else { throw StoreLibrarySessionError.closed }
        try await session.write { try await $0.separateRecording(id) }
    }

    /// The `Track` playback and lyrics search use for these IDs.
    public func playbackTracks(_ ids: [UUID]) async -> [Track] {
        guard let session, let playback = session.playback else { return [] }
        return (try? await playback.tracks(ids.map(\.uuidString), session: session)) ?? []
    }

    nonisolated private static func original(_ fields: TrackEditFields) -> TrackEditOriginal? {
        guard let id = UUID(uuidString: fields.id) else { return nil }
        let ttml = fields.lyrics.first { $0.format == .ttml }.flatMap { LyricsFormatSupport.normalizedTTMLText($0.text) }
        let fallback = ttml == nil
            ? (fields.lyrics.first { $0.format != .ttml && !TrackEditValues.trimmed($0.text).isEmpty }
                ?? fields.lyrics.first { !TrackEditValues.trimmed($0.text).isEmpty })
            : nil
        let loadedLyricsText = ttml ?? fallback?.text ?? ""
        let loadedLyricsFormat: LyricsFormat? = ttml != nil ? .ttml : fallback?.format
        let draft = TrackEditDraft(
            title: fields.title, artist: fields.artist, album: fields.album, description: fields.description,
            genreTagsText: fields.genreTags.joined(separator: ", "), language: fields.language,
            labelOrCompany: fields.labelOrCompany, releaseDateText: fields.releaseDate ?? "",
            qqMusicSongMid: fields.qqMusicSongMid ?? "", metadataSource: fields.metadataSource ?? "",
            metadataFetchedAt: fields.metadataFetchedAt.flatMap { TrackEditValues.date($0) },
            metadataConfidence: fields.metadataConfidence,
            lyricsText: loadedLyricsText,
            artworkData: fields.artwork.flatMap { try? Data(contentsOf: $0.url) },
            lyricsOffsetMs: Double(fields.lyricsOffsetMs))
        return TrackEditOriginal(
            id: id, draft: draft, durationSeconds: Double(fields.durationMs) / 1000,
            albumArtist: fields.albumArtist, albumDescription: fields.albumDescription,
            artworkIsUserSelected: fields.artworkIsUserSelected,
            motionIsUserSelected: fields.motionIsUserSelected,
            lyricsFormats: Set(fields.lyrics.map(\.format)),
            loadedLyricsFormat: loadedLyricsFormat,
            audioQuality: AudioQuality(TrackAudioProperties(fields.audio)))
    }

    // MARK: Saving

    /// Whether saving `draft` over `original` writes anything.
    public static func hasChanges(_ draft: TrackEditDraft, from original: TrackEditOriginal, artworkEdited: Bool) -> Bool {
        !edit(draft, from: original, artworkEdited: artworkEdited, artworkHash: nil).isEmpty
            || draft.artworkData != original.draft.artworkData
            || (artworkEdited && draft.artworkData != nil && !original.artworkIsUserSelected)
    }

    /// Writes the draft; returns the original as it now stands.
    public func save(_ draft: TrackEditDraft, over original: TrackEditOriginal, artworkEdited: Bool) async throws -> TrackEditOriginal {
        guard let session else { throw StoreLibrarySessionError.closed }
        var artworkHash: String?
        if draft.artworkData != original.draft.artworkData || (artworkEdited && !original.artworkIsUserSelected),
           let data = draft.artworkData {
            let ext = TrackEditValues.imageExtension(data)
            artworkHash = try await session.read { try $0.storeArtwork(data: data, ext: ext) }
        }
        let edit = Self.edit(draft, from: original, artworkEdited: artworkEdited, artworkHash: artworkHash)
        let id = original.id.uuidString
        if !edit.isEmpty {
            _ = try await session.write { try await $0.applyTrackEdit([id], edit) }
        }
        var saved = original
        saved.draft = draft
        if edit.artwork != nil { saved.artworkIsUserSelected = true }
        if !edit.lyrics.isEmpty {
            saved.lyricsFormats = Set(edit.lyrics.compactMap { $0.value == nil ? nil : $0.key })
            saved.loadedLyricsFormat = saved.lyricsFormats.contains(.ttml) ? .ttml
                : saved.lyricsFormats.contains(.lrc) ? .lrc
                : saved.lyricsFormats.contains(.text) ? .text : nil
        }
        return saved
    }

    /// The user values that differ from the original.
    static func edit(_ draft: TrackEditDraft, from original: TrackEditOriginal,
                     artworkEdited: Bool, artworkHash: String?) -> TrackEdit {
        let old = original.draft
        var edit = TrackEdit()
        func put(_ field: MetadataField, _ new: FieldValue, _ current: FieldValue) {
            if new != current { edit.values[field] = .some(new) }
        }
        let title = TrackEditValues.trimmed(draft.title)
        let artist = TrackEditValues.trimmed(draft.artist)
        put(.title, .text(title.isEmpty ? String(localized: "library.unknown_title") : title), .text(old.title))
        put(.artist, .text(artist.isEmpty ? String(localized: "library.unknown_artist") : artist), .text(old.artist))
        put(.album, .text(TrackEditValues.trimmed(draft.album)), .text(old.album))
        put(.description, .text(draft.description), .text(old.description))
        put(.genreTags, .textList(TrackEditValues.genreTags(draft.genreTagsText)), .textList(TrackEditValues.genreTags(old.genreTagsText)))
        put(.language, .text(TrackEditValues.trimmed(draft.language)), .text(old.language))
        put(.labelOrCompany, .text(TrackEditValues.trimmed(draft.labelOrCompany)), .text(old.labelOrCompany))
        let releaseDate = TrackEditValues.releaseDate(draft.releaseDateText)
        if releaseDate != TrackEditValues.releaseDate(old.releaseDateText) {
            edit.values[.releaseDate] = .some(.text(releaseDate ?? ""))
        }
        let offset = Int64(draft.lyricsOffsetMs.rounded())
        if offset != Int64(old.lyricsOffsetMs.rounded()) { edit.values[.lyricsTimeOffsetMs] = .some(.integer(offset)) }
        put(.metadataSource, .text(TrackEditValues.trimmed(draft.metadataSource)), .text(old.metadataSource))
        if draft.metadataFetchedAt != old.metadataFetchedAt {
            edit.values["metadataFetchedAt"] = draft.metadataFetchedAt.map { .text($0.formatted(.iso8601)) } ?? .some(nil)
        }
        if draft.metadataConfidence != old.metadataConfidence {
            edit.values["metadataConfidence"] = draft.metadataConfidence.map { .real($0) } ?? .some(nil)
        }

        let mid = TrackEditValues.trimmed(draft.qqMusicSongMid)
        if mid != TrackEditValues.trimmed(old.qqMusicSongMid) {
            edit.externalIDs["qqmusic"] = mid.isEmpty ? .some(nil) : mid
        }

        // Lyrics: one TTML document, edited non-TTML lyrics, or cleared.
        if draft.lyricsText != old.lyricsText {
            let ttml = TrackLyricsDraft.storage(from: draft.lyricsText).ttmlText
            let oldTTML = TrackLyricsDraft.storage(from: old.lyricsText).ttmlText
            let trimmedNew = TrackEditValues.trimmed(draft.lyricsText)
            if let ttml {
                if ttml != oldTTML || original.loadedLyricsFormat != .ttml {
                    edit.lyrics[.ttml] = .some(ttml)
                    for format in original.lyricsFormats where format != .ttml { edit.lyrics[format] = .some(nil) }
                }
            } else if trimmedNew.isEmpty {
                if !TrackEditValues.trimmed(old.lyricsText).isEmpty || !original.lyricsFormats.isEmpty {
                    edit.lyrics[.ttml] = .some(nil)
                    for format in original.lyricsFormats where format != .ttml { edit.lyrics[format] = .some(nil) }
                }
            } else {
                let format: LyricsFormat = LyricsFormatSupport.looksLikeLRC(trimmedNew) ? .lrc : .text
                edit.lyrics[format] = .some(trimmedNew)
                for other in original.lyricsFormats where other != format { edit.lyrics[other] = .some(nil) }
            }
        }

        if let artworkHash {
            edit.artwork = .some(artworkHash)
        } else if draft.artworkData == nil, old.artworkData != nil || (artworkEdited && !original.artworkIsUserSelected) {
            edit.artwork = .some(nil)
        }
        return edit
    }
}

/// Text rules shared by the editors.
public nonisolated enum TrackEditValues {
    public static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func genreTags(_ text: String) -> [String] {
        var seen = Set<String>()
        return text
            .split { $0 == "," || $0 == "，" || $0 == ";" || $0 == "；" }
            .compactMap { part in
                let tag = trimmed(String(part))
                guard !tag.isEmpty, seen.insert(tag).inserted else { return nil }
                return tag
            }
    }

    /// "yyyy-MM-dd" or a year; anything else is no date.
    public static func releaseDate(_ text: String) -> String? {
        let text = trimmed(text)
        if text.count == 4, Int(text) != nil { return text }
        guard let date = date(fromDay: text) else { return nil }
        return day(date)
    }

    public static func date(fromDay text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.date(from: trimmed(text))
    }

    public static func day(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    /// An ISO 8601 time as v1 sidecars wrote it.
    public static func date(_ text: String) -> Date? {
        (try? Date(text, strategy: .iso8601))
            ?? (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }

    public static func imageExtension(_ data: Data) -> String {
        let bytes = [UInt8](data.prefix(12))
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "png" }
        if bytes.starts(with: [0xFF, 0xD8]) { return "jpg" }
        if bytes.starts(with: [0x47, 0x49, 0x46]) { return "gif" }
        if bytes.count >= 12, bytes[0...3] == [0x52, 0x49, 0x46, 0x46], bytes[8...11] == [0x57, 0x45, 0x42, 0x50] { return "webp" }
        if bytes.count >= 12, bytes[4...7] == [0x66, 0x74, 0x79, 0x70] { return "heic" }
        return "img"
    }
}

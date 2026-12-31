//
//  TrackEditSheet.swift
//  myPlayer2
//
//  kmgccc_player - Track Metadata Edit Sheet
//  Edit one song's title, artist, album, artwork, details and lyrics. The
//  draft is read from the library database and saved as one edit; Now
//  Playing follows the saved change by itself.
//

import MuciFoundation
import MuciMetadata
import MuciModels
import MuciPlayer
import SwiftUI

public struct TrackEditSheet: View {
    let editor: StoreTrackEditor
    let trackID: UUID

    @State private var original: TrackEditOriginal?
    @State private var lyricsTrack: Track?
    @State private var draft = TrackEditDraft()
    @State private var artworkWasEdited = false

    public init(editor: StoreTrackEditor, trackID: UUID) {
        self.editor = editor
        self.trackID = trackID
    }

    public var body: some View {
        Group {
            if let original {
                core(original)
            } else {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 550, height: 750)
            }
        }
        .task(id: trackID) { await load() }
    }

    private func core(_ original: TrackEditOriginal) -> some View {
        TrackInfoEditorCore(
            mode: .local,
            duration: original.durationSeconds,
            rawReference: nil,
            lyricsSearchTrack: lyricsTrack,
            hasOwnMotionChoice: original.motionIsUserSelected,
            audioQuality: original.audioQuality,
            allowsArtworkImport: true,
            allowsLyricsOffset: true,
            allowsDescriptionEditing: true,
            canSave: StoreTrackEditor.hasChanges(draft, from: original, artworkEdited: artworkWasEdited),
            saveTitle: "edit.track.save",
            descriptionFallback: original.albumDescription,
            showsDetailedMetadata: true,
            enrichmentKey: "track:" + original.id.uuidString,
            enrichmentAlbumArtist: original.albumArtist,
            sources: MusicServers.areOffered ? TrackSourcesSection(editor: editor, trackID: trackID) : nil,
            onSave: { await save(over: original) },
            onCancel: {},
            onClearOverride: nil,
            onRestoreAutomatic: nil,
            onFetchMetadata: { await fillMissingMetadata(duration: original.durationSeconds) },
            onSelectMetadataCandidate: { await applyMetadata(songMid: $0, duration: original.durationSeconds) },
            title: $draft.title,
            artist: $draft.artist,
            album: $draft.album,
            trackDescription: $draft.description,
            genreTagsText: $draft.genreTagsText,
            language: $draft.language,
            labelOrCompany: $draft.labelOrCompany,
            releaseDateText: $draft.releaseDateText,
            qqMusicSongMid: $draft.qqMusicSongMid,
            metadataSource: $draft.metadataSource,
            metadataFetchedAt: $draft.metadataFetchedAt,
            metadataConfidence: $draft.metadataConfidence,
            lyricsText: $draft.lyricsText,
            artworkData: $draft.artworkData,
            lyricsTimeOffsetMs: $draft.lyricsOffsetMs,
            onArtworkEdited: { artworkWasEdited = true }
        )
    }

    private func load() async {
        guard let loaded = try? await editor.load([trackID]).first else { return }
        draft = loaded.draft
        original = loaded
        lyricsTrack = await editor.playbackTracks([trackID]).first
    }

    private func save(over original: TrackEditOriginal) async -> Bool {
        do {
            self.original = try await editor.save(draft, over: original, artworkEdited: artworkWasEdited)
            artworkWasEdited = false
            return true
        } catch {
            Log.warning("[TrackEdit] save failed track=\(original.id) reason=\(error)", category: .library)
            return false
        }
    }

    // MARK: Metadata lookup

    /// The best match fills the empty fields.
    private func fillMissingMetadata(duration: Double) async -> Bool {
        let mid = TrackEditValues.trimmed(draft.qqMusicSongMid)
        guard let detail = await TrackMetadataLookup.detail(
            songMid: mid.isEmpty ? nil : mid, title: draft.title, artist: draft.artist, album: draft.album, duration: duration),
            !Task.isCancelled, detail.confidence >= 0.70 else { return false }
        return draft.fillEmpty(from: detail)
    }

    /// A chosen candidate replaces the detail fields.
    private func applyMetadata(songMid: String, duration: Double) async -> Bool {
        guard let detail = await TrackMetadataLookup.detail(
            songMid: songMid, title: draft.title, artist: draft.artist, album: draft.album, duration: duration),
            !Task.isCancelled else { return false }
        draft.replaceDetails(with: detail)
        return true
    }
}

extension TrackEditDraft {
    /// Fills the empty detail fields from a lookup; true when one changed.
    mutating func fillEmpty(from detail: TrackMetadataDetail) -> Bool {
        var changed = false
        func fill(_ target: inout String, _ value: String?) {
            guard TrackEditValues.trimmed(target).isEmpty,
                  let value = value.map(TrackEditValues.trimmed), !value.isEmpty else { return }
            target = value
            changed = true
        }
        if LibraryNormalization.isUnknownAlbum(album) { fill(&album, detail.album) }
        fill(&description, detail.description)
        fill(&genreTagsText, detail.genreTags.joined(separator: ", "))
        fill(&language, detail.language)
        fill(&labelOrCompany, detail.labelOrCompany)
        fill(&releaseDateText, detail.releaseDate.map(TrackEditValues.day))
        fill(&qqMusicSongMid, detail.qqMusicSongMid)
        fill(&metadataSource, detail.source.rawValue)
        if metadataFetchedAt == nil {
            metadataFetchedAt = detail.fetchedAt ?? Date()
            changed = true
        }
        if metadataConfidence == nil {
            metadataConfidence = detail.confidence
            changed = true
        }
        return changed
    }

    /// Replaces the detail fields with a chosen lookup result.
    mutating func replaceDetails(with detail: TrackMetadataDetail) {
        func set(_ value: String?) -> String { value.map(TrackEditValues.trimmed) ?? "" }
        album = set(detail.album)
        description = set(detail.description)
        genreTagsText = detail.genreTags.joined(separator: ", ")
        language = set(detail.language)
        labelOrCompany = set(detail.labelOrCompany)
        releaseDateText = detail.releaseDate.map(TrackEditValues.day) ?? ""
        qqMusicSongMid = set(detail.qqMusicSongMid)
        metadataSource = detail.source.rawValue
        metadataFetchedAt = detail.fetchedAt ?? Date()
        metadataConfidence = detail.confidence
    }
}

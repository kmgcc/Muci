//
//  StoreSyncReader.swift
//  kmgccc_player
//
//  What the file sync of a library reads from audio files, with the
//  import's own readers (design §12.4).
//

import Foundation
import MuciAudio
import MuciLibraryStore

nonisolated struct StoreSyncReader: SyncReader {
    private let generated = GeneratedAudioFilter()
    private let preparer: StoreImportPreparer

    init(preparer: StoreImportPreparer) { self.preparer = preparer }

    func isImportable(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ext != "cue" && AudioFormatSupport.importableExtensions.contains(ext) && !generated.isGenerated(url)
    }

    @concurrent
    func probe(_ url: URL) async -> (format: String?, durationMs: Int64)? {
        let seconds = await ImportMetadataExtractor.extractMetadata(from: url).duration
        guard seconds > 0, seconds.isFinite else { return nil }
        return (ImportAudioFile.readAudioProperties(for: url, durationSeconds: seconds)?.format, Int64((seconds * 1000).rounded()))
    }

    @concurrent
    func read(_ request: SyncReadRequest, in store: LibraryStore) async throws -> SyncReading? {
        // A movie's sound carries no tags; its song was named by the movie.
        guard !VideoMusicImporter.isGeneratedAudio(request.url) else { return nil }
        return try await preparer.read(request, in: store)
    }
}

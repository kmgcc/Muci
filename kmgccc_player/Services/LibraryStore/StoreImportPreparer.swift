//
//  StoreImportPreparer.swift
//  kmgccc_player
//
//  Turns one chosen or found file into what a library stores (design
//  §9.5): reads tags, lyrics and cover with the v1 readers, splits CUE and
//  SACD programs, takes the sound and picture out of a movie, decrypts NCM,
//  and decides whether the library already has the file. The package looks
//  files up and commits them.
//

import Foundation
import MuciLibraryStore

nonisolated struct StoreImportPreparer: ImportPreparer {
    /// What the page the import started from says about every song: an
    /// artist's page sets the artist, an album's page the album.
    struct Override: Sendable, Equatable {
        var artist: String?
        var album: String?
    }

    /// Copies files into the library; otherwise they play where they are.
    var isManaged: Bool
    var override = Override()
    /// The CUE sheet chosen for a file, by the file's path.
    var chosenSheets: [String: URL] = [:]
    /// Media whose split into tracks the listener approved.
    var approvedSplits: Set<String> = []
    /// Brings chosen files into the listener's folder first.
    var filing: StoreFilingDesk?
    /// The songs are in the library: their files are only brought there.
    var isFilingOnly = false
    var questions: StoreImportQuestions
    let splits = ProgramSplitCollector()
    let sheets = CueSheetIndex()

    init(isManaged: Bool, questions: StoreImportQuestions) {
        self.isManaged = isManaged
        self.questions = questions
    }

    func file(_ request: ImportRequest, in store: LibraryStore) async throws -> ImportFiling {
        guard let filing else { return .inPlace }
        do {
            return try await filing.file(request, in: store)
        } catch FilingError.nameTaken(let name) {
            throw StoreImportError.nameTaken(name)
        } catch {
            let isAnswer = error is FilingError || error is CancellationError || error is StoreImportError
            if isAnswer || LibraryStoreError.isOutOfSpace(error) || LibraryStoreError.isDamage(error) { throw error }
            Log.error("[StoreImport] not filed: \(error)", category: .import)
            throw StoreImportError.notFiled
        }
    }

    @concurrent
    func prepare(_ request: ImportRequest, in store: LibraryStore) async throws -> PreparedImport {
        let url = request.file.url
        if isFilingOnly {
            guard let match = request.match else { throw StoreImportError.notFiled }
            return .reuse(reuse(match, at: nil))
        }
        do {
            if url.pathExtension.lowercased() == "ncm" { return try await prepareNCM(request, in: store) }
            if AudioFormatSupport.isVideoContainer(url) { return try await prepareVideo(request, in: store) }
            return try await prepareAudio(request, in: store)
        } catch let error as ManagedMediaError where !LibraryStoreError.isOutOfSpace(error) {
            Log.error("[StoreImport] not copied: \(error)", category: .import)
            throw StoreImportError.notCopied
        }
    }

    // MARK: Audio files and programs

    /// A CUE sheet's or SACD image's tracks for one audio file.
    private struct Program {
        var tracks: [AudioProgramTrack]
        /// Beside the audio; nil for a sheet inside the file.
        var sheet: URL?
        /// Kept for the next import, when the listener had a choice.
        var preferredCue: String?
        var preferredArea: Int?
    }

    private func prepareAudio(_ request: ImportRequest, in store: LibraryStore) async throws -> PreparedImport {
        let file = request.file
        let program = try await program(request)
        if let match = request.match {
            return try await known(request, match: match, program: program, in: store)
        }
        guard let program else {
            if let same = try store.importContentMatch(file.url, size: file.size, before: request.startedAt) {
                return .reuse(reuse(same, at: isManaged ? nil : location(file)))
            }
            let tags = await ImportMetadataExtractor.extractMetadata(from: file.url)
            if let similar = try similarTrack(request, title: tags.tagFields.title, artist: tags.tagFields.artist, seconds: tags.duration, in: store) {
                return .reuse(ImportReuse(assetID: similar.assetID, trackIDs: [similar.trackID], location: location(file)))
            }
            try await checkDecodable(file.url, seconds: tags.duration)
            let values = Self.values(tags.tagFields, fileName: file.url)
            let track = try await wholeTrack(values: values, seconds: tags.duration, lyricsBeside: file.url, embeddedLyrics: tags.lyrics,
                                             artwork: ImportMetadataExtractor.extractArtwork(from: file.url), in: store)
            return .media(try placed(file, tracks: [track], audio: audio(of: file.url, seconds: tags.duration), program: nil, in: store))
        }
        for track in program.tracks { try await checkDecodable(file.url, seconds: track.selection.duration, selection: track.selection) }
        let tracks = try await segmentTracks(program.tracks, of: file.url, in: store)
        return .media(try placed(file, tracks: tracks, audio: audio(of: file.url, seconds: 0), program: program, in: store))
    }

    /// The library has this file. A whole file that now reads as separate
    /// tracks, or tracks whose bounds moved, wait for approval.
    private func known(_ request: ImportRequest, match: ImportMatch, program: Program?, in store: LibraryStore) async throws -> PreparedImport {
        let file = request.file
        let place = match.reason == .location && !isManaged ? location(file) : nil
        guard let program else { return .reuse(reuse(match, at: place)) }

        let incoming = Dictionary(program.tracks.map { ($0.selection.trackNumber, $0.selection) }) { first, _ in first }
        let stored = Dictionary(match.segments.map { ($0.segment.index, $0.segment) }) { first, _ in first }
        let moved = stored.contains { index, segment in
            guard let now = incoming[index] else { return true }
            return now.start != segment.start || now.length != segment.length || now.timeScale != segment.timescale
        }
        if !match.isProgram || moved {
            guard approvedSplits.contains(match.assetID) else {
                // Only a chosen file asks. A scan that listed the folder while
                // an import was writing meets songs it took for new ones.
                guard request.isManual else { return .reuse(reuse(match, at: place)) }
                splits.add(file, match: match, tracks: program.tracks, sheet: program.sheet)
                return .skipped("waiting for split approval")
            }
            let tracks = try await segmentTracks(program.tracks, of: file.url, in: store)
            var media = try existing(match.assetID, file: file, program: program, in: store)
            media.tracks = tracks
            media.replaces = match.trackIDs
            return .media(media)
        }
        let missing = program.tracks.filter { track in
            stored[track.selection.trackNumber] == nil && (request.isManual || !match.removedSegments.contains(track.selection.trackNumber))
        }
        guard !missing.isEmpty else { return .reuse(reuse(match, at: place)) }
        let tracks = try await segmentTracks(missing, of: file.url, in: store)
        var media = try existing(match.assetID, file: file, program: program, in: store)
        media.tracks = tracks
        return .extend(media, reuse: reuse(match, at: place))
    }

    /// Adds a split to `splits` when a CUE sheet beside the file divides the
    /// song that plays all of it.
    @concurrent
    func offerSplit(of file: ScannedFile, match: ImportMatch) async throws {
        guard let program = try await program(ImportRequest(file: file, match: match, isManual: false, startedAt: 0)),
              let sheet = program.sheet, program.tracks.count > 1 else { return }
        splits.add(file, match: match, tracks: program.tracks, sheet: sheet)
    }

    private func program(_ request: ImportRequest) async throws -> Program? {
        let url = request.file.url, path = url.standardizedFileURL.path
        var result = Program(tracks: [])
        if url.pathExtension.lowercased() == "iso" {
            var area = request.match?.preferredArea
            if area == nil, let areas = try AudioDecoderFactory.open(url).info.availableAreas, areas.count > 1 {
                area = try await questions.chooseArea(for: url, among: areas)
            }
            result.tracks = try AudioProgramResolver.tracks(at: url, area: area ?? -1) ?? []
            result.preferredArea = area
        } else {
            let beside = sheets.sheets(for: url)
            let placed = await filing?.sheet(forAudioAt: path)
            var sheet = placed ?? chosenSheets[path] ?? beside.first { $0.lastPathComponent == request.match?.preferredCue }
            if sheet == nil, beside.count > 1 { sheet = try await questions.chooseSheet(for: url, among: beside) }
            sheet = sheet ?? beside.first
            result.tracks = try AudioProgramResolver.tracks(at: url, cueDescriptor: sheet, sheets: []) ?? []
            result.sheet = sheet
            if beside.count > 1 { result.preferredCue = sheet?.lastPathComponent }
        }
        return result.tracks.isEmpty ? nil : result
    }

    private func segmentTracks(_ tracks: [AudioProgramTrack], of url: URL, in store: LibraryStore) async throws -> [ImportedTrack] {
        let now = LibraryStore.nowMs()
        let embedded = await ImportMetadataExtractor.extractArtwork(from: url)
        let cover = try stage(embedded ?? ImportMetadataExtractor.extractProgramFolderArtwork(beside: url), in: store)
        var result: [ImportedTrack] = []
        for track in tracks {
            try Task.checkCancellation()
            let selection = track.selection
            let names: [(MetadataField, String?)] = [(.title, track.title), (.artist, track.artist), (.album, track.album), (.albumArtist, track.albumArtist)]
            var imported = ImportedTrack(
                segment: ImportedSegment(index: selection.trackNumber, start: selection.start, length: selection.length,
                                         timescale: selection.timeScale, area: selection.area),
                durationMs: Int64((selection.duration * 1000).rounded()),
                values: names.compactMap { field, text in Self.text(text).map { ImportedValue(field, .text($0), .embedded(at: now)) } })
            imported.artwork = cover
            imported.artworkSource = embedded == nil ? .localFile(path: nil, at: now) : .embedded(at: now)
            // Only a lyrics file named after the track: one named after the
            // whole file does not fit its parts.
            let named = url.deletingLastPathComponent().appendingPathComponent(track.title.replacingOccurrences(of: "/", with: "_"))
                .appendingPathExtension(url.pathExtension)
            if named != url, let lyrics = await LocalLyricsImporter.sidecarTTML(forAudioAt: named) {
                imported.lyrics = lyrics
                imported.lyricsSource = .localFile(path: nil, at: now)
            }
            applyOverride(to: &imported, at: now)
            result.append(imported)
        }
        return result
    }

    // MARK: Files that changed

    /// What tags can say; one that is gone from the file goes from the song.
    private static let tagFields: Set<MetadataField> = [.title, .artist, .album, .albumArtist, .musicBrainzReleaseID, .releaseYear, .compilation]

    /// The songs of a file that changed outside the app. A program's tracks
    /// keep their bounds: new ones wait for an import, which asks.
    func read(_ request: SyncReadRequest, in store: LibraryStore) async throws -> SyncReading? {
        guard let file = ScannedFile(url: request.url) else { throw CocoaError(.fileReadNoSuchFile) }
        let segments = request.tracks.compactMap { track in track.segment.map { (id: track.id, segment: $0) } }
        guard !segments.isEmpty else {
            guard let id = request.tracks.first?.id else { return nil }
            let tags = await ImportMetadataExtractor.extractMetadata(from: file.url)
            try await checkDecodable(file.url, seconds: tags.duration)
            var track = try await wholeTrack(values: Self.values(tags.tagFields, fileName: file.url), seconds: tags.duration, lyricsBeside: file.url,
                                             embeddedLyrics: tags.lyrics, artwork: ImportMetadataExtractor.extractArtwork(from: file.url), in: store)
            track.id = id
            return SyncReading(audio: audio(of: file.url, seconds: tags.duration), tracks: [track], fields: Self.tagFields)
        }
        let match = ImportMatch(assetID: request.assetID, trackIDs: request.tracks.map(\.id), preferredArea: request.preferredArea, preferredCue: request.preferredCue)
        guard let program = try await program(ImportRequest(file: file, match: match, isManual: false, startedAt: 0)) else { return nil }
        let named = program.tracks.compactMap { track -> (id: String, track: AudioProgramTrack)? in
            let now = track.selection
            return segments.first {
                $0.segment.index == now.trackNumber && $0.segment.start == now.start && $0.segment.length == now.length && $0.segment.timescale == now.timeScale
            }.map { ($0.id, track) }
        }
        var tracks = try await segmentTracks(named.map(\.track), of: file.url, in: store)
        for index in tracks.indices { tracks[index].id = named[index].id }
        return SyncReading(audio: audio(of: file.url, seconds: 0), tracks: tracks, fields: [.title, .artist, .album, .albumArtist])
    }

    // MARK: NCM

    private func prepareNCM(_ request: ImportRequest, in store: LibraryStore) async throws -> PreparedImport {
        let file = request.file
        if let match = request.match {
            if isManaged { return .reuse(reuse(match, at: nil)) }
            if let place = try playingLocation(of: match, for: file, in: store) { return .reuse(reuse(match, at: place)) }
            // The converted file is gone: choosing the NCM file again makes a new one.
            guard request.isManual else { return .reuse(reuse(match, at: nil)) }
            let output = try await StoreNCMConversion.convert(file.url, beside: questions.writableFolder(of: file.url), in: store)
            let place = try playable(output.url, from: file)
            if let operation = output.operationID { try store.finishOperation(operation) }
            return .reuse(reuse(match, at: place))
        }

        let source: URL, metadata: NCMMetadata, cover: Data?, staging: URL?
        var operation: String?
        if isManaged {
            let folder = try Self.staging(in: store)
            staging = folder
            do {
                let result = try await NCMConverter().convert(from: file.url, outputDir: folder, fetchCover: true, progressHandler: nil)
                (source, metadata, cover) = (result.audioFileURL, result.metadata, result.coverData)
            } catch {
                try? FileManager.default.removeItem(at: folder)
                throw error
            }
        } else {
            let output = try await StoreNCMConversion.convert(file.url, beside: questions.writableFolder(of: file.url), in: store)
            (source, metadata, cover, staging, operation) = (output.url, output.metadata, output.cover, nil, output.operationID)
        }
        defer { if let staging { try? FileManager.default.removeItem(at: staging) } }
        do {
            let tags = await ImportMetadataExtractor.extractMetadata(from: source)
            let seconds = tags.duration > 0 ? tags.duration : metadata.durationSeconds
            if let similar = try similarTrack(request, title: metadata.title, artist: metadata.artistName, seconds: seconds, in: store) {
                let place = try playable(source, from: file)
                if let operation { try store.finishOperation(operation) }
                return .reuse(ImportReuse(assetID: similar.assetID, trackIDs: [similar.trackID], location: place))
            }
            try await checkDecodable(source, seconds: seconds)
            // The NCM header names the song; the tags fill what it leaves out.
            var fields = tags.tagFields
            fields.title = Self.text(metadata.title) ?? fields.title
            fields.artist = Self.text(metadata.artistName) ?? fields.artist
            fields.album = Self.text(metadata.album) ?? fields.album
            let embedded = await ImportMetadataExtractor.extractArtwork(from: source)
            var track = try await wholeTrack(values: Self.values(fields, fileName: file.url), seconds: seconds, lyricsBeside: file.url,
                                             embeddedLyrics: tags.lyrics, artwork: cover ?? embedded, in: store)
            if override.artist == nil { track.credits = TrackCredit.fromNCMArtists(metadata.artist).map(\.displayName) }
            var audio = audio(of: source, seconds: seconds)
            let header = ImportAudioFile.audioProperties(fromNCM: metadata)
            audio.format = audio.format ?? header.format
            audio.codec = audio.codec ?? header.codec
            audio.bitrateKbps = audio.bitrateKbps ?? header.bitrateKbps
            let placement: ImportedPlacement = isManaged ? .managed(try store.placeManagedMedia(source))
                : .referenced(try playable(source, from: file), companions: [])
            return .media(ImportedMedia(
                placement: placement, originalFileName: file.url.lastPathComponent, audio: audio, tracks: [track],
                origin: isManaged ? (file.url.path, file.stat) : nil,
                conversion: ImportedConversion(sourcePath: file.url.path, sourceStat: file.stat,
                                               payload: isManaged ? nil : StoreNCMConversion.association(source: file.url, output: source),
                                               operationID: operation)))
        } catch {
            if let operation { store.abandonNCMOutput(operation) }
            throw error
        }
    }

    // MARK: Movies

    private func prepareVideo(_ request: ImportRequest, in store: LibraryStore) async throws -> PreparedImport {
        let file = request.file
        if let match = request.match {
            if isManaged { return .reuse(reuse(match, at: nil)) }
            if let place = try playingLocation(of: match, for: file, in: store) { return .reuse(reuse(match, at: place)) }
            guard request.isManual else { return .reuse(reuse(match, at: nil)) }
        }
        let folder = isManaged ? nil : try await questions.writableFolder(of: file.url)
        let staging = try Self.staging(in: store)
        defer { try? FileManager.default.removeItem(at: staging) }
        let token = ImportCancellationToken()
        let movie = try await withTaskCancellationHandler {
            try await VideoMusicImporter.prepare(sourceURL: file.url, outputDirectory: staging, cancellationToken: token)
        } onCancel: {
            Task { await token.requestCancel() }
        }
        let now = LibraryStore.nowMs()

        if let match = request.match, let folder {
            return .reuse(reuse(match, at: try publish(movie.audioURL, of: file, in: folder)))
        }
        let tags = await ImportMetadataExtractor.extractMetadata(from: file.url)
        let embedded = await ImportMetadataExtractor.extractArtwork(from: file.url)
        var track = try await wholeTrack(values: Self.values(tags.tagFields, fileName: file.url), seconds: movie.duration, lyricsBeside: file.url,
                                         embeddedLyrics: tags.lyrics, artwork: movie.artworkData ?? embedded, in: store)
        // The movie's own picture stays; online covers do not replace it.
        if movie.artworkData != nil { track.artworkSource = .userFile(path: file.url.path, at: now) }
        if let motion = movie.motionURL {
            let durationMs = Int64(((movie.motionDuration ?? movie.duration) * 1000).rounded())
            let hash = try store.storeMotionFile(at: motion, width: movie.width, height: movie.height, durationMs: durationMs)
            track.motion = ["square", "tall"].map { ImportedTrack.Motion(variant: $0, hash: hash, durationMs: durationMs) }
            track.motionSource = .userFile(path: file.url.path, at: now)
        }
        let audio = audio(of: movie.audioURL, seconds: movie.duration)
        let placement: ImportedPlacement = if let folder {
            .referenced(try publish(movie.audioURL, of: file, in: folder), companions: [])
        } else {
            .managed(try store.placeManagedMedia(movie.audioURL))
        }
        return .media(ImportedMedia(placement: placement, originalFileName: file.url.lastPathComponent, audio: audio, tracks: [track],
                                    origin: isManaged ? (file.url.path, file.stat) : nil))
    }

    /// Puts a movie's sound beside it. An import that stops here leaves a
    /// marked file that scans pass over and the next import replaces.
    private func publish(_ audio: URL, of file: ScannedFile, in folder: URL) throws -> ImportedLocation {
        let source = ReferencedVideoSource(path: file.url.path, fingerprint: try ReferencedFileIdentityProvider().fingerprint(for: file.url),
                                           bookmarkData: try? SystemBookmarkResolver().refreshBookmark(for: file.url))
        let output = try VideoMusicImporter.publishReferencedAudio(from: audio, beside: file.url, in: folder, source: source)
        var place = try playable(output, from: file)
        place.videoSource = String(decoding: try JSONEncoder().encode(source), as: UTF8.self)
        return place
    }

    // MARK: Placement

    private func placed(_ file: ScannedFile, tracks: [ImportedTrack], audio: ImportedAudio, program: Program?, in store: LibraryStore) throws -> ImportedMedia {
        let companions = companions(of: file.url, sheet: program?.sheet)
        let placement: ImportedPlacement = if isManaged {
            .managed(try store.placeManagedMedia(file.url, companions: companions))
        } else {
            .referenced(location(file), companions: companions.compactMap { role, url in
                companion(url, of: file, in: store).map { ImportedCompanion(role: role, location: $0) }
            })
        }
        var media = ImportedMedia(placement: placement, originalFileName: file.url.lastPathComponent, audio: audio, tracks: tracks,
                                  origin: isManaged ? (file.url.path, file.stat) : nil)
        media.preferredArea = program?.preferredArea
        media.preferredCue = program?.preferredCue
        return media
    }

    private func existing(_ asset: String, file: ScannedFile, program: Program, in store: LibraryStore) throws -> ImportedMedia {
        var media = ImportedMedia(placement: .existing(assetID: asset), originalFileName: file.url.lastPathComponent, audio: ImportedAudio(), tracks: [])
        media.preferredArea = program.preferredArea
        media.preferredCue = program.preferredCue
        let found = companions(of: file.url, sheet: program.sheet)
        if !found.isEmpty {
            if isManaged {
                try store.stageExistingCompanions(assetID: asset, companions: found)
            } else {
                let refs = found.compactMap { role, url in
                    companion(url, of: file, in: store).map { ImportedCompanion(role: role, location: $0) }
                }
                if !refs.isEmpty { store.stageExistingCompanions(assetID: asset, companions: refs) }
            }
        }
        return media
    }

    /// WavPack's correction file, and the CUE sheet when it is its own file.
    private func companions(of url: URL, sheet: URL?) -> [(role: String, url: URL)] {
        var result: [(role: String, url: URL)] = []
        if url.pathExtension.lowercased() == "wv" {
            let correction = url.deletingPathExtension().appendingPathExtension("wvc")
            if FileManager.default.isReadableFile(atPath: correction.path) { result.append(("wvc", correction)) }
        }
        if let sheet, FileManager.default.isReadableFile(atPath: sheet.path) { result.append(("cue", sheet)) }
        return result
    }

    private func location(_ file: ScannedFile) -> ImportedLocation {
        ImportedLocation(sourceID: file.sourceID, relativePath: file.sourceID == nil ? nil : file.relativePath,
                         bookmark: try? SystemBookmarkResolver().refreshBookmark(for: file.url), path: file.url.path, stat: file.stat)
    }

    /// A file beside the audio, in the same source folder when there is one.
    private func companion(_ url: URL, of file: ScannedFile, in store: LibraryStore) -> ImportedLocation? {
        guard let stat = ImportFileStat.of(url) else { return nil }
        let isInFolderSource = file.sourceID != nil && file.url.path.hasSuffix("/" + file.relativePath)
            && (file.relativePath != file.url.lastPathComponent || (try? store.syncSources().first { $0.id == file.sourceID }?.isFolder) == true)
        let folder = (file.relativePath as NSString).deletingLastPathComponent
        let relative = folder.isEmpty ? url.lastPathComponent : (folder as NSString).appendingPathComponent(url.lastPathComponent)
        return ImportedLocation(sourceID: isInFolderSource ? file.sourceID : nil,
                                relativePath: isInFolderSource ? relative : nil,
                                bookmark: try? SystemBookmarkResolver().refreshBookmark(for: url), path: url.path, stat: stat)
    }

    /// `output` plays; its place in a source is the original's.
    private func playable(_ output: URL, from file: ScannedFile) throws -> ImportedLocation {
        guard let stat = ImportFileStat.of(output) else { throw CocoaError(.fileReadNoSuchFile) }
        return ImportedLocation(sourceID: file.sourceID, relativePath: file.sourceID == nil ? nil : file.relativePath,
                                bookmark: try SystemBookmarkResolver().refreshBookmark(for: output), path: output.path, stat: stat)
    }

    /// Where the audio made from `file` is now, still on disk.
    private func playingLocation(of match: ImportMatch, for file: ScannedFile, in store: LibraryStore) throws -> ImportedLocation? {
        guard let item = try store.playbackSnapshots(Array(match.trackIDs.prefix(1))).value.first else { return nil }
        for location in item.locations where !location.isManaged {
            var candidates: [URL] = []
            if let bookmark = location.bookmark, let resolved = try? SystemBookmarkResolver().resolve(bookmark) { candidates.append(resolved.url) }
            if let path = location.lastKnownPath { candidates.append(URL(fileURLWithPath: path)) }
            for url in candidates where url.standardizedFileURL != file.url.standardizedFileURL && !url.pathComponents.contains(".Trash") {
                guard ImportFileStat.of(url) != nil else { continue }
                var place = try playable(url, from: file)
                place.videoSource = location.videoSource
                return place
            }
        }
        return nil
    }

    private static func staging(in store: LibraryStore) throws -> URL {
        let folder = store.rootURL.appendingPathComponent("Staging/convert-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    // MARK: Knowing a song

    private func reuse(_ match: ImportMatch, at place: ImportedLocation?) -> ImportReuse {
        ImportReuse(assetID: match.assetID, trackIDs: match.trackIDs, location: place)
    }

    /// v1, in place and by hand only: the same title and artist within half
    /// a second is the same recording, and the file becomes another place
    /// it plays from.
    private func similarTrack(_ request: ImportRequest, title: String?, artist: String?, seconds: Double,
                              in store: LibraryStore) throws -> (trackID: String, assetID: String)? {
        guard !isManaged, request.isManual, let title = Self.text(title), let artist = Self.text(artist) else { return nil }
        return try store.similarTracks(title: title, artist: artist, durationMs: Int64((seconds * 1000).rounded()), toleranceMs: 500,
                                       before: request.startedAt).first
    }

    // MARK: Reading

    private func wholeTrack(values: [ImportedValue], seconds: Double, lyricsBeside url: URL, embeddedLyrics: String?, artwork: Data?,
                            in store: LibraryStore) async throws -> ImportedTrack {
        let now = LibraryStore.nowMs()
        var track = ImportedTrack(durationMs: Int64((max(0, seconds.isFinite ? seconds : 0) * 1000).rounded()), values: values)
        track.artwork = try stage(artwork, in: store)
        track.artworkSource = .embedded(at: now)
        if let lyrics = await LocalLyricsImporter.sidecarTTML(forAudioAt: url) {
            track.lyrics = lyrics
            track.lyricsSource = .localFile(path: nil, at: now)
        } else if let lyrics = await LocalLyricsImporter.embeddedTTML(embeddedLyrics) {
            track.lyrics = lyrics
            track.lyricsSource = .embedded(at: now)
        }
        applyOverride(to: &track, at: now)
        try Task.checkCancellation()
        return track
    }

    private func applyOverride(to track: inout ImportedTrack, at now: Int64) {
        if let artist = override.artist {
            track.values += [ImportedValue(.artist, .text(artist), .user(at: now)), ImportedValue(.albumArtist, .text(artist), .user(at: now))]
            track.credits = nil
        }
        if let album = override.album { track.values.append(ImportedValue(.album, .text(album), .user(at: now))) }
    }

    private func stage(_ data: Data?, in store: LibraryStore) throws -> StagedArtwork? {
        guard let data, let image = ArtworkDataNormalizer.normalizedJPEGData(from: data, maxPixelSize: ArtworkDataNormalizer.importMaxPixelSize)
        else { return nil }
        return try store.stageArtwork(image, ext: TrackEditValues.imageExtension(image))
    }

    /// Tag values, then the file name where the tags say nothing: an
    /// `artist - title` name fills a file with neither tag.
    static func values(_ tags: ImportMetadataExtractor.ExtractedMetadataFields, fileName url: URL) -> [ImportedValue] {
        let now = LibraryStore.nowMs()
        let embedded = ValueSource.embedded(at: now), inferred = ValueSource.inferred(provider: "fileName", at: now)
        var values: [ImportedValue] = []
        func add(_ field: MetadataField, _ tag: String?) { if let tag = text(tag) { values.append(ImportedValue(field, .text(tag), embedded)) } }
        add(.title, tags.title)
        add(.artist, tags.artist)
        add(.album, tags.album)
        add(.albumArtist, tags.albumArtist)
        add(.musicBrainzReleaseID, tags.musicBrainzReleaseID)
        if let year = tags.releaseYear { values.append(ImportedValue(.releaseYear, .integer(Int64(year)), embedded)) }
        if let compilation = tags.compilation { values.append(ImportedValue(.compilation, .flag(compilation), embedded)) }
        if text(tags.title) == nil {
            let name = url.deletingPathExtension().lastPathComponent
            let hints = text(tags.artist) == nil ? ImportMetadataExtractor.FileNameMetadataHints.hints(from: name) : .none
            values.append(ImportedValue(.title, .text(hints.title ?? name), inferred))
            if let artist = hints.artist { values.append(ImportedValue(.artist, .text(artist), inferred)) }
        }
        return values
    }

    private static func text(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters)) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    private func audio(of url: URL, seconds: Double) -> ImportedAudio {
        guard let read = ImportAudioFile.readAudioProperties(for: url, durationSeconds: seconds) else {
            return ImportedAudio(format: url.pathExtension.uppercased())
        }
        return ImportedAudio(format: read.format, codec: read.codec, bitrateKbps: read.bitrateKbps, sampleRate: read.sampleRateHz.map(Double.init),
                             bitDepth: read.bitDepth, channels: read.channelCount, decodedSampleRate: read.decodedSampleRateHz.map(Double.init),
                             isLossless: read.isLossless)
    }

    /// A file still being copied fails once and reads a moment later.
    private func checkDecodable(_ url: URL, seconds: Double, selection: AudioMediaSelection? = nil) async throws {
        do {
            try ImportAudioFile.ensureAudioIsDecodable(url, knownDuration: seconds, selection: selection)
        } catch {
            let before = ImportAudioFile.fileState(url)
            guard await ImportAudioFile.waitForFileToSettle(url), ImportAudioFile.fileState(url) != before else { throw error }
            try ImportAudioFile.ensureAudioIsDecodable(url, knownDuration: seconds, selection: selection)
        }
    }
}

//
//  StoreFilingDesk.swift
//  kmgccc_player
//
//  Brings the files of one import into the folder the listener keeps songs
//  in (design §9.5): what goes along with each song, and what it is called
//  there. The package moves and copies, and takes back what is not imported.
//

import Foundation
import MuciAudio
import MuciFoundation
import MuciLibraryStore
import MuciLyrics
import MuciModels

/// Where the files of an import go, and whether they leave their place.
nonisolated struct StoreFilingTarget: Sendable {
    var folder: FilingFolder
    var name: String
    var isMove: Bool
}

/// One file at a time: the names in the folder and the files several songs
/// share stay consistent, and a disk copies faster in turn.
actor StoreFilingDesk {
    private nonisolated struct Shared {
        let original: URL
        let filed: FiledMedia
        let use: SharedFileUse
    }

    private let target: StoreFilingTarget
    private let sheets: CueSheetIndex
    /// Sheets chosen by hand, by the audio's path.
    private let chosenSheets: [String: URL]
    /// The chosen folders; a move takes them away once they are empty.
    private let chosenFolders: [URL]
    /// The sheet of audio in the folder, by its path there.
    private var placedSheets: [String: URL] = [:]
    /// The folder of the songs of a sheet, by the sheets that name them.
    private var programFolders: [String: String] = [:]
    private var shared: [String: Shared] = [:]
    private var covers: [String: [URL]] = [:]
    private var leftFolders: Set<URL> = []

    init(target: StoreFilingTarget, sheets: CueSheetIndex, chosenSheets: [String: URL] = [:], chosenFolders: [URL] = []) {
        self.target = target
        self.sheets = sheets
        self.chosenSheets = chosenSheets
        self.chosenFolders = chosenFolders
    }

    func sheet(forAudioAt path: String) -> URL? { placedSheets[path] }

    // MARK: One file

    func file(_ request: ImportRequest, in store: LibraryStore) throws -> ImportFiling {
        var request = request
        let file = request.file
        // A folder source already keeps it.
        guard file.sourceID == nil else { return .inPlace }
        try Task.checkCancellation()
        let isConverted = Self.isConverted(file.url)
        let named = isConverted ? [] : chosenSheets[file.url.standardizedFileURL.path].map { [$0] } ?? sheets.sheets(for: file.url)
        if request.match == nil, !isConverted, named.isEmpty {
            request.match = try store.importContentMatch(file.url, size: file.size, before: request.startedAt)
        }
        var subject: FilingSubject?
        if let match = request.match {
            subject = try store.filingSubject(match, at: file)
            guard subject != nil else { return .done(.reuse(ImportReuse(assetID: match.assetID, trackIDs: match.trackIDs)), nil) }
        }

        // A song made from an NCM file or a movie goes with it.
        let own = request.match?.reason == .content ? nil : subject
        let main = isConverted ? file.url : own?.original ?? file.url
        let output = (isConverted || own?.original != nil) ? own?.file : nil
        let playing = output.flatMap { $0.standardizedFileURL != main.standardizedFileURL && ImportFileStat.of($0) != nil ? $0 : nil }

        var folder = Self.visible((file.relativePath as NSString).deletingLastPathComponent)
        let isProgram = !named.isEmpty && main == file.url
        var placedSheet: URL?
        if isProgram {
            let (base, path) = try programFolder(for: file, sheets: named)
            folder = Self.join(base, (path as NSString).deletingLastPathComponent)
            let songs = named.flatMap { Self.audio(namedBy: $0) }.map { Self.join(base, $0) }
            for sheet in named {
                let placed = try share(sheet, in: base, songs: songs, store: store)
                if named.count == 1 { placedSheet = placed?.url }
            }
            for lyrics in Self.trackLyrics(for: file.url, sheet: named.count == 1 ? named[0] : nil) {
                _ = try share(lyrics, in: folder, songs: songs, store: store)
            }
        }
        if !folder.isEmpty {
            for cover in covers(beside: main) { _ = try share(cover, in: folder, songs: nil, store: store) }
        }

        var group = FilingGroup(folder: folder, files: [main], keepsNames: isProgram)
        let along = Self.companions(of: main)
        group.files += along
        if Self.hasNamesake(main, besides: playing) { group.copied = Set(along.filter { $0.pathExtension.lowercased() != "wvc" }) }
        var groups = [group]
        let isMovie = AudioFormatSupport.isVideoContainer(main)
        if let playing {
            groups.append(FilingGroup(folder: isMovie ? folder : Self.join(folder, StoreNCMConversion.folderName), files: [playing]))
        }
        let marker = playing.flatMap { isMovie ? nil : NCMGeneratedOutputMarkerStore.record(forOutputPath: $0) }
        var filed = try store.placeFiled(groups, in: target.folder, isMove: target.isMove, song: subject?.match.assetID)
        do {
            guard let placed = filed.file(from: main) else { throw CocoaError(.fileReadNoSuchFile) }
            let scanned = filed.scanned(placed)
            if let placedSheet { placedSheets[scanned.url.standardizedFileURL.path] = placedSheet }
            if let subject {
                if let playing, let sound = filed.file(from: playing) {
                    filed.song = FiledSong(locationID: subject.locationID, trackIDs: subject.match.trackIDs,
                                           place: try Self.place(sound, madeFrom: scanned, isMovie: isMovie, marker: marker),
                                           converted: isMovie ? nil : (scanned.url.path, scanned.stat))
                } else {
                    if subject.videoSource != nil, !isConverted { VideoMusicImporter.unmarkGeneratedAudio(scanned.url) }
                    filed.song = FiledSong(locationID: subject.locationID, trackIDs: subject.match.trackIDs, place: Self.location(scanned),
                                           companions: Self.companions(of: filed, sheet: placedSheet),
                                           converted: isConverted && !isMovie ? (scanned.url.path, scanned.stat) : nil)
                }
            } else if placed.wasThere {
                request.match = try store.importMatch(at: scanned)
            }
            if target.isMove { leftFolders.insert(main.deletingLastPathComponent().standardizedFileURL) }
            if let subject, playing != nil {
                return .done(.reuse(ImportReuse(assetID: subject.match.assetID, trackIDs: subject.match.trackIDs)), filed)
            }
            request.file = scanned
            return .filed(request: request, filed)
        } catch {
            store.undoFiling(filed)
            throw error
        }
    }

    // MARK: The end of the import

    /// Decides about files several songs use, and takes emptied folders
    /// away. Returns how many originals could not be moved.
    func finish(in store: LibraryStore) -> Int {
        var kept = 0
        for entry in shared.values {
            guard let isUsed = try? store.settleSharedFile(entry.filed, use: entry.use), isUsed, target.isMove,
                  !Self.isNeeded(entry.original), let file = entry.filed.files.first else { continue }
            leftFolders.insert(entry.original.deletingLastPathComponent().standardizedFileURL)
            if !store.trashOriginal(file) { kept += 1 }
        }
        shared.removeAll()
        for folder in leftFolders.sorted(by: { $0.path.count > $1.path.count }) { removeEmptied(folder) }
        leftFolders.removeAll()
        return kept
    }

    /// Only inside what was chosen: the folder of a single file stays.
    private func removeEmptied(_ folder: URL) {
        var folder = folder
        while chosenFolders.contains(where: { folder.path == $0.path || folder.path.hasPrefix($0.path + "/") }) {
            guard let left = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
            if left == [".DS_Store"] { try? FileManager.default.removeItem(at: folder.appendingPathComponent(".DS_Store")) }
            guard rmdir(folder.path) == 0 else { return }
            folder.deleteLastPathComponent()
        }
    }

    /// Audio that uses the file is still beside it.
    private static func isNeeded(_ file: URL) -> Bool {
        if file.pathExtension.lowercased() == "cue" {
            return AudioProgramResolver.namedAudio(inSheetAt: file)?.contains { FileManager.default.fileExists(atPath: $0.path) } ?? true
        }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path) else { return true }
        return names.contains { !$0.hasPrefix(".") && isAudio(($0 as NSString).pathExtension) }
    }

    // MARK: Files several songs use

    /// A copy in the folder, made for the first song that needs it. Nil: a
    /// different file has the name there, and stays.
    private func share(_ file: URL, in folder: String, songs: [String]?, store: LibraryStore) throws -> FiledMedia.File? {
        let key = file.path + "\n" + folder
        if let known = shared[key] { return known.filed.files.first }
        let use = SharedFileUse(sourceID: target.folder.sourceID, songs: songs, folder: folder)
        do {
            let filed = try store.placeShared(file, at: folder, in: target.folder, use: use)
            shared[key] = Shared(original: file, filed: filed, use: use)
            sheets.forget(folder: target.folder.root.appendingPathComponent(folder))
            return filed.files.first
        } catch FilingError.nameTaken {
            return nil
        }
    }

    private func covers(beside url: URL) -> [URL] {
        let folder = url.deletingLastPathComponent()
        if let known = covers[folder.path] { return known }
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let found = files.filter { ImportMetadataExtractor.programFolderArtworkNames.contains($0.lastPathComponent.lowercased()) }
        covers[folder.path] = found
        return found
    }

    // MARK: Songs of a CUE sheet

    /// The sheet names its audio, so none of it can be renamed: the whole
    /// folder gets a number when one of the names is taken. Returns that
    /// folder and the file's path in it.
    private func programFolder(for file: ScannedFile, sheets: [URL]) throws -> (folder: String, path: String) {
        let home = sheets[0].deletingLastPathComponent().standardizedFileURL.path + "/"
        guard file.url.standardizedFileURL.path.hasPrefix(home) else { throw StoreImportError.sheetElsewhere }
        let path = String(file.url.standardizedFileURL.path.dropFirst(home.count))
        let key = sheets.map(\.path).joined(separator: "\n")
        if let known = programFolders[key] { return (known, path) }
        // Chosen on its own, the program gets a folder named after the sheet.
        let wanted = file.relativePath.hasSuffix("/" + path)
            ? Self.visible(String(file.relativePath.dropLast(path.count + 1)))
            : Self.visible(sheets[0].deletingPathExtension().lastPathComponent)
        let files = Set(sheets.map(\.lastPathComponent) + sheets.flatMap(Self.audio(namedBy:)))
            .map { (path: $0, url: URL(fileURLWithPath: home + $0)) }
            .filter { FileManager.default.fileExists(atPath: $0.url.path) }
        for number in 1...1_000 {
            let folder = number == 1 ? wanted : "\(wanted) \(number)"
            let place = target.folder.root.appendingPathComponent(folder)
            let isFree = files.allSatisfy { file in
                let there = place.appendingPathComponent(file.path)
                return !FileManager.default.fileExists(atPath: there.path) || LibraryStore.isSameContent(file.url, there)
            }
            guard isFree else { continue }
            programFolders[key] = folder
            return (folder, path)
        }
        throw FilingError.nameTaken(sheets[0].lastPathComponent)
    }

    /// Below the sheet's own folder.
    private static func audio(namedBy sheet: URL) -> [String] {
        let home = sheet.deletingLastPathComponent().standardizedFileURL.path + "/"
        return (AudioProgramResolver.namedAudio(inSheetAt: sheet) ?? []).compactMap { url in
            url.path.hasPrefix(home) ? String(url.path.dropFirst(home.count)) : nil
        }
    }

    /// Lyrics named after the tracks of a sheet.
    private static func trackLyrics(for audio: URL, sheet: URL?) -> [URL] {
        guard let sheet, let tracks = try? AudioProgramResolver.tracks(at: audio, cueDescriptor: sheet, sheets: []) else { return [] }
        return tracks.compactMap { track in
            let name = track.title.replacingOccurrences(of: "/", with: "_")
            guard !name.isEmpty, name != audio.deletingPathExtension().lastPathComponent else { return nil }
            return lyrics(of: audio.deletingLastPathComponent().appendingPathComponent(name))
        }
    }

    // MARK: Files of one song

    /// Same-name lyrics, and the correction file of a WavPack file.
    private static func companions(of file: URL) -> [URL] {
        let base = file.deletingPathExtension()
        var result = [lyrics(of: base)].compactMap { $0 }
        if file.pathExtension.lowercased() == "wv" {
            let correction = base.appendingPathExtension("wvc")
            if FileManager.default.fileExists(atPath: correction.path) { result.append(correction) }
        }
        return result
    }

    /// The one the import reads.
    private static func lyrics(of base: URL) -> URL? {
        LocalLyricsImporter.sidecarFileExtensions.lazy
            .flatMap { [$0, $0.uppercased()] }
            .map { base.appendingPathExtension($0) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Another song has the same name in another format, and uses the same lyrics.
    private static func hasNamesake(_ file: URL, besides other: URL?) -> Bool {
        let base = file.deletingPathExtension(), own = file.pathExtension.lowercased()
        return AudioFormatSupport.importableExtensions.contains { ext in
            guard ext != own, ext != "cue" else { return false }
            let candidate = base.appendingPathExtension(ext)
            return candidate.path != other?.path && FileManager.default.fileExists(atPath: candidate.path)
        }
    }

    private static func isConverted(_ url: URL) -> Bool { url.pathExtension.lowercased() == "ncm" || AudioFormatSupport.isVideoContainer(url) }

    private static func isAudio(_ ext: String) -> Bool {
        let ext = ext.lowercased()
        return ext != "cue" && AudioFormatSupport.importableExtensions.contains(ext)
    }

    // MARK: Places

    /// Scans pass hidden folders over.
    static func visible(_ path: String) -> String {
        path.split(separator: "/").map { $0.drop { $0 == "." } }.filter { !$0.isEmpty }.joined(separator: "/")
    }

    private static func join(_ folder: String, _ path: String) -> String {
        folder.isEmpty ? path : path.isEmpty ? folder : folder + "/" + path
    }

    private static func bookmark(_ url: URL) -> Data? { try? SystemBookmarkResolver().refreshBookmark(for: url) }

    private static func location(_ file: ScannedFile) -> ImportedLocation {
        ImportedLocation(sourceID: file.sourceID, relativePath: file.relativePath, bookmark: bookmark(file.url), path: file.url.path, stat: file.stat)
    }

    private static func companions(of filed: FiledMedia, sheet: URL?) -> [ImportedCompanion] {
        var files: [(role: String, url: URL)] = filed.files.filter { $0.url.pathExtension.lowercased() == "wvc" }.map { ("wvc", $0.url) }
        if let sheet { files.append(("cue", sheet)) }
        let root = filed.folder.root.path + "/"
        return files.compactMap { role, url in
            guard let stat = ImportFileStat.of(url), url.path.hasPrefix(root) else { return nil }
            return ImportedCompanion(role: role, location: ImportedLocation(
                sourceID: filed.folder.sourceID, relativePath: String(url.path.dropFirst(root.count)), bookmark: bookmark(url), path: url.path, stat: stat))
        }
    }

    /// The song plays `sound` and keeps the place of the original, which the
    /// marks scans go by name from now on.
    private static func place(_ sound: FiledMedia.File, madeFrom original: ScannedFile, isMovie: Bool,
                              marker: NCMGeneratedOutputRecord?) throws -> ImportedLocation {
        var place = ImportedLocation(sourceID: original.sourceID, relativePath: original.relativePath, bookmark: bookmark(sound.url),
                                     path: sound.url.path, stat: sound.stat)
        if isMovie {
            let source = ReferencedVideoSource(path: original.url.path, fingerprint: try ReferencedFileIdentityProvider().fingerprint(for: original.url),
                                               bookmarkData: bookmark(original.url))
            try VideoMusicImporter.markGeneratedAudio(sound.url, source: source)
            place.videoSource = String(decoding: try JSONEncoder().encode(source), as: UTF8.self)
        } else {
            try StoreNCMConversion.mark(sound.url, madeFrom: original.url, like: marker)
        }
        return place
    }
}

import AppKit
import AVFoundation
import CommonCrypto
import CoreMedia
import XCTest
@testable import kmgccc_player
@testable import MuciFoundation
@testable import MuciPlayer

/// Reading tags and names from files being imported.
final class ImportMetadataTests: XCTestCase {
    func testMusicBrainzReleaseIDParsesAlbumAndReleaseDescriptions() async {
        let mbid = "4d1c8a54-9f61-4e0b-9d5f-3f7c2b1a0e99"
        let inlineAlbum = await ImportMetadataExtractor.musicBrainzReleaseID(in: [
            id3Item(key: "TXXX", value: "MusicBrainz Album Id \(mbid)"),
        ])
        XCTAssertEqual(inlineAlbum, mbid, "inline album-id variant")
        let inlineLowercase = await ImportMetadataExtractor.musicBrainzReleaseID(in: [
            id3Item(key: "TXXX", value: "musicbrainz release id \(mbid) extra"),
        ])
        XCTAssertEqual(inlineLowercase, mbid, "lowercase release-id variant")
        let keyedFrame = await ImportMetadataExtractor.musicBrainzReleaseID(in: [
            txxxItem(description: "MusicBrainz Release Id", value: mbid),
        ])
        XCTAssertEqual(keyedFrame, mbid, "keyed TXXX frame variant")
        let iTunesFreeform = await ImportMetadataExtractor.musicBrainzReleaseID(in: [
            id3Item(
                key: "----:com.apple.iTunes:MusicBrainz Album Id",
                value: mbid,
                keySpace: AVMetadataKeySpace("its").rawValue
            ),
        ])
        XCTAssertEqual(iTunesFreeform, mbid, "iTunes freeform variant")
    }

    func testMusicBrainzReleaseIDIgnoresNoiseAndNonUUIDValues() async {
        let empty = await ImportMetadataExtractor.musicBrainzReleaseID(in: [])
        XCTAssertNil(empty)
        let noise = await ImportMetadataExtractor.musicBrainzReleaseID(in: [
            id3Item(key: "TXXX", value: "hello world"),
        ])
        XCTAssertNil(noise)
        let markerWithoutUUID = await ImportMetadataExtractor.musicBrainzReleaseID(in: [
            id3Item(key: "TXXX", value: "MusicBrainz but not an identifier"),
        ])
        XCTAssertNil(markerWithoutUUID)
        let wrongFrame = await ImportMetadataExtractor.musicBrainzReleaseID(in: [
            id3Item(key: "TIT2", value: "MusicBrainz 4d1c8a54-9f61-4e0b-9d5f-3f7c2b1a0e99"),
        ])
        XCTAssertNil(wrongFrame)
    }

    func testCompilationFlagReadsTCMPAndCPIL() async {
        let tcmpOne = await ImportMetadataExtractor.compilationFlag(in: [id3Item(key: "TCMP", value: "1")])
        XCTAssertEqual(tcmpOne, true)
        let tcmpZero = await ImportMetadataExtractor.compilationFlag(in: [id3Item(key: "TCMP", value: "0")])
        XCTAssertEqual(tcmpZero, false)
        let cpilTrue = await ImportMetadataExtractor.compilationFlag(in: [
            id3Item(key: "CPIL", number: 1, keySpace: AVMetadataKeySpace("its").rawValue),
        ])
        XCTAssertEqual(cpilTrue, true)
        let absent = await ImportMetadataExtractor.compilationFlag(in: [])
        XCTAssertNil(absent)
        let blank = await ImportMetadataExtractor.compilationFlag(in: [id3Item(key: "TCMP", value: "")])
        XCTAssertNil(blank)
    }

    func testReleaseYearParsesTYERAndTDRCAndDayKeys() async {
        let tyer = await ImportMetadataExtractor.releaseYear(in: [id3Item(key: "TYER", value: "1998")])
        XCTAssertEqual(tyer, 1998)
        let tdrc = await ImportMetadataExtractor.releaseYear(in: [id3Item(key: "TDRC", value: "2024-03-01")])
        XCTAssertEqual(tdrc, 2024)
        let dayBare = await ImportMetadataExtractor.releaseYear(in: [
            id3Item(key: "©day", value: "2024", keySpace: AVMetadataKeySpace("its").rawValue),
        ])
        XCTAssertEqual(dayBare, 2024)
        let dayISO = await ImportMetadataExtractor.releaseYear(in: [
            id3Item(key: "day", value: "2019-11-08T00:00:00Z", keySpace: AVMetadataKeySpace("its").rawValue),
        ])
        XCTAssertEqual(dayISO, 2019)
        let absent = await ImportMetadataExtractor.releaseYear(in: [])
        XCTAssertNil(absent)
        let garbage = await ImportMetadataExtractor.releaseYear(in: [id3Item(key: "TYER", value: "garbage")])
        XCTAssertNil(garbage)
    }

    func testAIFFTagPaddingIsRemovedBeforeMatchingAndSnapshots() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("staging"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("tags.aiff")
        try autoreleasepool {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 441))
            buffer.frameLength = 441
            buffer.floatChannelData?[0].initialize(repeating: 0, count: 441)
            try file.write(from: buffer)
        }
        var data = try Data(contentsOf: url)
        for (chunk, value) in [("NAME", "Padded title\0"), ("AUTH", "Padded artist\0")] {
            let text = Data(value.utf8)
            data.append(Data(chunk.utf8))
            var length = UInt32(text.count).bigEndian
            withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
            data.append(text)
            if text.count % 2 != 0 { data.append(0) }
        }
        var formLength = UInt32(data.count - 8).bigEndian
        withUnsafeBytes(of: &formLength) { data.replaceSubrange(4..<8, with: $0) }
        try data.write(to: url)
        let metadata = await ImportMetadataExtractor.extractMetadata(from: url)
        XCTAssertEqual(metadata.tagFields.title, "Padded title")
        XCTAssertEqual(metadata.tagFields.artist, "Padded artist")
    }

    private func id3Item(
        key: String,
        value: String? = nil,
        number: NSNumber? = nil,
        keySpace: String = AVMetadataKeySpace("id3").rawValue
    ) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.identifier = AVMetadataIdentifier("\(keySpace)/\(key)")
        item.keySpace = AVMetadataKeySpace(keySpace)
        item.key = key as NSString
        if let value { item.value = value as NSString }
        if let number { item.value = number }
        return item
    }

    private func txxxItem(description: String, value: String) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.keySpace = AVMetadataKeySpace("id3")
        item.key = "TXXX:\(description)" as NSString
        item.value = value as NSString
        return item
    }
}

final class ImportFileNameHintsTests: XCTestCase {
    private typealias Hints = ImportMetadataExtractor.FileNameMetadataHints

    func testSplitsArtistAndTitle() {
        let hints = Hints.hints(from: "福梦 - 背叛")
        XCTAssertEqual(hints.artist, "福梦")
        XCTAssertEqual(hints.title, "背叛")
    }

    func testKeepsEverythingAfterTheFirstSeparator() {
        let hints = Hints.hints(from: "A - B - C")
        XCTAssertEqual(hints.artist, "A")
        XCTAssertEqual(hints.title, "B - C")
    }

    func testSplitsJoinedArtistCredits() {
        let hints = Hints.hints(from: "福梦, CVLTE - 3MPTY")
        XCTAssertEqual(hints.artist, "福梦, CVLTE")
        XCTAssertEqual(hints.title, "3MPTY")
    }

    func testSplitsEnDash() {
        let hints = Hints.hints(from: "司南 – 天空")
        XCTAssertEqual(hints.artist, "司南")
        XCTAssertEqual(hints.title, "天空")
    }

    func testDoesNotReadTrackNumbersAsArtists() {
        XCTAssertEqual(Hints.hints(from: "01 - Intro"), .none)
        XCTAssertEqual(Hints.hints(from: "2019 - Live"), .none)
    }

    func testDoesNotSplitNamesWithoutBothSides() {
        XCTAssertEqual(Hints.hints(from: "背叛"), .none)
        XCTAssertEqual(Hints.hints(from: " - orphan"), .none)
    }
}

final class ImportVideoTests: XCTestCase {
    func testVideoWithoutAudioFailsWithoutStagedProducts() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("staging"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try await writeVideo(in: folder, withAudio: false)
        do {
            _ = try await VideoMusicImporter.prepare(
                sourceURL: source, outputDirectory: folder.appendingPathComponent("staging"),
                cancellationToken: ImportCancellationToken()
            )
            XCTFail("A silent movie must not become an unplayable song")
        } catch VideoMusicImportError.noAudio {}
        let staged = try FileManager.default.contentsOfDirectory(
            at: folder.appendingPathComponent("staging"),
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        XCTAssertTrue(staged.isEmpty)
    }

    func testAudioOnlyMP4BecomesM4AWithoutMotionArtwork() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("staging"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let wav = try writeWAV(named: "source.wav", in: folder)
        let source = folder.appendingPathComponent("audio-only.mp4")
        let export = try XCTUnwrap(AVAssetExportSession(asset: AVURLAsset(url: wav), presetName: AVAssetExportPresetAppleM4A))
        try await export.export(to: source, as: .m4a)
        let product = try await VideoMusicImporter.prepare(
            sourceURL: source, outputDirectory: folder.appendingPathComponent("staging"),
            cancellationToken: ImportCancellationToken()
        )
        XCTAssertGreaterThan(try AVAudioFile(forReading: product.audioURL).length, 0)
        XCTAssertNil(product.motionURL)
        XCTAssertNil(product.artworkData)
    }

    private func writeWAV(named fileName: String, in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent(fileName)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let audioFile = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_410))
        buffer.frameLength = 4_410
        try audioFile.write(from: buffer)
        return url
    }

    /// MP4 exercises AAC extraction; PCM-in-MOV exercises the encoder fallback.
    /// Both carry a rotated H.264 picture without checked-in media files.
    private func writeVideo(in directory: URL, withAudio: Bool, fileType: AVFileType = .mp4) async throws -> URL {
        let frames = directory.appendingPathComponent("frames-\(UUID().uuidString).mov")
        let writer = try AVAssetWriter(outputURL: frames, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 32, AVVideoHeightKey: 16
        ])
        input.transform = CGAffineTransform(rotationAngle: .pi / 2)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        var optionalPixel: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 32, 16, kCVPixelFormatType_32ARGB, nil, &optionalPixel), kCVReturnSuccess)
        let pixel = try XCTUnwrap(optionalPixel)
        CVPixelBufferLockBaseAddress(pixel, [])
        let pixels = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixel))
        memset(pixels, 128, CVPixelBufferGetDataSize(pixel))
        CVPixelBufferUnlockBaseAddress(pixel, [])
        for frame in 0..<3 {
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertTrue(adaptor.append(pixel, withPresentationTime: CMTime(value: Int64(frame), timescale: 30)))
        }
        writer.endSession(atSourceTime: CMTime(value: 3, timescale: 30))
        input.markAsFinished()
        await withCheckedContinuation { continuation in
            writer.finishWriting { continuation.resume() }
        }
        XCTAssertEqual(writer.status, .completed)
        guard withAudio else { return frames }
        let wav = try writeWAV(named: "sound-\(UUID().uuidString).wav", in: directory)
        let movie = AVURLAsset(url: frames)
        let audio = AVURLAsset(url: wav)
        let sourceVideoTracks = try await movie.loadTracks(withMediaType: .video)
        let sourceAudioTracks = try await audio.loadTracks(withMediaType: .audio)
        let sourceVideo = try XCTUnwrap(sourceVideoTracks.first)
        let sourceAudio = try XCTUnwrap(sourceAudioTracks.first)
        let composition = AVMutableComposition()
        let video = try XCTUnwrap(composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid))
        let sound = try XCTUnwrap(composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid))
        try video.insertTimeRange(try await sourceVideo.load(.timeRange), of: sourceVideo, at: .zero)
        video.preferredTransform = try await sourceVideo.load(.preferredTransform)
        try sound.insertTimeRange(try await sourceAudio.load(.timeRange), of: sourceAudio, at: .zero)
        let ext = fileType == .mov ? "mov" : "mp4"
        let url = directory.appendingPathComponent("song-\(UUID().uuidString).\(ext)")
        let preset = fileType == .mov ? AVAssetExportPresetPassthrough : AVAssetExportPresetHighestQuality
        let export = try XCTUnwrap(AVAssetExportSession(asset: composition, presetName: preset))
        try await export.export(to: url, as: fileType)
        return url
    }
}

@MainActor
final class ImportSelectionScopeTests: XCTestCase {
    func testSecurityScopesGroupSiblingAndNestedFilesAndRetainResolver() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("staging"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let music = folder.appendingPathComponent("Music", isDirectory: true)
        let albums = music.appendingPathComponent("Albums", isDirectory: true)
        let other = folder.appendingPathComponent("Other", isDirectory: true)
        try FileManager.default.createDirectory(at: albums, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let first = music.appendingPathComponent("first.mp3")
        let second = music.appendingPathComponent("second.mp3")
        let nested = albums.appendingPathComponent("nested.mp3")
        let separate = other.appendingPathComponent("separate.mp3")
        for file in [first, second, nested, separate] {
            try Data("audio".utf8).write(to: file)
        }

        let roots = SecurityScopeAuthorization.groupedRoots(for: [first, second, nested, separate])
        XCTAssertEqual(
            roots.map(SecurityScopeAuthorization.canonicalPath),
            [music, other].map(SecurityScopeAuthorization.canonicalPath)
        )

        let resolver = CountingScopeBookmarkResolver()
        let selection = LibraryInitialImportSelection(
            urls: [first, second, nested],
            bookmarkResolver: resolver
        )
        XCTAssertEqual(resolver.startedPaths, [music.path])

        let retained = selection.retainedCopy()
        XCTAssertEqual(resolver.startedPaths, [music.path, music.path])
        selection.release()
        retained.release()
        XCTAssertEqual(resolver.stoppedPaths, [music.path, music.path])
    }

    func testInitialSelectionDoesNotRetryDeniedParentOncePerFile() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("staging"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let music = folder.appendingPathComponent("Music", isDirectory: true)
        try FileManager.default.createDirectory(at: music, withIntermediateDirectories: true)
        let first = music.appendingPathComponent("first.mp3")
        let second = music.appendingPathComponent("second.mp3")
        try Data("audio-one".utf8).write(to: first)
        try Data("audio-two".utf8).write(to: second)

        let resolver = CountingScopeBookmarkResolver()
        resolver.startResult = false
        let selection = LibraryInitialImportSelection(
            urls: [first, second],
            bookmarkResolver: resolver
        )

        XCTAssertEqual(resolver.startedPaths, [music.path])
        selection.release()
        XCTAssertTrue(resolver.stoppedPaths.isEmpty)
    }
}

/// The marker file beside converted NCM songs, and telling files apart.
final class ImportFileIdentityTests: XCTestCase {
    func testCorruptOutputMarkerIsNotOverwritten() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent(NCMGeneratedOutputMarkerStore.fileName)
        let original = Data("corrupt marker".utf8)
        try original.write(to: url)
        let fingerprint = ReferencedFileFingerprint(fileSize: 12, modifiedAt: 1)
        let record = NCMGeneratedOutputRecord(
            operationID: UUID(), sourcePath: "/source.ncm", sourceFingerprint: fingerprint,
            outputPath: "/output.mp3", outputFingerprint: fingerprint, format: .mp3,
            metadata: NCMMetadata(musicName: "Song", artist: [], album: "Album", albumPic: "", format: "mp3", bitrate: 0, duration: 0),
            createdAt: Date(), updatedAt: Date()
        )
        XCTAssertThrowsError(try NCMGeneratedOutputMarkerStore.upsert(record, in: root))
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testMarkerPathThatIsDirectoryIsNotTreatedAsMissing() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appendingPathComponent(NCMGeneratedOutputMarkerStore.fileName, isDirectory: true)
        try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: false)
        XCTAssertThrowsError(try NCMGeneratedOutputMarkerStore.load(in: root))
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
    }

    func testAnUntouchedFileIsUnchangedAndAnEditedOneIsNot() {
        let identity = ReferencedFileIdentity(volumeUUID: "volume", resourceIdentifierArchive: Data([1]))
        let first = ReferencedFileFingerprint(identity: identity, fileSize: 10, modifiedAt: 1_700_000_000)
        // Epoch conversions may differ by one ULP for the same file.
        XCTAssertTrue(first.isUnchanged(from: .init(identity: identity, fileSize: 10, modifiedAt: (1_700_000_000 as Double).nextUp)))
        let edited = ReferencedFileFingerprint(identity: identity, fileSize: 12, modifiedAt: 1_700_000_060)
        XCTAssertFalse(first.isUnchanged(from: edited))
        XCTAssertTrue(first.isSameFile(as: edited))
    }

    func testWithoutAUsableIdentitySizeAndTimeDecide() {
        let plain = ReferencedFileFingerprint(fileSize: 10, modifiedAt: 5)
        XCTAssertTrue(plain.isSameFile(as: .init(fileSize: 10, modifiedAt: 5)))
        XCTAssertFalse(plain.isSameFile(as: .init(fileSize: 11, modifiedAt: 5)))
        let known = ReferencedFileFingerprint(
            identity: .init(volumeUUID: "volume", resourceIdentifierArchive: Data([1])), fileSize: 10, modifiedAt: 5)
        XCTAssertFalse(plain.isSameFile(as: known))
        XCTAssertFalse(plain.isUnchanged(from: known))
    }
}

private final class CountingScopeBookmarkResolver: kmgccc_player.BookmarkResolving, @unchecked Sendable {
    private(set) var startedPaths: [String] = []
    private(set) var stoppedPaths: [String] = []
    var startResult = true

    func resolve(_ data: Data) throws -> (url: URL, isStale: Bool) {
        (URL(fileURLWithPath: String(decoding: data, as: UTF8.self)), false)
    }

    func refreshBookmark(for url: URL) throws -> Data { Data(url.path.utf8) }

    func startAccessing(_ url: URL) -> Bool {
        startedPaths.append(url.standardizedFileURL.path)
        return startResult
    }

    func stopAccessing(_ url: URL) {
        stoppedPaths.append(url.standardizedFileURL.path)
    }
}

/// Builds an encrypted NCM file around real audio.
enum SyntheticNCM {
    /// With `audio`, a whole file the converter can decrypt.
    static func make(metadata: NCMMetadata, audio: Data? = nil) throws -> Data {
        let coreKey = Data([
            0x68, 0x7A, 0x48, 0x52, 0x41, 0x6D, 0x73, 0x6F,
            0x35, 0x6B, 0x49, 0x6E, 0x62, 0x61, 0x78, 0x57
        ])
        let modifyKey = Data([
            0x23, 0x31, 0x34, 0x6C, 0x6A, 0x6B, 0x5F, 0x21,
            0x5C, 0x5D, 0x26, 0x30, 0x55, 0x3C, 0x27, 0x28
        ])
        let encryptedKey = try aesECBEncrypt(
            Data("synthetic-ncm-key-data".utf8),
            key: coreKey
        ).map { $0 ^ 0x64 }
        let metadataJSON = try JSONEncoder().encode(metadata)
        let encryptedMetadata = try aesECBEncrypt(
            Data("music:".utf8) + metadataJSON,
            key: modifyKey
        )
        let encodedMetadata = Data("163 key(Don't modify):".utf8)
            + encryptedMetadata.base64EncodedData()
        let metadataBody = encodedMetadata.map { $0 ^ 0x63 }

        var result = Data("CTENFDAM".utf8)
        result.append(contentsOf: [0, 0])
        appendUInt32LE(encryptedKey.count, to: &result)
        result.append(contentsOf: encryptedKey)
        appendUInt32LE(metadataBody.count, to: &result)
        result.append(contentsOf: metadataBody)
        guard let audio else { return result }
        // No embedded cover: a gap and two zero lengths.
        result.append(contentsOf: [UInt8](repeating: 0, count: 13))
        let key = Array("synthetic-ncm-key-data".utf8.dropFirst(17))
        var box = (0...255).map { UInt8($0) }
        var last: UInt8 = 0
        for i in 0..<256 {
            let swap = box[i]
            last = swap &+ last &+ key[i % key.count]
            box[i] = box[Int(last)]
            box[Int(last)] = swap
        }
        result.append(contentsOf: audio.enumerated().map { offset, byte in
            let j = ((offset % 0x8000) + 1) & 0xFF
            let first = Int(box[j])
            return byte ^ box[(first + Int(box[(first + j) & 0xFF])) & 0xFF]
        })
        return result
    }

    private static func aesECBEncrypt(_ data: Data, key: Data) throws -> Data {
        var output = [UInt8](repeating: 0, count: data.count + kCCBlockSizeAES128)
        var outputLength: size_t = 0
        let keyBytes = Array(key)
        let dataBytes = Array(data)
        let status = keyBytes.withUnsafeBufferPointer { keyPointer in
            dataBytes.withUnsafeBufferPointer { dataPointer in
                CCCrypt(
                    CCOperation(kCCEncrypt),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCOptions(kCCOptionECBMode | kCCOptionPKCS7Padding),
                    keyPointer.baseAddress,
                    keyBytes.count,
                    nil,
                    dataPointer.baseAddress,
                    dataBytes.count,
                    &output,
                    output.count,
                    &outputLength
                )
            }
        }
        guard status == kCCSuccess else { throw CocoaError(.fileWriteUnknown) }
        return Data(output.prefix(Int(outputLength)))
    }

    private static func appendUInt32LE(_ value: Int, to data: inout Data) {
        var littleEndian = UInt32(value).littleEndian
        withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
    }
}

import AppKit
import AVFoundation
import XCTest
@testable import kmgccc_player
@testable import MuciAudio
@testable import MuciPlayer

final class AudioProgramSupportTests: XCTestCase {
    func testCueCreatesSeventeenIndependentRangesAndCredits() throws {
        let fixture = try Fixture(seconds: 17)
        defer { fixture.remove() }
        let cue = "TITLE \"合辑\"\nPERFORMER \"群星\"\nFILE \"album.wav\" WAVE\n" + (1...17).map { number in
            "TRACK \(String(format: "%02d", number)) AUDIO\nTITLE \"歌曲\(number)\"\nPERFORMER \"歌手\(number)\"\nINDEX 01 00:\(String(format: "%02d", number - 1)):00\n"
        }.joined()
        try Data(cue.utf8).write(to: fixture.cueURL)
        let tracks = try AudioProgramResolver.cueTracks(at: fixture.cueURL)
        XCTAssertEqual(tracks.count, 17)
        XCTAssertEqual(Set(tracks.map { $0.selection.logicalKey }).count, 17)
        XCTAssertEqual(Set(tracks.map(\.url)), [fixture.audioURL])
        XCTAssertEqual(tracks.first?.artist, "歌手1")
        XCTAssertEqual(tracks.last?.artist, "歌手17")
        XCTAssertTrue(tracks.allSatisfy { $0.albumArtist == "群星" && $0.selection.duration == 1 })
        for track in tracks {
            let resource = try AudioDecoderFactory.open(track.url, selection: track.selection)
            XCTAssertEqual(resource.length, 44_100)
        }
    }

    func testIndexZeroStaysInPreviousTrackAndLastTrackKeepsExactFileEnd() throws {
        let fixture = try Fixture(seconds: 3, extraFrames: 123)
        defer { fixture.remove() }
        let text = "FILE \"album.wav\" WAVE\nTRACK 01 AUDIO\nINDEX 01 00:00:00\nTRACK 02 AUDIO\nINDEX 00 00:01:00\nINDEX 01 00:02:00\n"
        let tracks = try AudioProgramResolver.parseCue(text, descriptorURL: fixture.cueURL)
        XCTAssertEqual(tracks[0].selection.length, 88_200)
        XCTAssertEqual(tracks[1].selection.length, 44_223)
        let resource = try AudioDecoderFactory.open(fixture.audioURL, selection: tracks[1].selection)
        XCTAssertEqual(resource.length, 44_223)
        try resource.provider.seek(to: resource.length - 1)
        XCTAssertEqual(try resource.provider.nextChunk(maxFrames: 32)?.frames, 1)
        XCTAssertNil(try resource.provider.nextChunk(maxFrames: 32))
    }

    func testCueRejectsMissingAudioDuplicateTracksAndOutOfBoundsRanges() throws {
        let fixture = try Fixture(seconds: 1)
        defer { fixture.remove() }
        for text in [
            "FILE \"missing.wav\" WAVE\nTRACK 01 AUDIO\nINDEX 01 00:00:00",
            "FILE \"album.wav\" WAVE\nTRACK 01 AUDIO\nINDEX 01 00:00:00\nTRACK 01 AUDIO\nINDEX 01 00:00:30",
            "FILE \"album.wav\" WAVE\nTRACK 01 AUDIO\nINDEX 01 00:02:00",
            "FILE \"album.wav\" WAVE\nTRACK 01 AUDIO\nINDEX 01 00:00:50\nTRACK 02 AUDIO\nINDEX 01 00:00:20",
        ] {
            XCTAssertThrowsError(try AudioProgramResolver.parseCue(text, descriptorURL: fixture.cueURL))
        }
    }

    func testUtf16AndGB18030CueText() throws {
        let text = "TITLE \"黄金十年\"\nPERFORMER \"群星\""
        var utf16 = Data([0xff, 0xfe])
        utf16.append(try XCTUnwrap(text.data(using: .utf16LittleEndian)))
        XCTAssertEqual(try AudioProgramResolver.decodeCue(utf16), text)
        let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        XCTAssertEqual(try AudioProgramResolver.decodeCue(XCTUnwrap(text.data(using: encoding))), text)
    }

    func testCueEditsPreserveSourceGroupIdentity() throws {
        let fixture = try Fixture(seconds: 2)
        defer { fixture.remove() }
        let text = "FILE \"album.wav\" WAVE\nTRACK 01 AUDIO\nTITLE \"原名\"\nINDEX 01 00:00:00"
        try Data(text.utf8).write(to: fixture.cueURL)
        let first = try AudioProgramResolver.cueTracks(at: fixture.cueURL)[0]
        try Data(text.replacingOccurrences(of: "原名", with: "新名").utf8).write(to: fixture.cueURL, options: .atomic)
        let second = try AudioProgramResolver.cueTracks(at: fixture.cueURL)[0]
        XCTAssertEqual(first.selection.logicalKey, second.selection.logicalKey)
        XCTAssertNotEqual(first.selection.descriptorFingerprint, second.selection.descriptorFingerprint)
    }

    func testContiguousRangesKeepThePhysicalDecoderCursor() throws {
        let source = CountingPCMProvider()
        let cursor = AudioCursorPCMProvider(source: source)
        let first = AudioRegionPCMProvider(source: cursor, start: 0, length: 100)
        let second = AudioRegionPCMProvider(source: cursor, start: 100, length: 100)
        XCTAssertEqual(try first.nextChunk(maxFrames: 100)?.frames, 100)
        XCTAssertEqual(try second.nextChunk(maxFrames: 100)?.data.first, 100)
        XCTAssertEqual(source.seekCount, 0)
        try second.seek(to: 20)
        XCTAssertEqual(try second.nextChunk(maxFrames: 1)?.data.first, 120)
        XCTAssertEqual(source.seekCount, 1)
    }

    func testDecoderProcessingFormatSupportsMultichannelAnalysisBuffers() throws {
        for channels in [1, 2, 6, 8, 64] {
            let provider = CountingPCMProvider(channels: channels, sampleRate: 192_000)
            let info = AudioDecoderInfo(sampleRate: 192_000, sourceSampleRate: 192_000,
                channels: channels, bitDepth: 24, frames: 200, codec: "PCM")
            let resource = try AudioDecoderResource(info: info, provider: provider)
            XCTAssertEqual(resource.processingFormat.channelCount, AVAudioChannelCount(channels))
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: resource.processingFormat, frameCapacity: 32))
            try resource.read(into: buffer, frameCount: 32)
            XCTAssertEqual(buffer.frameLength, 32)
            XCTAssertNotNil(buffer.floatChannelData)
        }
    }

    func testProgramDSPPeekPreservesSourceReadAheadAndRangeBoundaries() throws {
        let source = CountingPCMProvider()
        let region = AudioRegionPCMProvider(source: AudioCursorPCMProvider(source: source), start: 20, length: 100)
        XCTAssertEqual(try region.nextChunk(maxFrames: 10)?.frames, 10)
        let seeks = source.seekCount
        let peeked = try region.peekChunk(at: 8, maxFrames: 16, restoringTo: 10)
        XCTAssertEqual(peeked?.data.first, 28)
        XCTAssertEqual(peeked?.data.last, 43)
        XCTAssertEqual(source.peekCount, 1)
        XCTAssertEqual(source.seekCount, seeks)
        XCTAssertEqual(try region.nextChunk(maxFrames: 1)?.data.first, 30)
        XCTAssertEqual(try region.peekChunk(at: 99, maxFrames: 16, restoringTo: 11)?.frames, 1)
        XCTAssertEqual(try region.nextChunk(maxFrames: 1)?.data.first, 31)
    }

    func testInvalidSelectionCannotOverflowOrReadPastMedia() throws {
        let invalid: [(Int64, Int64, Int64)] = [(0, 1, 0), (-1, 1, 75), (Int64.max, 10, 75), (10, 100, 75)]
        for values in invalid {
            let selection = AudioMediaSelection(kind: .cue, groupID: UUID(), trackNumber: 1,
                start: values.0, length: values.1, timeScale: values.2)
            XCTAssertThrowsError(try selection.decodedRange(sampleRate: 44_100, totalFrames: 44_100))
        }
    }

    func testFilesPlayByWhatTheyHoldNotByTheirName() throws {
        let song = TestSong(seconds: 2)
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let flac = try song.flac()
        for (name, bytes) in [("a.mp3", song.wav), ("b.mp3", flac), ("c.wv", flac), ("d.m4a", flac), ("e.wav", flac),
                              ("f.mp3", TestSong.id3(5000) + song.wav), ("g.wav", TestSong.id3(5000) + song.wav)] {
            let url = folder.appending(path: name)
            try bytes.write(to: url)
            let resource = try AudioDecoderFactory.open(url)
            XCTAssertEqual(resource.length, 88_200, name)
            try resource.provider.seek(to: 50_000)
            song.assertEqual(try XCTUnwrap(resource.provider.nextChunk(maxFrames: 1024), name), at: 50_000)
        }
    }

    func testRegistryIncludesNativeFormatsAndDescriptors() {
        XCTAssertTrue(AudioFormatSupport.codecLibraryExtensions.isSubset(of: AudioFormatSupport.playableExtensions))
        XCTAssertTrue(AudioFormatSupport.importableExtensions.isSuperset(of: ["cue", "iso", "w64", "wave", "aifc", "rf64"]))
    }

    func testMultiFileCueKeepsOneGroupWithIndependentFileRanges() throws {
        let fixture = try Fixture(seconds: 2)
        defer { fixture.remove() }
        let secondURL = fixture.folder.appendingPathComponent("第二张.wav")
        try FileManager.default.copyItem(at: fixture.audioURL, to: secondURL)
        let cue = "TITLE \"合辑\"\nFILE \"album.wav\" WAVE\nTRACK 01 AUDIO\nINDEX 01 00:00:00\nFILE \"第二张.wav\" WAVE\nTRACK 02 AUDIO\nINDEX 01 00:00:00\n"
        let tracks = try AudioProgramResolver.parseCue(cue, descriptorURL: fixture.cueURL)
        XCTAssertEqual(tracks.map(\.url), [fixture.audioURL, secondURL])
        XCTAssertEqual(Set(tracks.map { $0.selection.groupID }).count, 1)
        XCTAssertEqual(tracks.map { $0.selection.start }, [0, 0])
        XCTAssertEqual(tracks.map { $0.selection.duration }, [2, 2])
    }

    @MainActor
    func testAlbumOrderingFailuresUseOneActionableSidebarNotice() {
        let state = UIStateViewModel()
        defer { state.resetLibraryNotices() }
        let failures = ["first", "second"].map {
            AlbumOrderingFailure(albumID: $0, albumTitle: $0, artist: "艺人",
                reason: .albumNotFound, detail: "专辑曲序待整理")
        }
        state.applyAlbumOrderingOutcome(AlbumOrderingOutcome(failures: failures))
        XCTAssertEqual(state.sidebarNotice?.tag, .albumOrdering)
        XCTAssertEqual(state.sidebarNotice?.destination, .albumOrderingFailures)
        XCTAssertEqual(state.sidebarNotice?.message, "2 张专辑的曲序待整理")
        XCTAssertEqual(state.sidebarNotice?.style, .info)
        XCTAssertEqual(state.sidebarNotice?.isSticky, true)
        state.applyAlbumOrderingOutcome(AlbumOrderingOutcome(failures: [failures[0]]))
        XCTAssertEqual(state.albumOrderingFailures.count, 2)
        state.removeAlbumOrderingFailure(albumID: "first")
        XCTAssertEqual(state.sidebarNotice?.message, "1 张专辑的曲序待整理")
        state.applyAlbumOrderingOutcome(AlbumOrderingOutcome(updatedAlbumIDs: ["second"]))
        XCTAssertTrue(state.albumOrderingFailures.isEmpty)
        XCTAssertNil(state.sidebarNotice)
    }

    @MainActor
    func testAlbumOrderingNoticeKeepsConcurrentLibraryWarnings() {
        let state = UIStateViewModel()
        defer { state.resetLibraryNotices() }
        state.showSidebarNotice("发现可分轨的整轨音频", style: .warning,
            actionTitle: "查看分轨", destination: .audioProgramExpansion,
            isSticky: true, tag: .audioPrograms)
        let failure = AlbumOrderingFailure(albumID: "album", albumTitle: "专辑", artist: "艺人",
            reason: .requestFailed, detail: "专辑查询失败")
        state.applyAlbumOrderingOutcome(AlbumOrderingOutcome(failures: [failure]))
        XCTAssertEqual(state.sidebarNotice?.tag, .audioPrograms)
        state.applyAlbumOrderingOutcome(AlbumOrderingOutcome(failures: [failure]))
        state.dismissSidebarNotice(tag: .audioPrograms)
        XCTAssertEqual(state.sidebarNotice?.tag, .albumOrdering)
        state.clearAlbumOrderingFailures()
        XCTAssertNil(state.sidebarNotice)
    }

    @MainActor
    func testProgramFolderArtworkUsesConventionalCoverNames() throws {
        let fixture = try Fixture(seconds: 1)
        defer { fixture.remove() }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 128,
            pixelsHigh: 128, bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.bitmapData?.initialize(repeating: 128, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let cover = fixture.folder.appendingPathComponent("Cover.PNG")
        try data.write(to: cover)
        XCTAssertNotNil(ImportMetadataExtractor.extractProgramFolderArtwork(beside: fixture.audioURL))
        try FileManager.default.moveItem(at: cover, to: fixture.folder.appendingPathComponent("unrelated.png"))
        XCTAssertNil(ImportMetadataExtractor.extractProgramFolderArtwork(beside: fixture.audioURL))
    }

    private struct Fixture {
        let folder: URL
        var audioURL: URL { folder.appendingPathComponent("album.wav") }
        var cueURL: URL { folder.appendingPathComponent("album.cue") }
        init(seconds: Int, extraFrames: Int = 0) throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 2, interleaved: false))
            let frames = AVAudioFrameCount(seconds * 44_100 + extraFrames)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
            buffer.frameLength = frames
            if let channels = buffer.floatChannelData {
                for channel in 0..<Int(format.channelCount) {
                    channels[channel].initialize(repeating: 0, count: Int(frames))
                }
            }
            let file = try AVAudioFile(forWriting: audioURL, settings: format.settings)
            try file.write(from: buffer)
        }
        func remove() { try? FileManager.default.removeItem(at: folder) }
    }
}

private nonisolated final class CountingPCMProvider: RendererPCMProvider, @unchecked Sendable {
    let sourceChannelCount: Int
    let sourceSampleRate: Double
    let totalFrames: Int64 = 200
    var position = 0
    var seekCount = 0
    var peekCount = 0
    init(channels: Int = 1, sampleRate: Double = 44_100) {
        sourceChannelCount = channels
        sourceSampleRate = sampleRate
    }
    func nextChunk(maxFrames: AVAudioFrameCount) throws -> CanonicalPCM? {
        let count = min(Int(maxFrames), 200 - position)
        guard count > 0 else { return nil }
        let samples = (position..<(position + count)).flatMap { frame in
            [Float](repeating: Float(frame), count: sourceChannelCount)
        }
        position += count
        return CanonicalPCM(frames: count, channelCount: sourceChannelCount, sampleRate: sourceSampleRate, data: samples)
    }
    func seek(to position: Int64) throws { self.position = Int(position); seekCount += 1 }
    func peekChunk(at position: AVAudioFramePosition, maxFrames: AVAudioFrameCount,
        restoringTo restorePosition: AVAudioFramePosition) throws -> CanonicalPCM? {
        peekCount += 1
        let count = min(Int(maxFrames), Int(totalFrames - position))
        guard count > 0 else { return nil }
        let samples = (Int(position)..<(Int(position) + count)).flatMap { frame in
            [Float](repeating: Float(frame), count: sourceChannelCount)
        }
        return CanonicalPCM(frames: count, channelCount: sourceChannelCount, sampleRate: sourceSampleRate, data: samples)
    }
}

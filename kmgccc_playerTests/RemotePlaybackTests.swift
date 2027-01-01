import AVFoundation
import MuciLibraryStore
import MusicSources
import PluginKit
import XCTest
@testable import kmgccc_player
@testable import MuciAudio
@testable import MuciModels
@testable import MuciPlayer

/// Songs that are still arriving: the decoder waits on its own thread, and
/// neither the renderer's queue nor other songs wait with it.
@MainActor
final class RemotePlaybackTests: XCTestCase {
    // MARK: Buffered decoding

    func testDecodesTheSameAudioInOrderAfterJumpsAndWhenReadAgain() throws {
        let song = TestSong(seconds: 40)
        let provider = try open(MemorySource(song.wav))
        defer { provider.close() }
        XCTAssertEqual(provider.totalFrames, Int64(song.frames))

        try expect(provider, song, at: 0, frames: 30_000)
        try provider.seek(to: 1_500_000)
        try expect(provider, song, at: 1_500_000, frames: 30_000)
        // Changing an effect reads again what is already queued, at once.
        try provider.seek(to: 1_505_000)
        guard case .ready = provider.readiness(at: 1_505_000, frames: 25_000) else { return XCTFail("kept audio is gone") }
        try expect(provider, song, at: 1_505_000, frames: 25_000)

        waitUntilReady(provider, at: 1_530_000, frames: 20_000)
        let peeked = try XCTUnwrap(provider.peekChunk(at: 1_540_000, maxFrames: 4096, restoringTo: 1_530_000))
        song.assertEqual(peeked, at: 1_540_000)
        try expect(provider, song, at: 1_530_000, frames: 1000)
        try provider.seek(to: 10_000)
        try expect(provider, song, at: 10_000, frames: 1000)
    }

    func testStopsAheadOfTheListenerInsteadOfDecodingEverything() throws {
        let song = TestSong(seconds: 40)
        let provider = try open(MemorySource(song.wav))
        defer { provider.close() }
        waitUntilReady(provider, at: 0, frames: 440_000)
        Thread.sleep(forTimeInterval: 0.3)
        guard case .waiting = provider.readiness(at: 0, frames: 44_100 * 20) else { return XCTFail("decoded without a limit") }
    }

    func testNothingWaitsForBytesThatAreNotThere() throws {
        let song = TestSong(seconds: 40)
        let source = MemorySource(song.wav, available: MemorySource.enoughToOpen)
        let provider = try open(source)
        defer { provider.close() }
        try expect(provider, song, at: 0, frames: 44_100)

        let clock = ContinuousClock()
        let took = try clock.measure {
            for target in [Int64(1_000_000), 400_000, 1_400_000] {
                try provider.seek(to: target)
                guard case .waiting = provider.readiness(at: target, frames: 8192) else { return XCTFail("nothing can be there") }
            }
        }
        XCTAssertLessThan(took, .milliseconds(50))
        source.release()
        try expect(provider, song, at: 1_400_000, frames: 20_000)
    }

    func testASongPlaysToItsEndAfterReadsWereGivenUp() throws {
        let song = TestSong(seconds: 12)
        let source = MemorySource(song.wav, available: MemorySource.enoughToOpen)
        let provider = try open(source)
        defer { provider.close() }
        try expect(provider, song, at: 0, frames: 10_000)
        Thread.sleep(forTimeInterval: 0.1)
        let tail = Int64(song.frames - 100_000)
        try provider.seek(to: tail)
        source.release()
        try expect(provider, song, at: tail, frames: 100_000)
        XCTAssertNil(try provider.nextChunk(maxFrames: 100))
        guard case .ended = provider.readiness(at: provider.totalFrames, frames: 1) else { return XCTFail("the end is not a failure") }
    }

    func testALostConnectionIsNotTheEndOfTheSong() throws {
        for isCompressed in [false, true] {
            let song = TestSong(seconds: 12)
            let bytes = try isCompressed ? song.flac() : song.wav
            let source = MemorySource(bytes)
            source.fail(from: bytes.count / 2)
            let provider = try open(source)
            defer { provider.close() }
            var position: Int64 = 0
            while true {
                let state = settled(provider, at: position, frames: 1024)
                if case .ready = state {
                    try expect(provider, song, at: position, frames: 1024)
                    position += 1024
                    continue
                }
                guard case .failed(let error) = state else { return XCTFail("compressed \(isCompressed): \(state)") }
                XCTAssertTrue(error is MemorySource.Lost)
                break
            }
            XCTAssertGreaterThan(position, Int64(song.frames / 4), "what arrived is played")
            XCTAssertLessThan(position, Int64(song.frames * 3 / 4))
        }
    }

    func testClosingEndsTheDecoderThatIsWaiting() throws {
        let song = TestSong(seconds: 12)
        var source: MemorySource? = MemorySource(song.wav, available: MemorySource.enoughToOpen)
        weak let released = source
        var provider: BufferedPCMProvider? = try open(source!)
        source = nil
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertNotNil(released)
        provider?.close()
        provider = nil
        for _ in 0..<100 where released != nil { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertNil(released, "thread, decoder and source are gone")
    }

    // MARK: Opening

    func testOpensOverHTTPAndPlaysThroughTheRenderer() async throws {
        let song = TestSong(seconds: 30)
        let flac = try song.flac()
        // About four times as fast as it plays.
        let server = try await TestServer(pace: flac.count / 750) { request, _ in
            request.path.hasPrefix("/rest/stream?") && request.path.contains("id=song") ? .file(flac) : .text(404, "text/plain", "")
        }
        let (registry, id) = try connect(to: server)
        let resource = try await AudioFilePreparationActor(remoteSources: registry).prepare(request(id, "song"))
        defer { resource.lease.release() }
        XCTAssertNil(resource.resolvedURL)
        XCTAssertEqual(resource.duration, 30, accuracy: 0.001)

        let pipeline = RendererPlaybackPipeline()
        defer { pipeline.stop() }
        pipeline.setVolume(0)
        let clock = Locked(0.0), failed = Locked(false)
        pipeline.onProgress = { clock.value = $0 }
        pipeline.onFailure = { _, _ in failed.value = true }
        pipeline.load(source: resource.file.makeProvider(), autoplay: true)
        try await until(8) { clock.value > 1 }
        XCTAssertGreaterThan(clock.value, 1)

        // Near the end, which has not been downloaded.
        pipeline.load(source: resource.file.makeProvider(), sourcePosition: 26 * 44_100, clockTimeSeconds: 26, autoplay: true)
        try await until(8) { clock.value > 27 }
        XCTAssertGreaterThan(clock.value, 27)
        XCTAssertLessThan(clock.value, 30)
        XCTAssertFalse(failed.value)
    }

    func testCancellingEndsTheWaitAndLocalSongsNeverWait() async throws {
        let silent = StalledSources()
        let preparation = AudioFilePreparationActor(remoteSources: silent)
        let remote = Task { try await preparation.prepare(request(.new(), "song")) }
        try await until(2) { silent.last.value != nil }

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try TestSong(seconds: 1).wav.write(to: folder.appendingPathComponent("local.wav"))
        let local = AudioPrepRequest(trackID: UUID(), locator: .managed(libraryRelativePath: "local.wav"),
                                     libraryPaths: LibraryPaths(rootURL: folder), authorizedSourceRoots: [:], titleForLog: "")
        let clock = ContinuousClock()
        let opened = try await clock.measure { try await preparation.prepare(local).lease.release() }
        XCTAssertLessThan(opened, .seconds(1))

        remote.cancel()
        let ended = await clock.measure {
            do { _ = try await remote.value; XCTFail("nothing arrived") }
            catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        }
        XCTAssertLessThan(ended, .milliseconds(500))
        let file = try XCTUnwrap(silent.last.value)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testFailuresSayWhatIsWrong() async throws {
        let server = try await TestServer { request, _ in
            request.path.contains("id=gone") ? .text(404, "text/plain", "")
                : request.path.contains("id=words") ? .text(200, "application/json", "{}") : .file(Data(repeating: 7, count: 50_000))
        }
        let (registry, id) = try connect(to: server)
        let preparation = AudioFilePreparationActor(remoteSources: registry)
        func error(_ item: String, _ source: SourceInstanceID) async -> RemoteAudioError? {
            do { try await preparation.prepare(request(source, item)).lease.release(); return nil }
            catch { return error as? RemoteAudioError }
        }
        let gone = await error("gone", id), words = await error("words", id), noise = await error("noise", id)
        XCTAssertEqual(gone, .notFound)
        XCTAssertEqual(words, .unplayable)
        XCTAssertEqual(noise, .unplayable)
        let stranger = await error("song", .new())
        XCTAssertEqual(stranger, .noSource)
        registry.disconnect(id)
        let removed = await error("gone", id)
        XCTAssertEqual(removed, .noSource)
    }

    // MARK: Kept files

    func testASongPlayedAgainIsNotDownloadedAgain() async throws {
        let song = TestSong(seconds: 3)
        let server = try await TestServer { _, _ in .file(song.wav) }
        let (registry, id) = try connect(to: server)
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), files = RemoteAudioFiles(folder: folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        func open(_ item: String) async throws -> PreparedAudioResource {
            try await RemoteAudioOpener.open(RemoteTrackID(source: id, item: item), from: registry, trackID: UUID(), files: files)
        }
        let first = try await open("a")
        let audio = try XCTUnwrap(first.file.remote)
        try await until(3) { audio.isComplete }
        XCTAssertEqual(audio.playable, 0...3)
        XCTAssertEqual(audio.secondsAhead(of: 1), .infinity)
        let requests = server.requests.count

        // Twice at once, and after the first one ended.
        let second = try await open("a")
        first.lease.release()
        second.lease.release()
        let third = try await open("a")
        XCTAssertEqual(server.requests.count, requests)
        XCTAssertEqual(third.file.remote?.isComplete, true)
        third.lease.release()

        // Another launch finds it, and the songs heard longest ago make room.
        let size = Int64(song.wav.count), again = RemoteAudioFiles(folder: folder)
        func remote(_ item: String) -> RemoteTrackID { RemoteTrackID(source: id, item: item) }
        XCTAssertEqual(again.cacheBytes, size)
        XCTAssertEqual(again.cachedSongs { ["a", "b"].map(remote) }, [remote("a")])
        again.setCacheLimit(2 * size)
        for item in ["b", "c"] {
            let resource = try await RemoteAudioOpener.open(remote(item), from: registry, trackID: UUID(), files: again)
            let audio = try XCTUnwrap(resource.file.remote)
            try await until(3) { audio.isComplete }
            resource.lease.release()
        }
        XCTAssertFalse(again.isHere(remote("a")))
        XCTAssertTrue(again.isHere(remote("b")) && again.isHere(remote("c")))
        again.check(remote("b"), listedBytes: size)
        again.check(remote("c"), listedBytes: size + 1)
        XCTAssertTrue(again.isHere(remote("b")))
        XCTAssertFalse(again.isHere(remote("c")), "the server has another file now")
        again.clearCache()
        XCTAssertEqual(again.cacheBytes, 0)
        XCTAssertNil(again.complete(remote("b")))
    }

    func testLiveMP3StartsBeforeEOFAndSeeksWithinOneResponse() async throws {
        let song = TestSong.liveMP3(frames: 1250)
        let server = try await TestServer(pace: 4096) { _, _ in .chunked(song) }
        let (registry, id) = try connect(to: server)
        let remote = RemoteTrackID(source: id, item: "live")
        var prep = request(id, remote.item)
        prep.streamQuality = StreamQuality.standard[2]
        prep.durationHint = 30
        let resource = try await AudioFilePreparationActor(remoteSources: registry).prepare(prep)
        defer { resource.lease.release() }
        let audio = try XCTUnwrap(resource.file.remote)
        XCTAssertFalse(audio.isComplete)
        XCTAssertFalse(audio.isOriginal)
        XCTAssertEqual(resource.duration, 30, accuracy: 0.001)
        XCTAssertEqual(resource.streamProperties?.codec, "MP3")
        XCTAssertEqual(resource.streamProperties?.isLossless, false)
        let provider = resource.file.makeProvider()
        for position: Int64 in [0, 24 * 48_000, 2 * 48_000] {
            try provider.seek(to: position)
            waitUntilReady(provider, at: position, frames: 4096)
            let chunk = try XCTUnwrap(provider.nextChunk(maxFrames: 4096))
            XCTAssertEqual(chunk.frames, 4096)
        }
        try await until(5) { audio.isComplete }
        XCTAssertTrue(audio.isComplete)
        XCTAssertNil(RemoteAudioFiles.shared.cached(remote))
        XCTAssertEqual(server.requests.count, 1)
        XCTAssertTrue(server.requests.first?.path.contains("maxBitRate=128") == true)
        XCTAssertTrue(server.requests.first?.path.contains("format=opus") == true)
    }

    /// Seven minutes that take sixteen seconds to arrive.
    func testAFarJumpInAConversionStartsAnotherOneThere() async throws {
        let song = TestSong.numberedMP3(frames: 17_500), frame = 384
        for obeys in [true, false] {
            let server = try await TestServer(pace: 4096) { request, _ in
                let second = request.path.components(separatedBy: "timeOffset=").dropFirst().first
                    .flatMap { Int($0.prefix { $0.isNumber }) } ?? 0
                return .chunked(Data(song.dropFirst(second * 48_000 / 1152 * frame)))
            }
            let (registry, id) = try connect(to: server)
            var prep = request(id, "live")
            prep.streamQuality = StreamQuality(id: "128", kilobitsPerSecond: 128, startsLater: obeys)
            prep.durationHint = 420
            let resource = try await AudioFilePreparationActor(remoteSources: registry).prepare(prep)
            defer { resource.lease.release() }
            let provider = resource.file.makeProvider()
            let far: Int64 = 400 * 48_000
            waitUntilReady(provider, at: 0, frames: 4096)
            try provider.seek(to: far)
            if obeys {
                waitUntilReady(provider, at: far, frames: 4096)
                XCTAssertEqual(try provider.nextChunk(maxFrames: 4096)?.frames, 4096)
                // The end is where it was, and the start is asked for again.
                try provider.seek(to: 419 * 48_000)
                waitUntilReady(provider, at: 419 * 48_000, frames: 4096)
                XCTAssertEqual(provider.totalFrames, 17_500 * 1152)
                try provider.seek(to: 48_000)
                waitUntilReady(provider, at: 48_000, frames: 4096)
                XCTAssertEqual(server.requests.map { $0.path.contains("timeOffset=399") }, [false, true, false])
            } else {
                // The server cannot begin there, so all that is left is to wait.
                try await Task.sleep(for: .seconds(1))
                guard case .waiting = provider.readiness(at: far, frames: 4096) else { return XCTFail("plays the wrong place") }
                XCTAssertEqual(server.requests.count, 1)
            }
        }
    }

    func testLiveMP3ResolvesRoundedDurationBeforeExposingItsLastBlock() throws {
        // 20.76 and 19.632 seconds. Neither stream has a Xing header.
        for packets in [865, 818] {
            let stream = DecoderByteStream(MemorySource(TestSong.liveMP3(frames: packets)))
            let decoder = try stream.openDecoder(streamDuration: 20)
            let buffered = BufferedPCMProvider(decoder: decoder, stream: stream, unplayable: RemoteAudioError.unplayable)
            defer { buffered.close() }
            let file = try AudioDecoderResource(info: buffered.info, provider: buffered)
            let playback = file.makeProvider()
            let expected = Int64(packets * 1152)
            let initial: Int64 = 20 * 48_000
            XCTAssertEqual(playback.totalFrames, initial)
            let start: Int64 = 18 * 48_000
            try playback.seek(to: start)
            waitUntilReady(playback, at: start, frames: initial - start)
            XCTAssertEqual(file.length, expected)
            XCTAssertEqual(playback.totalFrames, expected)
            let tail = try XCTUnwrap(playback.nextChunk(maxFrames: 3 * 48_000))
            XCTAssertEqual(Int64(tail.frames), expected - start)
            XCTAssertNil(try playback.nextChunk(maxFrames: 1))
            // Force the decoder to revisit a frame beyond the old estimate.
            try playback.seek(to: 0)
            waitUntilReady(playback, at: 0, frames: 4096)
            try playback.seek(to: expected - 4096)
            waitUntilReady(playback, at: expected - 4096, frames: 4096)
            XCTAssertEqual(try playback.nextChunk(maxFrames: 4096)?.frames, 4096)
        }
    }

    func testResolvingALiveTailMovesTheAlreadyQueuedSongWithoutAGap() async throws {
        for packets in [280, 238] {
            // Leave the final part on the server until both sources are scheduled.
            let bytes = MemorySource(TestSong.liveMP3(frames: packets), available: 72_000)
            let stream = DecoderByteStream(bytes)
            let first = BufferedPCMProvider(decoder: try stream.openDecoder(streamDuration: 6), stream: stream, unplayable: RemoteAudioError.unplayable)
            let file = try AudioDecoderResource(info: first.info, provider: first)
            let second = try open(MemorySource(TestSong(seconds: 3).wav))
            let pipeline = RendererPlaybackPipeline()
            defer { pipeline.stop(); first.close(); second.close() }
            let end = Locked(-1.0), start = Locked(-1.0)
            let updated = Locked<[RendererSegmentDescriptor]>([])
            pipeline.onSegmentTimingChange = { updated.value = $0 }
            pipeline.onEnqueue = { pcm, pts in
                if pcm.sampleRate == 48_000 {
                    end.value = pts + pcm.seconds
                } else if start.value < 0 {
                    start.value = pts
                }
            }
            pipeline.setVolume(0)
            pipeline.load(source: file.makeProvider(), sourcePosition: 3 * 48_000, clockTimeSeconds: 3)
            let queued = try XCTUnwrap(pipeline.append(source: second))
            XCTAssertEqual(queued.presentationStartSeconds, 6, accuracy: 0.00001)
            bytes.release()
            try await until(8) { start.value >= 0 && updated.value.count == 2 }
            let boundary = Double(packets * 1152) / 48_000
            let next = try XCTUnwrap(updated.value.last)
            XCTAssertEqual(next.id, queued.id)
            XCTAssertEqual(next.presentationStartSeconds, boundary, accuracy: 0.00001)
            XCTAssertEqual(next.duration, queued.duration, accuracy: 0.00001)
            XCTAssertEqual(end.value, boundary, accuracy: 0.00003)
            XCTAssertEqual(start.value, end.value, accuracy: 0.00003)
        }
    }

    func testMP3WithoutCatalogDurationUsesCompleteStreamLength() throws {
        let stream = DecoderByteStream(MemorySource(TestSong.liveMP3(frames: 865)))
        let decoder = try stream.openDecoder(streamDuration: 0)
        XCTAssertEqual(decoder.totalFrames, 865 * 1152)
        XCTAssertEqual(decoder.info.bitrateKbps, 128)
        XCTAssertFalse(stream.usesDurationHint)
    }

    func testTruncatedLiveEncodeDoesNotPadTheRestOfTheSongWithSilence() throws {
        let stream = DecoderByteStream(MemorySource(TestSong.liveMP3(frames: 100)))
        let provider = BufferedPCMProvider(decoder: try stream.openDecoder(streamDuration: 8), stream: stream, unplayable: RemoteAudioError.unplayable)
        defer { provider.close() }
        guard case .failed = settled(provider, at: 5 * 48_000, frames: 4096) else {
            return XCTFail("a clean HTTP end is not proof the encoder finished")
        }
    }

    func testAudioIsFoundBehindTagsAndJunk() throws {
        let song = TestSong(seconds: 2)
        for (front, bytes) in [("tag", song.wav), ("tag", try song.flac()), ("junk", song.wav), ("junk", try song.flac())] {
            let prefix = front == "tag" ? TestSong.id3(3000) + TestSong.id3(200_000) : Data("not audio at all ".utf8) + Data(count: 999)
            let provider = try open(MemorySource(prefix + bytes))
            defer { provider.close() }
            XCTAssertEqual(provider.totalFrames, 88_200)
            for position: Int64 in [0, 60_000] {
                try provider.seek(to: position)
                waitUntilReady(provider, at: position, frames: 4096)
                song.assertEqual(try XCTUnwrap(provider.nextChunk(maxFrames: 4096)), at: position)
            }
        }
    }

    func testASongOfUnknownLengthEndsWhereItsAudioEnds() throws {
        let quiet = TestSong.liveMP3(frames: 200), loud = TestSong.liveMP3(frames: 800, kbps: 320), whole = Int64(1000 * 1152)
        for bytes in [quiet + loud, loud + quiet] {
            // All of it is here: the length is counted.
            let counted = try DecoderByteStream(MemorySource(bytes)).openDecoder()
            XCTAssertEqual(counted.totalFrames, whole)
            XCTAssertNil(counted.info.estimatedFrames)

            // Still arriving: an estimate, put right while playing.
            let source = MemorySource(bytes, available: 1000)
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { source.release() }
            let provider = try open(source)
            defer { provider.close() }
            XCTAssertTrue(provider.hasVariableLength)
            XCTAssertNotEqual(provider.totalFrames, whole)
            var played: Int64 = 0
            while true {
                let state = settled(provider, at: played, frames: 8192)
                if case .ended = state { break }
                guard case .ready = state else { return XCTFail("stopped at \(played)") }
                played += Int64(try provider.nextChunk(maxFrames: 8192)?.frames ?? 0)
            }
            XCTAssertEqual(played, whole)
            XCTAssertEqual(provider.totalFrames, whole)
        }
    }

    func testASongWithoutAListedLengthPlaysItsOriginal() async throws {
        let wav = TestSong(seconds: 12).wav
        let server = try await TestServer { _, _ in .file(wav) }
        let (registry, id) = try connect(to: server)
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        for (item, hint) in [("none", 0.0), ("misread", 1.0)] {
            let resource = try await RemoteAudioOpener.open(
                RemoteTrackID(source: id, item: item), from: registry, trackID: UUID(),
                quality: StreamQuality.standard[2], durationHint: hint, files: RemoteAudioFiles(folder: folder))
            defer { resource.lease.release() }
            XCTAssertEqual(resource.file.remote?.isOriginal, true)
            XCTAssertEqual(resource.duration, 12, accuracy: 0.01)
            XCTAssertTrue(server.requests.last?.path.contains("format=raw") == true)
        }
    }

    func testConvertedBytesNeverBecomeAnOriginalOrReplaceAnOfflineCopy() async throws {
        let wav = TestSong(seconds: 2).wav
        let server = try await TestServer { _, _ in .file(wav) }
        let (registry, id) = try connect(to: server)
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = RemoteAudioFiles(folder: folder), song = RemoteTrackID(source: id, item: "a")
        func open(_ quality: StreamQuality) async throws -> PreparedAudioResource {
            try await RemoteAudioOpener.open(song, from: registry, trackID: UUID(), quality: quality, durationHint: 30, files: files)
        }
        let converted = try await open(StreamQuality.standard[1])
        let audio = try XCTUnwrap(converted.file.remote)
        try await until(3) { audio.isComplete }
        XCTAssertTrue(audio.isComplete)
        XCTAssertNil(files.complete(song))
        XCTAssertNil(files.cached(song))
        XCTAssertFalse(files.isHere(song))
        XCTAssertTrue(server.requests.first?.path.contains("maxBitRate=320") == true)
        converted.lease.release()
        XCTAssertFalse(FileManager.default.fileExists(atPath: audio.fileURL.path))
        XCTAssertEqual(files.cacheBytes, 0)

        let original = try await open(.original)
        try await until(3) { original.file.remote?.isComplete == true }
        original.lease.release()
        XCTAssertTrue(server.requests.last?.path.contains("format=raw") == true)
        let offline = try await open(StreamQuality.standard[2])
        defer { offline.lease.release() }
        XCTAssertEqual(offline.file.remote?.isOriginal, true)
        XCTAssertNil(offline.streamProperties)
        XCTAssertEqual(server.requests.count, 2)
    }

    func testASongAServerCannotConvertPlaysItsOriginal() async throws {
        let wav = TestSong(seconds: 12).wav
        let server = try await TestServer { request, _ in
            request.path.contains("format=raw") ? .file(wav) : .text(200, "application/json", #"{"subsonic-response":{"status":"failed"}}"#)
        }
        let (registry, id) = try connect(to: server)
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let resource = try await RemoteAudioOpener.open(
            RemoteTrackID(source: id, item: "a"), from: registry, trackID: UUID(),
            quality: StreamQuality.standard[2], durationHint: 12, files: RemoteAudioFiles(folder: folder))
        defer { resource.lease.release() }
        XCTAssertEqual(resource.file.remote?.isOriginal, true)
    }

    func testOnlySongsAboveTheChosenRateAreConverted() throws {
        let registry = RemoteSourceRegistry(), source = SourceInstanceID.new()
        func quality(_ kbps: Int?, remote: Bool = true) -> StreamQuality {
            let locator: TrackMediaLocator = remote ? .remote(RemoteTrackID(source: source, item: "a")) : .managed(libraryRelativePath: "a")
            return registry.quality(StreamQuality.standard[1], for: TrackAudioVersion(
                trackID: UUID(), locator: locator, audioProperties: TrackAudioProperties(bitrateKbps: kbps)))
        }
        XCTAssertEqual(quality(900).kilobitsPerSecond, 320)
        XCTAssertEqual(quality(nil).kilobitsPerSecond, 320)
        XCTAssertTrue(quality(320).isOriginal && quality(900, remote: false).isOriginal)
        registry.setQualities([.original, StreamQuality(id: "96", kilobitsPerSecond: 96)], of: source)
        XCTAssertEqual(quality(320).kilobitsPerSecond, 96)
    }

    func testHalfASongIsNotKept() async throws {
        let song = TestSong(seconds: 30)
        let server = try await TestServer { _, _ in .cut(song.wav, after: 6 * 44_100 * 4) }
        let (registry, id) = try connect(to: server)
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), files = RemoteAudioFiles(folder: folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        let resource = try await RemoteAudioOpener.open(RemoteTrackID(source: id, item: "a"), from: registry, trackID: UUID(), files: files)
        resource.lease.release()
        XCTAssertEqual(files.cacheBytes, 0)
        XCTAssertFalse(files.isHere(RemoteTrackID(source: id, item: "a")))
    }

    func testLoudnessOfAnArrivedSongIsMeasured() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try TestSong(seconds: 3).wav.write(to: url)
        let song = RemoteTrackID(source: .new(), item: "a"), loudness = RemoteLoudness()
        let configuration = AudioLoudnessConfiguration(enabled: true)
        XCTAssertFalse(loudness.plan(song, configuration: configuration).trackMeasured)
        let measured = expectation(description: "measured")
        loudness.onMeasured = { XCTAssertEqual($0, song); measured.fulfill() }
        loudness.measure(song, at: url)
        try FileManager.default.removeItem(at: url)
        await fulfillment(of: [measured], timeout: 5)
        let plan = loudness.plan(song, configuration: configuration)
        XCTAssertTrue(plan.trackMeasured)
        XCTAssertLessThan(plan.decision.gainDB, 0, "loud noise is turned down")
    }

    // MARK: The playback service

    func testAMixedQueuePlaysThroughAndOnlyTheLibraryKeepsAHistory() async throws {
        let silence = TestSong(seconds: 3, isSilent: true).wav
        let server = try await TestServer { _, _ in .file(silence) }
        let (registry, id) = try connect(to: server)
        let (service, history, root) = try makeService(registry)
        defer { service.stop(); try? FileManager.default.removeItem(at: root) }
        try silence.write(to: root.appending(path: "local.wav"))
        let songs = [remote(id, "one"), remote(id, "two"), local("local.wav", root), remote(id, "three")]

        service.playTracks(songs, startingAt: 0, source: nil, startPolicy: .forceSequentialTemporary)
        var order: [UUID] = [], queuedAhead: Set<UUID> = []
        let clock = ContinuousClock(), started = clock.now
        try await until(20) {
            if let track = service.currentTrack, order.last != track.id { order.append(track.id) }
            if service.isNextTrackScheduled, let track = service.currentTrack { queuedAhead.insert(track.id) }
            return order.count == songs.count && !service.isPlaying
        }
        XCTAssertEqual(order, songs.map(\.id))
        XCTAssertEqual(queuedAhead, Set(songs.dropLast().map(\.id)), "every change of song is seamless")
        XCTAssertNil(service.lastPlaybackFailure)
        XCTAssertLessThan(clock.now - started, .seconds(15))
        service.stop()
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(history.countItems(before: .distantFuture), 1)
    }

    func testSongsOutOfReachAreSkippedAndReported() async throws {
        let (service, _, root) = try makeService(RemoteSourceRegistry())
        defer { service.stop(); try? FileManager.default.removeItem(at: root) }
        try TestSong(seconds: 2, isSilent: true).wav.write(to: root.appending(path: "local.wav"))
        let missing = remote(.new(), "gone")
        var skipped: [SkippedSongs] = []
        service.onSongsSkipped = { skipped.append($0) }
        let last = local("local.wav", root)
        service.playTracks([local("local.wav", root), missing, last], startingAt: 0, source: nil, startPolicy: .forceSequentialTemporary)
        try await until(8) { service.currentTrack?.id == last.id }
        XCTAssertEqual(service.currentTrack?.id, last.id)
        XCTAssertEqual(skipped.flatMap(\.songs).map(\.id), [missing.id])
        XCTAssertEqual(skipped.first?.songs.first?.reason, RemoteAudioError.noSource.localizedDescription)
        XCTAssertEqual(skipped.first?.goesOn, true)

        // Chosen itself: the next one plays; with none left, it stops and says so.
        skipped = []
        service.playTracks([missing, last], startingAt: 0, source: nil, startPolicy: .forceSequentialTemporary)
        try await until(5) { service.currentTrack?.id == last.id }
        XCTAssertEqual(service.currentTrack?.id, last.id)
        skipped = []
        service.playTracks([remote(.new(), "alone")], startingAt: 0, source: nil, startPolicy: .forceSequentialTemporary)
        try await until(5) { !service.isPlaying }
        XCTAssertEqual(skipped.map(\.goesOn), [false])
        XCTAssertEqual(service.lastPlaybackFailure, RemoteAudioError.noSource.localizedDescription)
    }

    /// The server is known to be away: its songs are passed over unasked, but
    /// for the one that is on this Mac.
    func testWhileItsServerIsAwayOnlyKeptSongsPlay() async throws {
        let silence = TestSong(seconds: 2, isSilent: true).wav
        let server = try await TestServer { _, _ in .file(silence) }
        let (registry, id) = try connect(to: server)
        let (service, _, root) = try makeService(registry)
        defer {
            service.stop()
            RemoteAudioFiles.shared.drop(server: id)
            try? FileManager.default.removeItem(at: root)
        }
        let kept = try await RemoteAudioOpener.open(RemoteTrackID(source: id, item: "kept"), from: registry, trackID: UUID())
        try await until(3) { kept.file.remote?.isComplete == true }
        kept.lease.release()
        registry.setAnswering(false, id)
        try silence.write(to: root.appending(path: "local.wav"))
        let gone = remote(id, "two")
        gone.availability = .missing
        let songs = [local("local.wav", root), remote(id, "one"), gone, remote(id, "kept"), local("local.wav", root)]
        var order: [UUID] = [], skipped: [SkippedSongs.Song] = []
        service.onSongsSkipped = { skipped += $0.songs }
        let requests = server.requests.count
        service.playTracks(songs, startingAt: 0, source: nil, startPolicy: .forceSequentialTemporary)
        try await until(12) {
            if let track = service.currentTrack, order.last != track.id { order.append(track.id) }
            return order.count == 3 && !service.isPlaying
        }
        XCTAssertEqual(order, [songs[0].id, songs[3].id, songs[4].id])
        XCTAssertEqual(skipped.map(\.id), [songs[1].id, songs[2].id])
        XCTAssertEqual(skipped.map(\.reason), [RemoteAudioError.unreachable, .notFound].map(\.localizedDescription))
        XCTAssertEqual(server.requests.count, requests)
    }

    func testAPlayKeepsWhereItWasHeardFrom() async throws {
        let silence = TestSong(seconds: 3, isSilent: true).wav
        let server = try await TestServer { _, _ in .file(silence) }
        let (registry, id) = try connect(to: server)
        let records = MemoryPlaybackHistory()
        let (service, _, root) = try makeService(registry, recordingTo: records)
        defer { service.stop(); try? FileManager.default.removeItem(at: root) }
        try silence.write(to: root.appending(path: "local.wav"))
        let there = Track(title: "there", duration: 3, mediaLocator: .remote(RemoteTrackID(source: id, item: "one")), libraryRootSnapshot: root.path)
        service.playTracks([there, local("local.wav", root)], startingAt: 0, source: nil, startPolicy: .forceSequentialTemporary)
        try await until(20) { records.entries.count == 2 }
        XCTAssertEqual(records.entries.map(\.title), ["there", "local.wav"])
        XCTAssertEqual(records.entries.map(\.details.remote), [RemoteItem(serverID: id.rawValue, itemID: "one"), nil])
    }

    /// The server hangs up after six seconds of the song, then stays away or
    /// says that it no longer has it.
    func testAnotherVersionTakesOverWhereTheServerBrokeOff() async throws {
        for isGone in [false, true] {
            let song = TestSong(seconds: 30, isSilent: true).wav
            let server = try await TestServer { _, number in
                if number == 1 { return .cut(song, after: 6 * 44_100 * 4) }
                return isGone ? .text(404, "text/plain", "") : .cut(song, after: 0)
            }
            let (registry, id) = try connect(to: server)
            let (service, _, root) = try makeService(registry)
            defer { service.stop(); try? FileManager.default.removeItem(at: root) }
            try song.write(to: root.appending(path: "local.wav"))
            let there = RemoteTrackID(source: id, item: "a"), file = UUID()
            let track = Track(title: "Song", duration: 30, mediaLocator: .remote(there), libraryRootSnapshot: root.path)
            track.versions = [TrackAudioVersion(trackID: track.id, locator: .remote(there)),
                              TrackAudioVersion(trackID: file, locator: .managed(libraryRelativePath: "local.wav"))]
            service.playTracks([track], startingAt: 0, source: nil, startPolicy: .forceSequentialTemporary)
            var last = 0.0, wentBack = 0.0
            try await until(20) {
                wentBack = max(wentBack, last - service.currentTime)
                last = service.currentTime
                return track.playing.trackID == file && service.currentTime > 7
            }
            XCTAssertEqual(track.playing.trackID, file)
            XCTAssertGreaterThan(service.currentTime, 7)
            XCTAssertLessThan(wentBack, 0.5, "it goes on from the same place")
            XCTAssertTrue(service.isPlaying)
            XCTAssertNil(service.lastPlaybackFailure)
            XCTAssertFalse(registry.isAnswering(id), "the next song does not wait for this server first")
        }
    }

    func testTheLastSecondsAreWaitedForInsteadOfCut() async throws {
        let song = TestSong(seconds: 8, isSilent: true).wav
        // Everything but the last tenth of a second, then a pause.
        let sources = HeldSources(song, available: song.count - 17_640)
        let (service, _, root) = try makeService(nil, sources)
        defer { service.stop(); try? FileManager.default.removeItem(at: root) }
        service.playTracks([remote(.new(), "a")], startingAt: 0, source: nil, startPolicy: .forceSequentialTemporary)
        try await until(12) { service.isBuffering && service.currentTime > 7 }
        XCTAssertTrue(service.isBuffering)
        try await Task.sleep(for: .seconds(1))
        XCTAssertTrue(service.isPlaying, "the song has not ended")
        XCTAssertFalse(service.isLyricsClockPlaying)
        sources.release()
        try await until(3) { !service.isPlaying }
        XCTAssertFalse(service.isPlaying)
        XCTAssertNil(service.lastPlaybackFailure)
        XCTAssertEqual(service.currentTime, 8, accuracy: 0.01)
    }

    /// Nobody waits for a server that was away already, and the song can be
    /// asked for again.
    func testASongOfAServerThatIsAwayFailsSoonAndPlaysAgain() async throws {
        let registry = RemoteSourceRegistry(), id = SourceInstanceID.new()
        try registry.connect(SourceConnection(id: id, pluginID: "opensubsonic", account: "test", routes: [XCTUnwrap(URL(string: "http://127.0.0.1:9"))]),
                             plugin: OpenSubsonicPlugin(), password: { "test" })
        registry.setAnswering(false, id)
        let (service, _, root) = try makeService(registry)
        defer { try? FileManager.default.removeItem(at: root) }
        var skipped: [SkippedSongs] = []
        service.onSongsSkipped = { skipped.append($0) }
        let song = remote(id, "a"), start = ContinuousClock.now
        service.playTracks([song], startingAt: 0, source: nil, startPolicy: .useSavedMode)
        try await until(5) { !service.isPlaying }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(3))
        XCTAssertEqual(skipped.map(\.songs), [[.init(song, reason: RemoteAudioError.unreachable.localizedDescription)]])
        XCTAssertEqual(skipped.first?.goesOn, false)

        XCTAssertFalse(service.playAgain([UUID()]))
        XCTAssertTrue(service.playAgain([UUID(), song.id]))
        XCTAssertTrue(service.isPlaying)
        try await until(5) { skipped.count == 2 }
        XCTAssertEqual(skipped.count, 2)
        service.stop()
    }

    func testSkippedSongsAreReportedWithTheirReasonAndTriedInOrder() {
        func song(_ title: String, _ reason: String) -> SkippedSongs.Song { .init(id: UUID(), title: title, artist: "", reason: reason) }
        let state = UIStateViewModel(), one = song("One", "away"), two = song("Two", "away"), three = song("", "gone")
        state.noteSkippedSongs(SkippedSongs(songs: [one], goesOn: true))
        XCTAssertEqual(state.sidebarNotice?.message, "无法播放“One”")
        XCTAssertEqual(state.sidebarNotice?.detail, "away")
        XCTAssertEqual(state.sidebarNotice?.destination, .retrySkippedSongs)

        state.noteSkippedSongs(SkippedSongs(songs: [two, three], goesOn: true))
        XCTAssertEqual(state.sidebarNotice?.message, "已跳过 3 首无法播放的歌曲")
        XCTAssertNil(state.sidebarNotice?.detail)
        XCTAssertEqual(state.sidebarNotice?.destination, .songProblems(.playback))
        XCTAssertEqual(state.takeSkippedSongs(), [two.id, one.id, three.id])
        XCTAssertNil(state.sidebarNotice)
        XCTAssertTrue(state.takeSkippedSongs().isEmpty)
    }

    // MARK: Helpers

    private func makeService(_ registry: RemoteSourceRegistry?, _ sources: (any RemoteAudioLocating)? = nil,
                             recordingTo backend: MemoryPlaybackHistory = MemoryPlaybackHistory())
        throws -> (AVAudioPlaybackService, PlaybackHistoryStore, URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let history = PlaybackHistoryStore(backend: backend)
        let service = AVAudioPlaybackService(
            smartController: SmartPlaybackController(playbackHistoryStore: history, preferenceStatsService: PreferenceStatsService()),
            libraryPaths: LibraryPaths(rootURL: root), remoteSources: registry ?? RemoteSourceRegistry(), audioLocator: sources)
        return (service, history, root)
    }

    private func remote(_ source: SourceInstanceID, _ item: String) -> Track {
        Track(title: item, duration: 3, mediaLocator: .remote(RemoteTrackID(source: source, item: item)), isInLibrary: false)
    }

    private func local(_ file: String, _ root: URL) -> Track {
        Track(title: file, duration: 3, mediaLocator: .managed(libraryRelativePath: file), libraryRootSnapshot: root.path)
    }

    private func open(_ source: MemorySource) throws -> BufferedPCMProvider {
        let stream = DecoderByteStream(source)
        return BufferedPCMProvider(decoder: try stream.openDecoder(), stream: stream, unplayable: RemoteAudioError.unplayable)
    }

    private func connect(to server: TestServer) throws -> (RemoteSourceRegistry, SourceInstanceID) {
        let registry = RemoteSourceRegistry(), id = SourceInstanceID.new()
        let route = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)"))
        try registry.connect(SourceConnection(id: id, pluginID: "opensubsonic", account: "test", routes: [route]),
                             plugin: OpenSubsonicPlugin(), password: { "test" })
        return (registry, id)
    }

    /// Polls as the renderer does.
    private func settled(_ provider: any RendererPCMProvider, at position: Int64, frames: Int64) -> RendererPCMReadiness {
        for _ in 0..<500 {
            let state = provider.readiness(at: position, frames: frames)
            guard case .waiting = state else { return state }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return .waiting
    }

    private func waitUntilReady(_ provider: any RendererPCMProvider, at position: Int64, frames: Int64, line: UInt = #line) {
        guard case .ready = settled(provider, at: position, frames: frames) else {
            return XCTFail("not ready at \(position)", line: line)
        }
    }

    private func expect(_ provider: BufferedPCMProvider, _ song: TestSong, at start: Int64, frames: Int, line: UInt = #line) throws {
        var position = start
        while position < start + Int64(frames) {
            let count = min(Int64(8192), start + Int64(frames) - position)
            waitUntilReady(provider, at: position, frames: count, line: line)
            let pcm = try XCTUnwrap(provider.nextChunk(maxFrames: AVAudioFrameCount(count)), line: line)
            XCTAssertEqual(pcm.frames, Int(count), line: line)
            guard song.assertEqual(pcm, at: position, line: line) else { return }
            position += Int64(pcm.frames)
        }
    }
}

private nonisolated func request(_ source: SourceInstanceID, _ item: String) -> AudioPrepRequest {
    AudioPrepRequest(trackID: UUID(), locator: .remote(RemoteTrackID(source: source, item: item)),
                     libraryPaths: LibraryPaths(rootURL: FileManager.default.temporaryDirectory), authorizedSourceRoots: [:], titleForLog: "")
}

@MainActor private func until(_ seconds: Double, _ condition: @MainActor () -> Bool) async throws {
    for _ in 0..<Int(seconds * 50) where !condition() { try await Task.sleep(for: .milliseconds(20)) }
}

nonisolated final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// Stereo at 44.1 kHz, where every frame tells its own position.
nonisolated struct TestSong {
    let frames: Int
    let isSilent: Bool
    init(seconds: Int, isSilent: Bool = false) {
        frames = seconds * 44_100
        self.isSilent = isSilent
    }

    /// Silent MPEG-1 Layer III frames, 128 kbps at 48 kHz, no Xing length.
    static func liveMP3(frames: Int, kbps: Int = 128) -> Data {
        var frame = Data([0xff, 0xfb, kbps == 320 ? 0xe4 : 0x94, 0x00])
        frame.append(Data(count: kbps * 3 - 4))
        return Data(Array(repeating: frame, count: frames).joined())
    }

    /// Silent as well, but no two frames are the same.
    static func numberedMP3(frames: Int) -> Data {
        var data = liveMP3(frames: frames)
        for index in 0..<frames { withUnsafeBytes(of: UInt32(index).bigEndian) { data.replaceSubrange((index + 1) * 384 - 4..<(index + 1) * 384, with: $0) } }
        return data
    }

    /// An empty ID3 tag of `size` bytes.
    static func id3(_ size: Int) -> Data {
        let rest = size - 10
        return Data("ID3".utf8) + Data([3, 0, 0] + [21, 14, 7, 0].map { UInt8(rest >> $0 & 0x7f) }) + Data(count: rest)
    }

    static func sample(_ frame: Int, _ channel: Int) -> Int16 { Int16((frame &* 7919 &+ channel &* 104_729) % 40_001 - 20_000) }

    var samples: [Int16] { isSilent ? Array(repeating: 0, count: frames * 2) : (0..<frames).flatMap { [Self.sample($0, 0), Self.sample($0, 1)] } }

    var wav: Data {
        var data = Data("RIFF".utf8)
        func add<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        add(UInt32(36 + frames * 4)); data += Data("WAVEfmt ".utf8)
        add(UInt32(16)); add(UInt16(1)); add(UInt16(2)); add(UInt32(44_100)); add(UInt32(176_400)); add(UInt16(4)); add(UInt16(16))
        data += Data("data".utf8); add(UInt32(frames * 4))
        samples.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }

    func flac() throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".flac")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            let file = try AVAudioFile(forWriting: url, settings: [
                AVFormatIDKey: kAudioFormatFLAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 2, AVEncoderBitDepthHintKey: 16,
            ], commonFormat: .pcmFormatInt16, interleaved: true)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(frames)))
            buffer.frameLength = AVAudioFrameCount(frames)
            samples.withUnsafeBufferPointer { buffer.int16ChannelData![0].update(from: $0.baseAddress!, count: $0.count) }
            try file.write(from: buffer)
        }
        return try Data(contentsOf: url)
    }

    @discardableResult
    func assertEqual(_ pcm: CanonicalPCM, at position: Int64, line: UInt = #line) -> Bool {
        for frame in 0..<pcm.frames {
            for channel in 0..<2 {
                let expected = Float(Self.sample(Int(position) + frame, channel)) / 32768
                guard abs(pcm.data[frame * 2 + channel] - expected) < 1e-4 else {
                    XCTFail("wrong audio at \(Int(position) + frame)", line: line)
                    return false
                }
            }
        }
        return true
    }
}

/// A song in memory whose bytes arrive when the test says so.
private nonisolated final class MemorySource: AudioByteSource, @unchecked Sendable {
    struct Lost: Error {}
    struct Interrupted: Error {}
    /// FFmpeg looks at the first 850 KB of a WAV file.
    static let enoughToOpen = 900_000

    private let data: Data
    private let condition = NSCondition()
    private var available: Int
    private var failsFrom = Int.max
    private var interrupted = false
    private var closed = false

    init(_ data: Data, available: Int? = nil) {
        self.data = data
        self.available = available ?? data.count
    }

    func release() { condition.withLock { available = data.count; condition.broadcast() } }
    func fail(from offset: Int) { condition.withLock { failsFrom = offset } }

    func length() throws -> Int64 { Int64(data.count) }
    func read(at offset: Int64, into buffer: UnsafeMutableRawPointer, count: Int) throws -> Int {
        condition.lock()
        defer { condition.unlock() }
        let offset = Int(offset)
        while true {
            if interrupted || closed { throw Interrupted() }
            if offset >= data.count { return 0 }
            if offset >= failsFrom { throw Lost() }
            let ready = min(count, min(available, failsFrom) - offset)
            if ready > 0 {
                data.withUnsafeBytes { buffer.copyMemory(from: $0.baseAddress! + offset, byteCount: ready) }
                return ready
            }
            // A mistake in a test must not hang the whole run.
            guard condition.wait(until: .now + 20) else { throw Lost() }
        }
    }
    func interruptReading() { condition.withLock { interrupted = true; condition.broadcast() } }
    func resumeReading() { condition.withLock { interrupted = false } }
    func close() { condition.withLock { closed = true; condition.broadcast() } }
    var isComplete: Bool { condition.withLock { available >= data.count } }
    var receivedBytes: Int64 { condition.withLock { Int64(available) } }
    func setPaused(_ paused: Bool) {}
}

/// A server that accepts the song and then says nothing.
private nonisolated final class StalledSources: RemoteAudioLocating {
    let last = Locked<URL?>(nil)
    func audio(of song: RemoteTrackID, quality: StreamQuality, from second: Int, into file: URL) throws -> any AudioByteSource {
        let source = try RemoteAudioFile(localURL: file) {
            try await Task.sleep(for: .seconds(60))
            throw SourceError.timedOut
        }
        last.value = file
        return source
    }
}

private nonisolated final class HeldSources: RemoteAudioLocating {
    private let source: MemorySource
    init(_ data: Data, available: Int) { source = MemorySource(data, available: available) }
    func release() { source.release() }
    func audio(of song: RemoteTrackID, quality: StreamQuality, from second: Int, into file: URL) throws -> any AudioByteSource { source }
}

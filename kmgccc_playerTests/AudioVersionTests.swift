import MusicSources
import PluginKit
import XCTest
@testable import kmgccc_player
@testable import MuciAudio
@testable import MuciLyrics
@testable import MuciModels
@testable import MuciPlayer

/// Which version of a recording is played, and what happens when it cannot be.
@MainActor
final class AudioVersionTests: XCTestCase {
    private func audio(_ format: String, kbps: Int?, lossless: Bool?, rate: Int? = 44_100, depth: Int? = 16) -> TrackAudioProperties {
        var audio = TrackAudioProperties(format: format, bitrateKbps: kbps, sampleRateHz: rate, bitDepth: depth, channelCount: 2)
        audio.isLossless = lossless
        return audio
    }

    private func version(_ audio: TrackAudioProperties?, remote: Bool, available: Bool = true) -> TrackAudioVersion {
        TrackAudioVersion(trackID: UUID(),
                          locator: remote ? .remote(RemoteTrackID(source: .init("s"), item: "i")) : .managed(libraryRelativePath: "a"),
                          audioProperties: audio, isAvailable: available)
    }

    func testTheServerComesFirstOnlyWhenItIsClearlyBetter() {
        let mp3 = audio("mp3", kbps: 320, lossless: false), low = audio("mp3", kbps: 128, lossless: false)
        let flac = audio("flac", kbps: 900, lossless: true)
        let inflated = audio("flac", kbps: 700, lossless: true, rate: 192_000, depth: 24)
        let cases: [(here: TrackAudioProperties?, there: TrackAudioProperties?, server: Bool)] = [
            (mp3, flac, true), (flac, mp3, false), (low, mp3, true), (mp3, low, false), (flac, flac, false), (mp3, mp3, false),
            (mp3, inflated, false), (mp3, audio("flac", kbps: nil, lossless: true), false), (nil, flac, false), (mp3, nil, false),
            (audio("m4a", kbps: 256, lossless: nil), flac, false), (audio("aac", kbps: 128, lossless: false), mp3, false),
        ]
        for (index, item) in cases.enumerated() {
            let here = version(item.here, remote: false), there = version(item.there, remote: true)
            let first = AudioVersionOrder.ordered([there, here], for: there.trackID).first
            XCTAssertEqual(first?.locator.isRemote, item.server, "case \(index)")
        }
        let gone = version(flac, remote: false, available: false), there = version(low, remote: true)
        XCTAssertEqual(AudioVersionOrder.ordered([gone, there], for: gone.trackID).map(\.trackID), [there.trackID, gone.trackID])
    }

    func testPlaybackRanksTheStreamSeparatelyFromItsOriginal() {
        let here = version(audio("mp3", kbps: 256, lossless: false), remote: false)
        let there = version(audio("flac", kbps: 900, lossless: true), remote: true)
        let ranked = AudioVersionOrder.ordered([here, there], for: there.trackID)
        func first(converted: Bool, stored: Bool, answering: Bool = true) -> TrackAudioVersion? {
            AudioVersionOrder.forPlayback(ranked, isConverted: { _ in converted }, isHere: { _ in stored }, isAnswering: { _ in answering }).first
        }
        XCTAssertEqual(first(converted: false, stored: false), there)
        XCTAssertEqual(first(converted: true, stored: false), here)
        XCTAssertEqual(first(converted: true, stored: true, answering: false), there)
        XCTAssertEqual(first(converted: false, stored: false, answering: false), here)
        let track = Track(title: "Song", mediaLocator: there.locator, audioProperties: there.audioProperties)
        track.play(version: track.id, streamProperties: here.audioProperties)
        XCTAssertEqual(track.playing.audioProperties, here.audioProperties)
        XCTAssertEqual(track.audioProperties, there.audioProperties)
        track.play(version: track.id)
        XCTAssertEqual(track.playing.audioProperties, there.audioProperties)
    }

    func testTheNextVersionIsTriedOnceAndAFailureSaysWhy() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Self.wav.write(to: root.appending(path: "here.wav"))
        let silent = SilentSources(), preparation = AudioFilePreparationActor(remoteSources: silent)
        let song = UUID(), other = UUID()
        func request(_ locator: TrackMediaLocator, _ version: UUID) -> AudioPrepRequest {
            AudioPrepRequest(trackID: song, locator: locator, libraryPaths: LibraryPaths(rootURL: root), authorizedSourceRoots: [:],
                             titleForLog: "", versionID: version)
        }
        let there = request(.remote(RemoteTrackID(source: .new(), item: "a")), other)
        let resource = try await preparation.prepare(firstOf: [there, request(.managed(libraryRelativePath: "here.wav"), song)], patience: .milliseconds(200))
        XCTAssertEqual(resource.trackID, song)
        XCTAssertEqual(resource.versionID, song)
        resource.lease.release()
        XCTAssertEqual(silent.asked.value, 1)

        let nowhere = AudioFilePreparationActor()
        do {
            _ = try await nowhere.prepare(firstOf: [request(.managed(libraryRelativePath: "gone.wav"), song), there])
            XCTFail("nothing can be played")
        } catch { XCTAssertEqual(error as? RemoteAudioError, .noSource) }
    }

    func testTheQueueKeepsItsSongWhileAnotherVersionPlays() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Self.wav.write(to: root.appending(path: "here.wav"))
        let service = AVAudioPlaybackService(
            smartController: SmartPlaybackController(playbackHistoryStore: .inMemory(), preferenceStatsService: PreferenceStatsService()),
            libraryPaths: LibraryPaths(rootURL: root))
        defer { service.stop() }
        let there = RemoteTrackID(source: .new(), item: "a"), file = UUID()
        let track = Track(title: "Song", duration: 2, mediaLocator: .remote(there), libraryRootSnapshot: root.path)
        // The server is not connected, so the file is played.
        track.versions = [TrackAudioVersion(trackID: track.id, locator: .remote(there)),
                          TrackAudioVersion(trackID: file, locator: .managed(libraryRelativePath: "here.wav"))]
        service.playTracks([track], startingAt: 0, source: nil, startPolicy: .forceSequentialTemporary)
        let clock = ContinuousClock(), started = clock.now
        while service.currentTime == 0, clock.now - started < .seconds(5) { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertGreaterThan(service.currentTime, 0)
        XCTAssertEqual(service.currentTrack?.id, track.id)
        XCTAssertEqual(track.playing.trackID, file)
        XCTAssertEqual(track.mediaLocator, .remote(there), "the song itself is still the server's")
    }

    func testTimedLyricsBecomeLinesAndOthersAreLeftOut() async throws {
        let timed = SourceLyrics(lines: [.init(start: 61_250, text: "One"), .init(start: 3_600_000, text: "Two")])
        XCTAssertEqual(timed.lrc, "[01:01.250]One\n[60:00.000]Two")
        XCTAssertNil(SourceLyrics(lines: [.init(start: nil, text: "One")]).lrc)
        let short = SourceLyrics(lines: [.init(start: 1_000, text: "Hello there"), .init(start: 4_000, text: "Good night")])
        let text = try await LyricsTTMLConverter.ttml(from: XCTUnwrap(short.lrc), options: .init(applyOffsetTag: false))
        XCTAssertTrue(text.contains("Hello there"))
    }

    /// Two seconds of silence.
    private static var wav: Data {
        let bytes = 44_100 * 2 * 2 * 2
        var data = Data()
        func add<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8)); add(UInt32(36 + bytes)); data.append(contentsOf: Array("WAVEfmt ".utf8))
        add(UInt32(16)); add(UInt16(1)); add(UInt16(2)); add(UInt32(44_100)); add(UInt32(44_100 * 4)); add(UInt16(4)); add(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); add(UInt32(bytes))
        data.append(Data(count: bytes))
        return data
    }
}

/// Accepts the song and says nothing.
private nonisolated final class SilentSources: RemoteAudioLocating {
    let asked = Locked(0)
    func audio(of song: RemoteTrackID, quality: StreamQuality, from second: Int, into file: URL) throws -> any AudioByteSource {
        asked.value += 1
        return try RemoteAudioFile(localURL: file) {
            try await Task.sleep(for: .seconds(60))
            throw SourceError.timedOut
        }
    }
}

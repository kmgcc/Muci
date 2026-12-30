import Foundation
import Testing
@testable import MusicSources

@Suite struct RemoteAudioFileTests {
    static let song = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 9) })

    func open(_ server: TestServer, quality: StreamQuality = .original, allows: @escaping @Sendable (URL) -> Bool = { _ in true }) throws -> RemoteAudioFile {
        let port = server.port
        return try RemoteAudioFile(localURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), quality: quality, allows: allows) {
            URLRequest(url: URL(string: "http://127.0.0.1:\(port)/song")!)
        }
    }

    func read(_ file: RemoteAudioFile, _ offset: Int, _ count: Int) async throws -> Data {
        try await Task.detached {
            var result = Data()
            var buffer = [UInt8](repeating: 0, count: 65536)
            while result.count < count {
                let got = try file.read(at: Int64(offset + result.count), into: &buffer, count: min(buffer.count, count - result.count))
                if got == 0 { break }
                result.append(contentsOf: buffer[..<got])
            }
            return result
        }.value
    }

    @Test func readsWhileTheSongIsStillArriving() async throws {
        let server = try await TestServer(pace: 20_000) { _, _ in .file(Self.song) }
        let file = try open(server)
        defer { file.close() }
        #expect(try await read(file, 0, 100_000) == Self.song.prefix(100_000))
        #expect(!file.isComplete)
        #expect(try await read(file, 100_000, 5_000_000) == Self.song.dropFirst(100_000))
        #expect(try Data(contentsOf: file.localURL) == Self.song)
    }

    @Test func jumpingAheadAsksForThatPartAndTheRestStillArrives() async throws {
        let server = try await TestServer(pace: 20_000) { _, _ in .file(Self.song) }
        let file = try open(server)
        defer { file.close() }
        _ = try await read(file, 0, 1000)
        #expect(try await read(file, 2_000_000, 1000) == Self.song[2_000_000..<2_001_000])
        #expect(server.requests.count == 2)
        #expect(file.receivedBytes < 1_000_000)
        for _ in 0..<600 where !file.isComplete { try await Task.sleep(for: .milliseconds(10)) }
        #expect(file.isComplete)
        #expect(try Data(contentsOf: file.localURL) == Self.song)
    }

    @Test func goesOnWhereADroppedConnectionStopped() async throws {
        let server = try await TestServer { _, number in number < 3 ? .cut(Self.song, after: 700_000) : .file(Self.song) }
        let file = try open(server)
        defer { file.close() }
        #expect(try await read(file, 0, Self.song.count) == Self.song)
        #expect(server.requests.count == 3)
        #expect((server.requests[1].range?.from ?? 0) > 0)
    }

    @Test func aServerWithoutPartsIsReadFromTheStart() async throws {
        let server = try await TestServer(pace: 100_000) { _, _ in .whole(Self.song) }
        let file = try open(server)
        defer { file.close() }
        _ = try await read(file, 0, 1000)
        #expect(try await read(file, 2_000_000, 1000) == Self.song[2_000_000..<2_001_000])
        #expect(try await read(file, 0, Self.song.count) == Self.song)
    }

    @Test func aRefusalInWordsIsNotTakenForMusic() async throws {
        let server = try await TestServer { _, _ in .text(200, "application/json", "{}") }
        let file = try open(server)
        defer { file.close() }
        await #expect(throws: RemoteAudioFile.Failure.notAudio) { try await read(file, 0, 10) }
    }

    @Test func aMissingSongFailsAtOnce() async throws {
        let server = try await TestServer { _, _ in .text(404, "audio/flac", "") }
        let file = try open(server)
        defer { file.close() }
        await #expect(throws: RemoteAudioFile.Failure.refused(status: 404)) { try await read(file, 0, 10) }
        #expect(server.requests.count == 1)
    }

    @Test func aFileReplacedOnTheServerIsNotMixed() async throws {
        let server = try await TestServer { _, number in
            number == 1 ? .cut(Self.song, after: 500_000) : .file(Self.song.prefix(2_900_000))
        }
        let file = try open(server)
        defer { file.close() }
        await #expect(throws: RemoteAudioFile.Failure.changed) { try await read(file, 0, Self.song.count) }
    }

    @Test func waitingReadsCanBeGivenUp() async throws {
        let server = try await TestServer(pace: 1000) { _, _ in .file(Self.song) }
        let file = try open(server)
        defer { file.close() }
        _ = try file.length()
        let waiting = Task { try await read(file, 200_000, 10) }
        try await Task.sleep(for: .milliseconds(100))
        file.interruptReading()
        await #expect(throws: RemoteAudioFile.Failure.interrupted) { try await waiting.value }
        file.resumeReading()
        #expect(try await read(file, 0, 10) == Self.song.prefix(10))
    }

    @Test func aRedirectToAForeignHostIsNotFollowed() async throws {
        let server = try await TestServer { request, _ in request.path == "/song" ? .redirect("http://localhost:1/x") : .file(Self.song) }
        let file = try open(server) { $0.host() == "127.0.0.1" }
        defer { file.close() }
        await #expect(throws: RemoteAudioFile.Failure.refused(status: 302)) { try await read(file, 0, 10) }
    }

    @Test func aPausedDownloadWaitsAndGoesOn() async throws {
        let server = try await TestServer(pace: 20_000) { _, _ in .file(Self.song) }
        let file = try open(server)
        defer { file.close() }
        _ = try await Task.detached { try file.length() }.value
        file.setPaused(true)
        try await Task.sleep(for: .milliseconds(100))
        let held = file.receivedBytes
        try await Task.sleep(for: .milliseconds(300))
        #expect(file.receivedBytes == held && !file.isComplete)
        file.setPaused(false)
        for _ in 0..<300 where !file.isComplete { try await Task.sleep(for: .milliseconds(20)) }
        #expect(file.isComplete)
    }

    @Test func transcodesPlayBeforeEOFWithoutGuessingAByteRange() async throws {
        let server = try await TestServer(pace: 30_000) { _, _ in .chunked(Self.song) }
        let file = try open(server, quality: StreamQuality.standard[2])
        defer { file.close() }
        #expect(try await read(file, 0, 10_000) == Self.song.prefix(10_000))
        #expect(!file.isComplete)
        #expect(try await read(file, 2_900_000, 200_000) == Self.song.suffix(100_000))
        #expect(try file.length() == Int64(Self.song.count))
        #expect(file.isComplete)
        #expect(try await read(file, 500, 50) == Self.song[500..<550])
        #expect(server.requests.count == 1)
    }

    @Test func anOriginalStillRequiresAByteCount() async throws {
        let server = try await TestServer { _, _ in .chunked(Self.song.prefix(100)) }
        let file = try open(server)
        defer { file.close() }
        await #expect(throws: RemoteAudioFile.Failure.unknownLength) { try await read(file, 0, 1) }
    }

    @Test func retryingATranscodeVerifiesThePrefix() async throws {
        for changed in [false, true] {
            let server = try await TestServer { _, number in
                if number == 1 { return .cut(Self.song, after: 50_000) }
                var data = Self.song
                if changed { data[0] ^= 1 }
                return .whole(data)
            }
            let file = try open(server, quality: StreamQuality.standard[1])
            defer { file.close() }
            if changed {
                await #expect(throws: RemoteAudioFile.Failure.changed) { try await read(file, 0, Self.song.count) }
            } else {
                #expect(try await read(file, 0, Self.song.count) == Self.song)
            }
            #expect(server.requests.count == 2)
            #expect(server.requests.allSatisfy { $0.range == nil })
        }
    }

    @Test func rangesMerge() {
        var ranges = ByteRanges()
        ranges.insert(0..<10); ranges.insert(20..<30); ranges.insert(10..<15)
        #expect(ranges.ranges == [0..<15, 20..<30])
        #expect(ranges.end(from: 5) == 15 && ranges.end(from: 17) == 17 && ranges.nextStart(after: 5) == 20)
        ranges.insert(12..<25)
        #expect(ranges.ranges == [0..<30] && ranges.count == 30)
    }
}

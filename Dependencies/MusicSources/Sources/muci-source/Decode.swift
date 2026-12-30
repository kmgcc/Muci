import CryptoKit
import Foundation
import MusicSources

/// `kmg_audio_stream` of the codec library.
private struct CodecStream {
    var context: UnsafeMutableRawPointer?
    var read: @convention(c) (UnsafeMutableRawPointer?, Int64, UnsafeMutablePointer<UInt8>?, Int32) -> Int32
    var size: Int64
}

private struct Codec {
    let openStream: @convention(c) (UnsafeRawPointer) -> UnsafeMutableRawPointer?
    let openFile: @convention(c) (UnsafePointer<CChar>, Int32, Int32) -> UnsafeMutableRawPointer?
    let info: @convention(c) (UnsafeMutableRawPointer) -> UnsafePointer<CChar>
    let read: @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<Float>, Int32) -> Int32
    let seek: @convention(c) (UnsafeMutableRawPointer, Int64) -> Int32
    let close: @convention(c) (UnsafeMutableRawPointer) -> Void
    let error: @convention(c) () -> UnsafePointer<CChar>

    struct Missing: Error { let name: String }

    init(_ path: String) throws {
        guard let library = dlopen(path, RTLD_NOW | RTLD_LOCAL) else { throw Missing(name: String(cString: dlerror())) }
        func symbol<T>(_ name: String) throws -> T {
            guard let pointer = dlsym(library, name) else { throw Missing(name: name) }
            return unsafeBitCast(pointer, to: T.self)
        }
        openStream = try symbol("kmg_audio_open_stream")
        openFile = try symbol("kmg_audio_open")
        info = try symbol("kmg_audio_info")
        read = try symbol("kmg_audio_read")
        seek = try symbol("kmg_audio_seek")
        close = try symbol("kmg_audio_close")
        error = try symbol("kmg_audio_error")
    }

    /// Hash of the next `frames` frames, and how many there were.
    func hash(_ handle: UnsafeMutableRawPointer, frames: Int, channels: Int) -> (String, Int) {
        var hasher = SHA256()
        var buffer = [Float](repeating: 0, count: 8192 * channels)
        var done = 0
        while done < frames {
            let got = read(handle, &buffer, Int32(min(8192, frames - done)))
            if got < 0 { print("read failed:", String(cString: error())) }
            if got <= 0 { break }
            buffer.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[..<(Int(got) * channels * 4)])) }
            done += Int(got)
        }
        return (hasher.finalize().prefix(6).map { String(format: "%02x", $0) }.joined(), done)
    }
}

/// Decodes a song while it arrives, jumps to three quarters of it, and then
/// compares both with the same positions of the finished file.
func decode(_ file: RemoteAudioFile, library: String) throws {
    struct Info: Decodable { var sampleRate: Int; var channels: Int; var frames: Int64; var codec: String }
    let codec = try Codec(library)
    let clock = ContinuousClock(), start = clock.now
    var stream = CodecStream(context: Unmanaged.passUnretained(file).toOpaque(), read: { context, offset, buffer, count in
        let file = Unmanaged<RemoteAudioFile>.fromOpaque(context!).takeUnretainedValue()
        return (try? file.read(at: offset, into: buffer!, count: Int(count))).map(Int32.init) ?? -1
    }, size: try file.length())
    guard let handle = codec.openStream(&stream) else { return print("open failed:", String(cString: codec.error())) }
    let info = try JSONDecoder().decode(Info.self, from: Data(String(cString: codec.info(handle)).utf8))
    let second = info.sampleRate

    func report(_ what: String, _ result: (String, Int), since: ContinuousClock.Instant) {
        print(what, "\(result.1) frames", result.0, "after \(since.duration(to: clock.now))", "received \(file.receivedBytes)/\(stream.size)")
    }
    print(info.codec, "\(info.sampleRate) Hz", "\(Double(info.frames) / Double(second)) s")
    let head = codec.hash(handle, frames: second, channels: info.channels)
    report("first second:", head, since: start)
    let far = info.frames * 3 / 4, jump = clock.now
    guard codec.seek(handle, far) == 0 else { return print("seek failed:", String(cString: codec.error())) }
    let tail = codec.hash(handle, frames: second, channels: info.channels)
    report("after a jump:", tail, since: jump)
    codec.close(handle)

    while !file.isComplete { usleep(20_000) }
    guard let whole = file.localURL.path.withCString({ codec.openFile($0, -1, 1) }) else { return print("local open failed") }
    let sameHead = codec.hash(whole, frames: second, channels: info.channels) == head
    _ = codec.seek(whole, far)
    let sameTail = codec.hash(whole, frames: second, channels: info.channels) == tail
    codec.close(whole)
    print("same as the finished file:", sameHead && sameTail)
}

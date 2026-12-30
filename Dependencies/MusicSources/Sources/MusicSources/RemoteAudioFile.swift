import Foundation
import PluginKit

/// A song's file on a server, read like a file on disk while it is still
/// arriving. What has arrived is kept in one local file; reading ahead of it
/// or jumping elsewhere asks the server for that part.
///
/// Reads block until the bytes are there, so they belong on a decoding
/// thread, never on the playback pipeline's queue or the main thread.
///
/// The download keeps the object alive: whoever opens a file closes it.
///
/// `@unchecked Sendable`: every stored property is guarded by `condition`.
public final class RemoteAudioFile: NSObject, @unchecked Sendable {
    public enum Failure: Error, Equatable, Sendable {
        /// The server answered with something that is not the song.
        case refused(status: Int)
        case notAudio
        /// The request could not even be made.
        case source(SourceError)
        /// A file request needs a reliable size to read in parts.
        case unknownLength
        /// The file on the server is not the one reading started with.
        case changed
        case unreachable
        case interrupted
        case storage
    }

    /// Makes the request for the song's audio; asked again after a failure,
    /// because an address may have expired.
    public typealias Locate = @Sendable () async throws -> URLRequest

    /// Waiting this far ahead of the download costs less than a new request.
    private static let nearby: Int64 = 512 * 1024
    /// About a minute without an answer before the song is given up.
    private static let retryDelays: [TimeInterval] = [0.5, 1, 2, 4, 8, 15, 15, 15]

    public let localURL: URL
    private let locate: Locate
    /// A fresh encode cannot be resumed with byte ranges from an earlier one.
    private let sequential: Bool
    private let allows: @Sendable (URL) -> Bool
    private let condition = NSCondition()
    private let handle: FileHandle
    private var session: URLSession!

    private var total: Int64?
    private var present = ByteRanges()
    private var failure: Failure?
    private var interrupted = false
    private var closed = false
    private var paused = false
    private var servesParts = true
    private var retries = 0
    /// The request that is running. An answer to an earlier one is dropped.
    private var generation = 0
    private var task: URLSessionDataTask?
    /// A request is running or about to be sent.
    private var active = false
    private var writeOffset: Int64 = 0

    /// Match the plugin's stream quality. Originals use byte ranges and a
    /// known size. Converted streams are readable as they arrive, in order.
    public init(localURL: URL, quality: StreamQuality = .original,
                allows: @escaping @Sendable (URL) -> Bool = { _ in true }, locate: @escaping Locate) throws {
        self.localURL = localURL
        sequential = quality != .original
        servesParts = quality == .original
        self.locate = locate
        self.allows = allows
        guard FileManager.default.createFile(atPath: localURL.path, contents: nil),
              let handle = try? FileHandle(forUpdating: localURL) else { throw Failure.storage }
        self.handle = handle
        super.init()
        let configuration = URLSessionConfiguration.ephemeral
        // Between two pieces of data, not for the whole song.
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 24 * 3600
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        condition.withLock { start(at: 0) }
    }

    /// Stops the download and every read. The local file stays.
    public func close() {
        condition.withLock {
            guard !closed else { return }
            closed = true
            generation += 1
            task = nil
            condition.broadcast()
        }
        session.invalidateAndCancel()
    }

    /// Ends the reads that are waiting now, so a jump need not wait for data
    /// nobody wants any more. `resumeReading` lets reads through again.
    public func interruptReading() { condition.withLock { interrupted = true; condition.broadcast() } }
    public func resumeReading() { condition.withLock { interrupted = false } }

    /// Leaves the connection to more urgent downloads. A paused request does
    /// not time out; if the server hangs up meanwhile, it is made again.
    public func setPaused(_ paused: Bool) {
        condition.withLock {
            guard self.paused != paused else { return }
            self.paused = paused
            if paused { task?.suspend() } else { task?.resume() }
        }
    }

    public var isComplete: Bool { condition.withLock { total.map { present.contains(0..<$0) } ?? false } }
    /// Why no more will arrive; nil while the song is on its way or here.
    public var problem: Failure? { condition.withLock { failure } }
    /// What has arrived so far.
    public var receivedBytes: Int64 { condition.withLock { present.count } }

    /// Bytes that can be read from `offset` without waiting.
    public func available(at offset: Int64) -> Int64 { condition.withLock { present.end(from: offset) - offset } }

    /// Exact byte count. For a live transcode without Content-Length this
    /// waits for EOF. Playback can read from offset zero without asking.
    public func length() throws -> Int64 {
        condition.lock()
        defer { condition.unlock() }
        while true {
            if let total { return total }
            try check()
            condition.wait()
        }
    }

    /// Reads up to `count` bytes at `offset`; 0 only at the end of the file.
    public func read(at offset: Int64, into buffer: UnsafeMutableRawPointer, count: Int) throws -> Int {
        condition.lock()
        defer { condition.unlock() }
        while true {
            try check()
            if let total, offset >= total { return 0 }
            let ready = present.end(from: offset) - offset
            if ready > 0 {
                let wanted = Int(min(Int64(count), ready))
                let got = pread(handle.fileDescriptor, buffer, wanted, off_t(offset))
                guard got > 0 else { throw Failure.storage }
                return got
            }
            // Without parts the only way on is to wait for what is coming.
            if total != nil, servesParts, !active || offset < writeOffset || offset > writeOffset + Self.nearby {
                start(at: offset)
            }
            condition.wait()
        }
    }

    private func check() throws {
        if closed || interrupted { throw Failure.interrupted }
        if let failure { throw failure }
    }

    // MARK: Requests. All called with `condition` held.

    private func start(at offset: Int64, after delay: TimeInterval = 0) {
        generation += 1
        let generation = generation
        task?.cancel()
        // Reads near here wait instead of asking again.
        writeOffset = offset
        task = nil
        active = true
        let end = total.map { present.nextStart(after: offset) ?? $0 }
        Task { [weak self, locate] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard self?.condition.withLock({ self?.generation == generation }) == true else { return }
            let request: URLRequest
            do { request = try await locate() } catch {
                self?.condition.withLock {
                    guard self?.generation == generation else { return }
                    if case SourceError.unreachable = error { self?.retry() }
                    else if case SourceError.timedOut = error { self?.retry() }
                    else if let error = error as? SourceError { self?.fail(.source(error)) }
                    else { self?.fail(.refused(status: 0)) }
                }
                return
            }
            self?.condition.withLock { self?.send(request, from: offset, to: end, generation: generation) }
        }
    }

    private func send(_ request: URLRequest, from offset: Int64, to end: Int64?, generation: Int) {
        guard self.generation == generation, !closed else { return }
        var request = request
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if !sequential && (offset > 0 || end != nil) {
            request.setValue("bytes=\(offset)-" + (end.map { String($0 - 1) } ?? ""), forHTTPHeaderField: "Range")
        }
        let task = session.dataTask(with: request)
        task.taskDescription = String(generation)
        self.task = task
        if !paused { task.resume() }
    }

    private func fail(_ failure: Failure) {
        self.failure = failure
        generation += 1
        task?.cancel()
        task = nil
        active = false
        condition.broadcast()
    }

    private func retry() {
        guard retries < Self.retryDelays.count else { return fail(.unreachable) }
        let delay = Self.retryDelays[retries]
        retries += 1
        start(at: servesParts ? writeOffset : 0, after: delay)
    }

    /// Goes on with the first part still missing, from here on and then from
    /// the start, until the whole song is here.
    private func fillNextGap() {
        guard let total else { return }
        let next = present.end(from: writeOffset)
        if next < total { return start(at: next) }
        let first = present.end(from: 0)
        if first < total { start(at: first) } else { active = false }
    }

    private func isCurrent(_ task: URLSessionTask) -> Bool {
        !closed && failure == nil && task.taskDescription == String(generation)
    }
}

extension RemoteAudioFile: URLSessionDataDelegate {
    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                           newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(RedirectGuard(allows: allows).redirected(request, from: response.url))
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                           completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        condition.lock()
        defer { condition.unlock() }
        guard isCurrent(dataTask), let response = response as? HTTPURLResponse else { return completionHandler(.cancel) }
        func stop(_ reason: Failure) { fail(reason); completionHandler(.cancel) }

        switch response.statusCode {
        case 200, 206: break
        case 408, 429, 500...: retry(); return completionHandler(.cancel)
        case let status: return stop(.refused(status: status))
        }
        // A service that turns the request down may still answer 200, in words.
        let type = response.mimeType?.lowercased() ?? ""
        guard !type.hasPrefix("text/"), !type.hasSuffix("json"), !type.hasSuffix("xml") else { return stop(.notAudio) }

        if sequential {
            guard response.statusCode == 200 else { return stop(.refused(status: response.statusCode)) }
            let size = response.expectedContentLength
            if size == 0 { return stop(.notAudio) }
            if size > 0 {
                guard (total == nil || total == size), size >= present.count else { return stop(.changed) }
                total = size
            }
            condition.broadcast()
            return completionHandler(.allow)
        }

        let size: Int64
        if response.statusCode == 206 {
            // Content-Range: bytes 0-99/1234
            let parts = (response.value(forHTTPHeaderField: "Content-Range") ?? "").split(whereSeparator: { " -/".contains($0) })
            guard parts.count == 4, let from = Int64(parts[1]), from == writeOffset, let whole = Int64(parts[3]) else {
                return stop(.unknownLength)
            }
            size = whole
        } else {
            size = response.expectedContentLength
            guard size > 0 else { return stop(.unknownLength) }
            if writeOffset > 0 { servesParts = false; writeOffset = 0 }
        }
        guard total == nil || total == size else { return stop(.changed) }
        total = size
        condition.broadcast()
        completionHandler(.allow)
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        condition.lock()
        defer { condition.unlock() }
        guard isCurrent(dataTask) else { return }
        // A retry starts the encoder again. Only join the streams if the
        // entire prefix agrees. Replaying old bytes is not retry progress.
        var skip = 0
        if sequential {
            if let total, Int64(data.count) > total - writeOffset { return fail(.changed) }
            skip = Int(min(Int64(data.count), present.count - writeOffset))
            if skip > 0 {
                var prefix = Data(count: skip)
                let read = prefix.withUnsafeMutableBytes { pread(handle.fileDescriptor, $0.baseAddress, skip, off_t(writeOffset)) }
                guard read == skip else { return fail(.storage) }
                guard prefix == data.prefix(skip) else { return fail(.changed) }
                writeOffset += Int64(skip)
                if skip == data.count { return }
            }
        }
        let written = data.withUnsafeBytes { bytes in
            pwrite(handle.fileDescriptor, bytes.baseAddress?.advanced(by: skip), bytes.count - skip, off_t(writeOffset))
        }
        guard written == data.count - skip else { return fail(.storage) }
        present.insert(writeOffset..<writeOffset + Int64(written))
        writeOffset += Int64(written)
        retries = 0
        condition.broadcast()
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        condition.lock()
        defer { condition.unlock() }
        guard isCurrent(task) else { return }
        if error != nil {
            retry()
        } else if sequential {
            guard writeOffset > 0 else { return fail(.notAudio) }
            guard writeOffset == present.count, total == nil || total == writeOffset else { return fail(.changed) }
            total = writeOffset
            active = false
        } else {
            fillNextGap()
        }
        condition.broadcast()
    }
}

/// Sorted, separate ranges of bytes.
struct ByteRanges: Equatable {
    private(set) var ranges: [Range<Int64>] = []
    var count: Int64 { ranges.reduce(0) { $0 + $1.upperBound - $1.lowerBound } }

    mutating func insert(_ new: Range<Int64>) {
        guard !new.isEmpty else { return }
        var merged = new
        var result: [Range<Int64>] = []
        for range in ranges {
            if range.upperBound < merged.lowerBound || range.lowerBound > merged.upperBound { result.append(range) }
            else { merged = min(range.lowerBound, merged.lowerBound)..<max(range.upperBound, merged.upperBound) }
        }
        result.append(merged)
        ranges = result.sorted { $0.lowerBound < $1.lowerBound }
    }

    func contains(_ range: Range<Int64>) -> Bool { range.isEmpty || end(from: range.lowerBound) >= range.upperBound }

    /// Where the bytes present at `offset` end; `offset` itself when none are.
    func end(from offset: Int64) -> Int64 { ranges.first { $0.contains(offset) }?.upperBound ?? offset }

    func nextStart(after offset: Int64) -> Int64? { ranges.first { $0.lowerBound > offset }?.lowerBound }
}

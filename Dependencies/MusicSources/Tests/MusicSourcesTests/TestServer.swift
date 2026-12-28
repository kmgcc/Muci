import Foundation
import Network

/// A small HTTP server on this Mac that can be slow, forgetful or rude.
final class TestServer: @unchecked Sendable {
    struct Request { var path: String; var range: (from: Int, to: Int?)?; var body = "" }
    enum Reply {
        case file(Data)
        /// Ignores `Range`.
        case whole(Data)
        /// A live MP3 encoder cannot announce the final length.
        case chunked(Data)
        /// Hangs up after this many bytes of the answer.
        case cut(Data, after: Int)
        case text(Int, String, String)
        case redirect(String)
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "test-server")
    private let lock = NSLock()
    private var seen: [Request] = []
    private let answer: @Sendable (Request, Int) -> Reply
    /// Bytes per 10 ms; nil is full speed.
    private let pace: Int?
    var port: UInt16 { listener.port!.rawValue }
    var requests: [Request] { lock.withLock { seen } }

    init(pace: Int? = nil, answer: @escaping @Sendable (Request, _ number: Int) -> Reply) async throws {
        self.pace = pace
        self.answer = answer
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        await withCheckedContinuation { (ready: CheckedContinuation<Void, Never>) in
            listener.stateUpdateHandler = { if case .ready = $0 { ready.resume() } }
            listener.newConnectionHandler = { [weak self] in self?.accept($0) }
            listener.start(queue: queue)
        }
    }

    deinit { listener.cancel() }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(Data(), on: connection)
    }

    /// A body may come after its head.
    private func receive(_ sofar: Data, on connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] more, _, _, _ in
            guard let self, let more else { return connection.cancel() }
            let data = sofar + more
            let lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\r\n")
            let length = lines.first { $0.lowercased().hasPrefix("content-length:") }.flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) }
            let head = data.range(of: Data("\r\n\r\n".utf8))?.upperBound
            guard let head, data.count - head >= length ?? 0 else { return self.receive(data, on: connection) }
            var request = Request(path: String(lines[0].split(separator: " ")[1]))
            if let range = lines.first(where: { $0.lowercased().hasPrefix("range: bytes=") }) {
                let ends = range.dropFirst("range: bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
                request.range = (Int(ends[0])!, Int(ends[1]))
            }
            request.body = lines.firstIndex(of: "").map { lines[($0 + 1)...].joined(separator: "\r\n") } ?? ""
            let number = self.lock.withLock { self.seen.append(request); return self.seen.count }
            self.send(self.answer(request, number), to: request, on: connection)
        }
    }

    private func send(_ reply: Reply, to request: Request, on connection: NWConnection) {
        var head: String, body: Data, limit: Int?
        func part(_ data: Data) -> (String, Data) {
            guard let range = request.range else {
                return ("HTTP/1.1 200 OK\r\nContent-Type: audio/flac\r\nContent-Length: \(data.count)\r\n", data)
            }
            let end = min(range.to ?? data.count - 1, data.count - 1)
            return ("HTTP/1.1 206 Partial Content\r\nContent-Type: audio/flac\r\nContent-Range: bytes \(range.from)-\(end)/\(data.count)\r\nContent-Length: \(end - range.from + 1)\r\n",
                    data[range.from...end])
        }
        switch reply {
        case .file(let data): (head, body) = part(data)
        case .whole(let data): (head, body) = ("HTTP/1.1 200 OK\r\nContent-Type: audio/flac\r\nContent-Length: \(data.count)\r\n", data)
        case .chunked(let data):
            head = "HTTP/1.1 200 OK\r\nContent-Type: audio/mpeg\r\nTransfer-Encoding: chunked\r\n"
            body = Data()
            for start in stride(from: 0, to: data.count, by: 4096) {
                let chunk = data.dropFirst(start).prefix(4096)
                body.append(contentsOf: "\(String(chunk.count, radix: 16))\r\n".utf8)
                body.append(chunk)
                body.append(contentsOf: "\r\n".utf8)
            }
            body.append(contentsOf: "0\r\n\r\n".utf8)
        case .cut(let data, let after): (head, body) = part(data); limit = after
        case .text(let status, let type, let text):
            body = Data(text.utf8)
            head = "HTTP/1.1 \(status) X\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n"
        case .redirect(let to): (head, body) = ("HTTP/1.1 302 Found\r\nLocation: \(to)\r\nContent-Length: 0\r\n", Data())
        }
        connection.send(content: Data((head + "Connection: close\r\n\r\n").utf8), completion: .idempotent)
        push(Data(limit.map { body.prefix($0) } ?? body), on: connection)
    }

    private func push(_ data: Data, on connection: NWConnection) {
        guard let pace, data.count > pace else {
            return connection.send(content: data, isComplete: true, completion: .contentProcessed { [queue] _ in
                // Hanging up at once can take back what the other side has not read yet.
                queue.asyncAfter(deadline: .now() + .milliseconds(200)) { connection.cancel() }
            })
        }
        connection.send(content: data.prefix(pace), completion: .contentProcessed { [self] error in
            guard error == nil else { return connection.cancel() }
            queue.asyncAfter(deadline: .now() + .milliseconds(10)) { self.push(Data(data.dropFirst(pace)), on: connection) }
        })
    }
}

import Foundation
import MuciLibraryStore

/// Muci Sync, which runs beside a Navidrome server. The interface is
/// described in the service's own repository, `docs/api.md`.
public struct MuciSyncService: DeviceSyncService {
    public static let kind = "muci-sync"
    /// Where it listens unless it was told otherwise.
    public static let port = 4534

    /// Proves the account to the service, which asks Navidrome about it. The
    /// password itself is not sent.
    public struct SignIn: Sendable {
        public var username: String
        public var token: String
        public var salt: String

        public init(username: String, token: String, salt: String) {
            self.username = username
            self.token = token
            self.salt = salt
        }
    }

    public struct Connection: Sendable, Decodable {
        public var deviceID: String
        public var token: String
        public var epoch: String

        private enum CodingKeys: String, CodingKey { case deviceID = "device_id", token, epoch }
    }

    private let address: URL
    private let token: String
    private let session: URLSession

    /// `token`: what this device was given when it connected.
    public init(address: URL, token: String) {
        self.init(address: address, token: token, timeout: 30)
    }

    private init(address: URL, token: String, timeout: TimeInterval) {
        self.address = address
        self.token = token
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.httpCookieStorage = nil
        session = URLSession(configuration: configuration, delegate: StaysThere(), delegateQueue: nil)
    }

    /// No request can be made afterwards.
    public func close() { session.finishTasksAndInvalidate() }

    // MARK: Connecting

    public struct Info: Sendable, Decodable {
        /// Tells one service from another; older ones have none.
        public var id, name: String?
        fileprivate var service: String
        fileprivate var api: Int
    }

    /// What answers at this address, if it is Muci Sync.
    public static func info(_ address: URL, timeout: TimeInterval = 5) async throws -> Info? {
        let service = MuciSyncService(address: address, token: "", timeout: timeout)
        defer { service.close() }
        guard let data = try? await service.request("GET", "v1/info"), let info = try? JSONDecoder().decode(Info.self, from: data) else { return nil }
        return info.service == "muci-sync" && info.api == 1 ? info : nil
    }

    /// `deviceID`: the one this device had before, if any.
    public static func connect(_ address: URL, signIn: SignIn, deviceName: String, deviceID: String?) async throws -> Connection {
        struct Body: Encodable { var username, token, salt, device_name: String; var device_id: String? }
        let service = MuciSyncService(address: address, token: "")
        defer { service.close() }
        let body = Body(username: signIn.username, token: signIn.token, salt: signIn.salt, device_name: deviceName, device_id: deviceID)
        return try service.decode(Connection.self, from: try await service.request("POST", "v1/devices", body: JSONEncoder().encode(body)))
    }

    /// Takes this device off the account's list.
    public func disconnect(_ deviceID: String) async throws { _ = try await request("DELETE", "v1/devices/" + deviceID) }

    // MARK: Records

    private struct Page: Decodable {
        var records: [Record]?
        var next: Int64
        var more: Bool?
        var epoch: String
    }

    private struct Record: Decodable {
        var collection: String
        var key: String
        var value: DeviceSyncValue?
        var deleted: Bool
        var modified: Int64
        var seq: Int64
        var isReadable: Bool

        private enum CodingKeys: String, CodingKey { case collection, key, value, deleted, modified = "modified_at", seq }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            collection = try values.decode(String.self, forKey: .collection)
            key = try values.decode(String.self, forKey: .key)
            deleted = try values.decodeIfPresent(Bool.self, forKey: .deleted) ?? false
            modified = try values.decode(Int64.self, forKey: .modified)
            seq = try values.decode(Int64.self, forKey: .seq)
            // Other kinds of data look different.
            value = try? values.decodeIfPresent(DeviceSyncValue.self, forKey: .value)
            isReadable = deleted || value != nil
        }

        var known: DeviceSyncRecord? {
            guard isReadable, let key = DeviceSyncKey(collection: collection, key: key) else { return nil }
            return DeviceSyncRecord(key: key, value: deleted ? nil : value, modifiedAt: modified, seq: seq)
        }
    }

    public func changes(after position: Int64, epoch: String?, full: Bool) async throws -> DeviceSyncPage {
        var query = [URLQueryItem(name: "since", value: String(position))]
        if let epoch { query.append(URLQueryItem(name: "epoch", value: epoch)) }
        if full { query.append(URLQueryItem(name: "full", value: "1")) }
        let page = try decode(Page.self, from: try await request("GET", "v1/changes", query: query))
        return DeviceSyncPage(records: (page.records ?? []).compactMap(\.known), next: page.next, hasMore: page.more ?? false, epoch: page.epoch)
    }

    private struct Changes: Encodable {
        struct Change: Encodable {
            var collection, key: String
            var base, modified_at: Int64
            var value: DeviceSyncValue?
            var files: [String]?
            var deleted: Bool?
        }
        var epoch: String
        var now: Int64
        var changes: [Change]
    }

    private struct Answers: Decodable {
        struct Answer: Decodable {
            var status: String
            var seq: Int64?
            var current: Record?
            var missing: [String]?
        }
        var results: [Answer]
    }

    public func send(_ changes: [DeviceSyncChange], epoch: String) async throws -> [DeviceSyncAnswer] {
        let encoder = JSONEncoder()
        // The service tells equal values by their text.
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let body = try encoder.encode(Changes(epoch: epoch, now: LibraryStore.nowMs(), changes: changes.map {
            .init(collection: $0.key.collection, key: $0.key.key, base: $0.base, modified_at: $0.modifiedAt, value: $0.value,
                  files: $0.value?.hash.map { [$0] }, deleted: $0.value == nil ? true : nil)
        }))
        let answers = try decode(Answers.self, from: try await request("POST", "v1/changes", body: body)).results
        guard answers.count == changes.count else { throw DeviceSyncProblem.failed("\(answers.count) answers for \(changes.count) changes") }
        return answers.map { answer in
            switch answer.status {
            case "stored": .outcome(.stored(seq: answer.seq ?? 0))
            case "missing_files": .needsFiles(answer.missing ?? [])
            default: .outcome(.conflict(answer.current?.known))
            }
        }
    }

    // MARK: Files

    public func file(_ hash: String) async throws -> Data { try await request("GET", "v1/files/" + hash) }

    public func file(_ hash: String, to place: URL) async throws {
        let found: URL, response: URLResponse
        do {
            (found, response) = try await Self.permitted { try await session.download(for: request("GET", "v1/files/" + hash, [], type: nil)) }
        } catch { throw Self.problem(error) }
        defer { try? FileManager.default.removeItem(at: found) }
        try Self.check(response) { (try? Data(contentsOf: found)) ?? Data() }
        try FileManager.default.moveItem(at: found, to: place)
    }

    public func sendFile(_ hash: String, _ content: DeviceSyncContent) async throws {
        switch content {
        case .data(let data): _ = try await request("PUT", "v1/files/" + hash, body: data, type: "application/octet-stream")
        case .file(let url):
            let data: Data, response: URLResponse
            do {
                (data, response) = try await Self.permitted {
                    try await session.upload(for: request("PUT", "v1/files/" + hash, [], type: "application/octet-stream"), fromFile: url)
                }
            } catch { throw Self.problem(error) }
            try Self.check(response) { data }
        }
    }

    // MARK: Devices

    public struct Device: Sendable, Equatable, Identifiable {
        public var id: String
        public var name: String
        /// In milliseconds since 1970.
        public var seenAt: Int64?
        public var isThis: Bool
    }

    private struct Devices: Decodable {
        struct Entry: Decodable { var id, name: String; var last_seen_at: Int64? }
        var devices: [Entry]
        var this: String
        var addresses: [String]?
    }

    /// By which the service can be reached, on the local network and elsewhere.
    public func addresses() async throws -> [URL] {
        (try decode(Devices.self, from: try await request("GET", "v1/devices")).addresses ?? []).compactMap(URL.init(string:)).filter {
            $0.scheme == "http" && $0.host()?.isEmpty == false
        }
    }

    /// All devices of the account.
    public func devices() async throws -> [Device] {
        let answer = try decode(Devices.self, from: try await request("GET", "v1/devices"))
        return answer.devices.map { Device(id: $0.id, name: $0.name, seenAt: $0.last_seen_at, isThis: $0.id == answer.this) }
    }

    // MARK: Requests

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) } catch { throw DeviceSyncProblem.otherService }
    }

    private func request(_ method: String, _ path: String, _ query: [URLQueryItem], type: String?) -> URLRequest {
        var request = URLRequest(url: query.isEmpty ? address.appending(path: path) : address.appending(path: path).appending(queryItems: query))
        request.httpMethod = method
        if !token.isEmpty { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        if let type { request.setValue(type, forHTTPHeaderField: "Content-Type") }
        return request
    }

    private func request(_ method: String, _ path: String, query: [URLQueryItem] = [], body: Data? = nil, type: String = "application/json") async throws -> Data {
        let request = request(method, path, query, type: body == nil ? nil : type)
        let data: Data, response: URLResponse
        do {
            (data, response) = try await Self.permitted {
                if let body { try await session.upload(for: request, from: body) } else { try await session.data(for: request) }
            }
        } catch { throw Self.problem(error) }
        try Self.check(response) { data }
        return data
    }

    /// macOS now and then fails to read the App's exception for Tailscale
    /// addresses and refuses one request. A public address is refused again.
    private static func permitted<T>(_ send: () async throws -> T) async throws -> T {
        do { return try await send() } catch let error as URLError where error.code == .appTransportSecurityRequiresSecureConnection {
            return try await send()
        }
    }

    private static func problem(_ error: any Error) -> any Error {
        switch (error as? URLError)?.code {
        case nil: error
        case .cancelled: CancellationError()
        case .appTransportSecurityRequiresSecureConnection: DeviceSyncProblem.needsSecureAddress
        case .notConnectedToInternet: DeviceSyncProblem.offline
        default: DeviceSyncProblem.unreachable
        }
    }

    private static func check(_ response: URLResponse, _ body: () -> Data) throws {
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw DeviceSyncProblem.otherService }
        if (200..<300).contains(status) { return }
        struct Trouble: Decodable { var error: String }
        throw switch (try? JSONDecoder().decode(Trouble.self, from: body()))?.error {
        case "wrong_sign_in": DeviceSyncProblem.wrongSignIn
        case "signed_out": DeviceSyncProblem.signedOut
        case "too_many_attempts": DeviceSyncProblem.tooManyAttempts
        case "navidrome_unreachable": DeviceSyncProblem.serverUnreachable
        case "resync": DeviceSyncProblem.resync
        case "not_found": DeviceSyncProblem.notFound
        case "too_large": DeviceSyncProblem.tooLarge
        case "disk_full": DeviceSyncProblem.noSpace
        case let code?: DeviceSyncProblem.failed(code)
        // A proxy in front of it, or something else altogether.
        case nil: [502, 503, 504].contains(status) ? DeviceSyncProblem.unreachable : .otherService
        }
    }
}

/// The token goes nowhere else.
private final class StaysThere: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}

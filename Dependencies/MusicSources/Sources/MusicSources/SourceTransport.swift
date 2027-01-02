import Foundation
import PluginKit

/// Muci's side of a connection: picks the route, signs the request, sends it
/// and keeps it to the hosts the plugin may reach. The plugin sees neither the
/// password nor the address.
///
/// `@unchecked Sendable`: `route` is guarded by `lock`.
public final class SourceTransport: PluginHost, @unchecked Sendable {
    public typealias Password = @Sendable () async throws -> String

    private static let bodyLimit = 32 * 1024 * 1024

    public let connection: SourceConnection
    private let permissions: PluginPermissions
    private let authorizer: (any RequestAuthorizing)?
    private let password: Password
    private let session: URLSession
    private let lock = NSLock()
    private var route: URL?

    /// `password` is asked for each request and may read the Keychain.
    public init(_ connection: SourceConnection, plugin: any MuciPlugin, password: @escaping Password) {
        self.connection = connection
        self.password = password
        let permitted = plugin.descriptor.permissions, routes = connection.routes
        permissions = permitted
        authorizer = plugin.authorizer
        route = connection.routes.first
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.httpCookieStorage = nil
        session = URLSession(configuration: configuration, delegate: RedirectGuard {
            Self.allows($0, routes: routes, permissions: permitted)
        }, delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    public var account: String { connection.account }

    /// Another way to the same server. Items, queue and cache stay as they are.
    public func use(_ route: URL) {
        guard connection.routes.contains(route) else { return }
        lock.withLock { self.route = route }
    }

    /// Whether audio or pictures may be loaded from `url`.
    public func allows(_ url: URL) -> Bool { Self.allows(url, routes: connection.routes, permissions: permissions) }

    private static func allows(_ url: URL, routes: [URL], permissions: PluginPermissions) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host()?.lowercased() else { return false }
        if permissions.connection, routes.contains(where: { $0.host()?.lowercased() == host }) { return true }
        return permissions.allows(host: host)
    }

    /// The finished request over the route in use, for `RemoteAudioFile` and
    /// pictures as well. Made anew each time, since a sign-in may expire.
    public func urlRequest(for request: PluginRequest) async throws -> URLRequest {
        var request = request
        let address: String
        switch request.address {
        case .path(let path):
            guard permissions.connection, let route = lock.withLock({ route }) else {
                throw SourceError.setup("no server address")
            }
            if let authorizer {
                authorizer.authorize(&request, with: SourceCredentials(account: account, password: try await password()))
            }
            let base = route.absoluteString
            address = base + (base.hasSuffix("/") ? "" : "/") + path
        case .url(let url):
            address = url.absoluteString
        }
        let query = request.query.map { Self.escaped($0.name) + "=" + Self.escaped($0.value) }.joined(separator: "&")
        let separator = query.isEmpty || request.sendsForm ? "" : address.contains("?") ? "&" : "?"
        guard let url = URL(string: request.sendsForm ? address : address + separator + query) else { throw SourceError.setup("invalid address") }
        guard allows(url) else { throw SourceError.hostNotAllowed(url.host() ?? "") }
        var result = URLRequest(url: url)
        result.httpMethod = request.method
        result.httpBody = request.body
        if request.sendsForm {
            result.httpMethod = "POST"
            result.httpBody = Data(query.utf8)
            result.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        }
        for (name, value) in request.headers { result.setValue(value, forHTTPHeaderField: name) }
        return result
    }

    public func send(_ request: PluginRequest) async throws -> PluginResponse {
        let data: Data, response: URLResponse
        do {
            let request = try await urlRequest(for: request)
            do { (data, response) = try await session.data(for: request) } catch let error as URLError
                where error.code == .appTransportSecurityRequiresSecureConnection {
                // macOS now and then fails to read the App's exception for Tailscale
                // addresses and refuses one request. A public address is refused again.
                (data, response) = try await session.data(for: request)
            }
        } catch let error as URLError {
            // Only the kind of trouble; the error carries the address, which may hold a sign-in token.
            switch error.code {
            case .cancelled: throw CancellationError()
            case .timedOut: throw SourceError.timedOut
            case .appTransportSecurityRequiresSecureConnection: throw SourceError.needsSecureAddress
            default: throw SourceError.unreachable("network error \(error.code.rawValue)")
            }
        }
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw SourceError.unreachable("no answer") }
        guard data.count <= Self.bodyLimit else { throw SourceError.failed("answer too large") }
        // 501 is an answer about the server's abilities, not about its health.
        if status == 429 || status >= 500 && status != 501 { throw SourceError.unreachable("HTTP \(status)") }
        return PluginResponse(status: status, body: data)
    }

    /// `+` and `&` in a value must not turn into something else on the way.
    private static func escaped(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
    }
    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
}

/// Follows a redirect only to a host the plugin may reach, and leaves
/// credentials behind when the host changes.
final class RedirectGuard: NSObject, URLSessionTaskDelegate {
    private let allows: @Sendable (URL) -> Bool
    init(allows: @escaping @Sendable (URL) -> Bool) { self.allows = allows }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        redirected(request, from: response.url)
    }

    func redirected(_ request: URLRequest, from origin: URL?) -> URLRequest? {
        guard let url = request.url, allows(url) else { return nil }
        guard url.host() != origin?.host() || url.port != origin?.port || url.scheme != origin?.scheme else { return request }
        var request = request
        for name in ["Authorization", "Cookie"] { request.setValue(nil, forHTTPHeaderField: name) }
        return request
    }
}

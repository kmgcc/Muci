import Foundation

/// Something that adds abilities to Muci. A plugin describes requests and
/// reads answers; Muci sends them, keeps the credentials and owns the library
/// and playback. Everything that crosses this line is plain data.
public protocol MuciPlugin: Sendable {
    var descriptor: PluginDescriptor { get }
    /// What the plugin offers for one connection.
    func capabilities(using host: any PluginHost) -> PluginCapabilities
    /// Adds the connection's sign-in to a request; `nil` for a plugin that has none.
    var authorizer: (any RequestAuthorizing)? { get }
}

extension MuciPlugin {
    public var authorizer: (any RequestAuthorizing)? { nil }
}

public struct PluginDescriptor: Sendable, Equatable {
    /// The version of this contract.
    public static let currentInterface = 1

    /// Stable; stored with connections.
    public var id: String
    public var name: String
    public var version: String
    public var interface: Int
    public var permissions: PluginPermissions
    /// Present when a library can take its songs from this plugin.
    public var source: SourceDescription?

    public init(id: String, name: String, version: String, interface: Int = currentInterface,
                permissions: PluginPermissions = .init(), source: SourceDescription? = nil) {
        self.id = id
        self.name = name
        self.version = version
        self.interface = interface
        self.permissions = permissions
        self.source = source
    }
}

/// How a kind of music source is offered to the listener.
public struct SourceDescription: Sendable, Equatable {
    public enum Place: String, Sendable, CaseIterable {
        case local, cloud
    }

    public var place: Place
    /// An SF Symbol.
    public var symbol: String
    public var summary: String
    /// Shown in the empty address field.
    public var addressExample: String

    public init(place: Place, symbol: String, summary: String, addressExample: String = "") {
        self.place = place
        self.symbol = symbol
        self.summary = summary
        self.addressExample = addressExample
    }
}

public struct PluginPermissions: Sendable, Equatable {
    /// Reaches the addresses of its own connection.
    public var connection: Bool
    /// Other hosts it may reach: `host` or `*.host`.
    public var hosts: [String]

    public init(connection: Bool = false, hosts: [String] = []) {
        self.connection = connection
        self.hosts = hosts
    }

    public func allows(host: String) -> Bool {
        let host = host.lowercased()
        return hosts.contains { rule in
            let rule = rule.lowercased()
            return rule.hasPrefix("*.") ? host.hasSuffix(rule.dropFirst()) : rule == host
        }
    }
}

/// Only what is present is offered. Each is a small protocol of its own, so a
/// plugin with lyrics alone needs no library and no sign-in.
public struct PluginCapabilities: Sendable {
    public var server: (any ServerProbing)?
    public var catalog: (any CatalogProviding)?
    public var stream: (any StreamProviding)?
    public var artwork: (any ArtworkProviding)?
    public var lyrics: (any LyricsProviding)?
    public var playlists: (any PlaylistReading)?
    public var playlistEditing: (any PlaylistEditing)?
    public var favorites: (any FavoriteHandling)?
    public var plays: (any PlayReporting)?

    public init() {}

    func provides(_ operation: PluginOperation) -> Bool {
        switch operation {
        case .browse, .search: catalog != nil
        case .stream: stream != nil
        case .artwork: artwork != nil
        case .lyrics: lyrics != nil
        case .readPlaylists: playlists != nil
        case .readFavorites, .setFavorite: favorites != nil
        case .reportPlay: plays != nil
        case .editPlaylist: playlistEditing != nil
        case .editMetadata: false
        }
    }
}

// MARK: - What a plugin gets from Muci

public protocol PluginHost: Sendable {
    /// The account's name; the password is never here.
    var account: String { get }
    /// Sends a request over the route in use, signed in where the plugin has
    /// an authorizer. Trouble on the way is thrown as `SourceError`.
    func send(_ request: PluginRequest) async throws -> PluginResponse
}

public struct PluginRequest: Sendable, Equatable {
    public enum Address: Sendable, Equatable {
        /// Below the connection's address, whichever route is in use.
        case path(String)
        /// Elsewhere; the plugin's permissions must name the host.
        case url(URL)
    }
    public struct Parameter: Sendable, Equatable {
        public var name: String
        public var value: String
    }

    public var address: Address
    public var method = "GET"
    public var query: [Parameter]
    public var headers: [String: String] = [:]
    public var body: Data?
    /// Sends the parameters as a form, for more of them than fit an address.
    public var sendsForm = false

    /// Parameters without a value are left out.
    public init(_ address: Address, query: KeyValuePairs<String, String?> = [:]) {
        self.address = address
        self.query = query.compactMap { name, value in value.map { Parameter(name: name, value: $0) } }
    }

    public mutating func add(_ name: String, _ value: String) { query.append(Parameter(name: name, value: value)) }
}

public struct PluginResponse: Sendable {
    public var status: Int
    public var body: Data
    public init(status: Int, body: Data) {
        self.status = status
        self.body = body
    }
}

public struct SourceCredentials: Sendable {
    public var account: String
    public var password: String
    public init(account: String, password: String) {
        self.account = account
        self.password = password
    }
}

/// Handed the password for the length of one call, just before Muci sends the
/// request. Must not keep it.
public protocol RequestAuthorizing: Sendable {
    func authorize(_ request: inout PluginRequest, with credentials: SourceCredentials)
}

import Foundation
@_exported import PluginKit

/// One logical source and account, with every address that leads to it.
/// The password is not part of it.
public struct SourceConnection: Codable, Sendable, Equatable {
    public var id: SourceInstanceID
    public var pluginID: String
    public var account: String
    /// The same server over different networks; the first is used until told otherwise.
    public var routes: [URL]

    public init(id: SourceInstanceID, pluginID: String, account: String, routes: [URL]) {
        self.id = id
        self.pluginID = pluginID
        self.account = account
        self.routes = routes
    }

    /// People type `nas.local:4533` as well as full addresses.
    public static func route(typed text: String) -> URL? {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("/") { text.removeLast() }
        guard !text.isEmpty, let url = URL(string: text.contains("://") ? text : "http://" + text),
              url.scheme == "http" || url.scheme == "https", url.host()?.isEmpty == false else { return nil }
        return url
    }
}

/// The plugins that come with the app.
public enum BuiltInPlugins {
    public static let all: [any MuciPlugin] = [OpenSubsonicPlugin()]
    public static func plugin(_ id: String) -> (any MuciPlugin)? { all.first { $0.descriptor.id == id } }
}

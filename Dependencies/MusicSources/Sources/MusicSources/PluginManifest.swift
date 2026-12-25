import Foundation

/// `plugin.json`: who a plugin is, what it asks the listener for and which
/// hosts it may reach.
public struct PluginManifest: Decodable, Sendable, Equatable {
    public struct Permissions: Decodable, Sendable, Equatable {
        /// `host`, `*.host`, `{setting:key}` (the host of the address in that
        /// setting) or `*`.
        public var network: [String]?
    }

    public struct Setting: Decodable, Sendable, Equatable {
        public enum Kind: String, Decodable, Sendable { case text, password, boolean, select }
        public struct Option: Decodable, Sendable, Equatable {
            public var value: String
            public var label: String
        }
        public var key: String
        public var label: String
        public var type: Kind?
        public var help: String?
        public var options: [Option]?
        public var kind: Kind { type ?? .text }
    }

    public struct Invalid: Error, Equatable, Sendable {
        public let reason: String
    }

    /// The version of the contract between the app and plugins.
    public static let currentAPI = 1

    public var id: String
    public var name: String
    public var version: String?
    public var description: String?
    /// The contract version the plugin was written for; 1 when it says nothing.
    public var api: Int?
    public var main: String?
    public var permissions: Permissions?
    public var settings: [Setting]?

    public var mainFile: String { main ?? "index.js" }

    public static func parse(_ data: Data) throws -> PluginManifest {
        let manifest: PluginManifest
        do { manifest = try JSONDecoder().decode(PluginManifest.self, from: data) }
        catch { throw Invalid(reason: "plugin.json cannot be read") }
        // The ID names folders and stored credentials.
        guard manifest.id.wholeMatch(of: /[a-z0-9][a-z0-9._\-]{0,63}/) != nil, manifest.id != "local" else {
            throw Invalid(reason: "invalid id")
        }
        guard !manifest.name.isEmpty else { throw Invalid(reason: "missing name") }
        guard (manifest.api ?? 1) <= currentAPI else { throw Invalid(reason: "needs a newer version of the app") }
        guard manifest.mainFile.wholeMatch(of: /[A-Za-z0-9_\-][A-Za-z0-9_.\-]*\.m?js/) != nil else {
            throw Invalid(reason: "invalid main")
        }
        return manifest
    }

    /// Whether the plugin may talk to `url` with these settings.
    public func allows(_ url: URL, settings: [String: String]) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host()?.lowercased() else { return false }
        return (permissions?.network ?? []).contains { rule in
            let rule = rule.lowercased()
            if rule == "*" || rule == host { return true }
            if rule.hasPrefix("*.") { return host.hasSuffix(rule.dropFirst()) }
            if rule.hasPrefix("{setting:"), rule.hasSuffix("}") {
                let key = rule.dropFirst("{setting:".count).dropLast()
                guard let value = settings.first(where: { $0.key.lowercased() == key })?.value else { return false }
                return Self.host(ofAddress: value) == host
            }
            return false
        }
    }

    /// People type `nas.local:4533` as well as full addresses.
    static func host(ofAddress text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return URL(string: text.contains("://") ? text : "http://" + text)?.host()?.lowercased()
    }
}

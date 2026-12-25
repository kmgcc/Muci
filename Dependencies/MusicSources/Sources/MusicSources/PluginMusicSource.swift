import Foundation

/// A folder with `plugin.json` and a script.
public struct PluginPackage: Sendable {
    public let manifest: PluginManifest
    public let directory: URL
    let source: String

    public init(directory: URL) throws {
        self.directory = directory
        manifest = try PluginManifest.parse(Data(contentsOf: directory.appendingPathComponent("plugin.json")))
        source = try String(contentsOf: directory.appendingPathComponent(manifest.mainFile), encoding: .utf8)
    }

    /// The plugins that come with the app.
    public static func bundled() -> [PluginPackage] {
        guard let root = Bundle.module.url(forResource: "Plugins", withExtension: nil),
              let folders = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return [] }
        return folders.sorted { $0.path < $1.path }.compactMap { try? PluginPackage(directory: $0) }
    }
}

/// A plugin at work for one connection: one server, one account.
public final class PluginMusicSource: MusicSource {
    public let manifest: PluginManifest
    public let capabilities: Set<SourceCapability>
    private let runtime: ScriptRuntime
    private let services: PluginServices

    public init(_ package: PluginPackage, services: PluginServices) throws {
        manifest = package.manifest
        self.services = services
        let manifest = package.manifest
        runtime = try ScriptRuntime(id: manifest.id, source: package.source, services: services) { url in
            Self.allows(url, manifest, services)
        }
        capabilities = Set(runtime.exports.compactMap(SourceCapability.init(rawValue:)))
    }

    deinit { runtime.close() }
    public func close() { runtime.close() }

    /// Whether audio or pictures may be loaded from `url` for this plugin.
    public func allows(_ url: URL) -> Bool { Self.allows(url, manifest, services) }

    private static func allows(_ url: URL, _ manifest: PluginManifest, _ services: PluginServices) -> Bool {
        let keys = (manifest.settings ?? []).map(\.key)
        return manifest.allows(url, settings: Dictionary(keys.map { ($0, services.setting($0)) }) { first, _ in first })
    }

    private func ask<Answer: Decodable>(_ capability: SourceCapability, _ arguments: some Encodable & Sendable,
                                        timeout: TimeInterval = 30) async throws -> Answer {
        guard capabilities.contains(capability) else { throw SourceError.unsupported(capability) }
        let answer = try await runtime.call(capability.rawValue, JSONEncoder().encode(arguments), timeout: timeout)
        do { return try JSONDecoder().decode(Answer.self, from: answer) }
        catch { throw SourceError.failed("\(manifest.id).\(capability.rawValue): \(Self.describe(error))") }
    }

    private static func describe(_ error: any Error) -> String {
        guard let error = error as? DecodingError else { return "unreadable answer" }
        func path(_ context: DecodingError.Context) -> String {
            context.codingPath.map { $0.intValue.map(String.init) ?? $0.stringValue }.joined(separator: ".")
        }
        return switch error {
        case .keyNotFound(let key, let context): "missing \(path(context)).\(key.stringValue)"
        case .typeMismatch(_, let context), .valueNotFound(_, let context), .dataCorrupted(let context): "wrong value at \(path(context))"
        @unknown default: "unreadable answer"
        }
    }

    private struct None: Codable { init() {}; init(from decoder: any Decoder) throws {} }
    private struct Item: Encodable { var id: String; var size: Int?; var quality: StreamQuality?; var on: Bool?; var at: Int64? }
    private struct List: Encodable { var kind: SourceItemKind?; var query: String?; var offset: Int }

    public func testConnection() async throws -> String { try await ask(.testConnection, None()) }

    public func library(_ kind: SourceItemKind, offset: Int) async throws -> SourcePage {
        try await ask(.library, List(kind: kind, offset: offset), timeout: 60)
    }

    public func search(_ query: String, kind: SourceItemKind, offset: Int) async throws -> SourcePage {
        try await ask(.search, List(kind: kind, query: query, offset: offset))
    }

    public func stream(_ trackID: String, quality: StreamQuality) async throws -> SourceStream {
        try await located(ask(.stream, Item(id: trackID, quality: quality)))
    }

    public func artwork(_ artworkID: String, size: Int) async throws -> SourceStream {
        try await located(ask(.artwork, Item(id: artworkID, size: size)))
    }

    private func located(_ stream: SourceStream) throws -> SourceStream {
        guard let url = URL(string: stream.url) else { throw SourceError.failed("\(manifest.id): invalid address") }
        guard allows(url) else { throw SourceError.hostNotAllowed(url.host() ?? "") }
        return stream
    }

    public func lyrics(_ trackID: String) async throws -> SourceLyrics { try await ask(.lyrics, Item(id: trackID)) }
    public func playlists() async throws -> [SourcePlaylist] { try await ask(.playlists, None()) }
    public func playlist(_ id: String) async throws -> SourcePlaylist { try await ask(.playlist, Item(id: id), timeout: 60) }
    public func liked(offset: Int) async throws -> SourcePage { try await ask(.liked, List(offset: offset)) }

    public func like(_ trackID: String, _ on: Bool) async throws {
        let _: None = try await ask(.like, Item(id: trackID, on: on))
    }

    public func played(_ trackID: String, at date: Date) async throws {
        let _: None = try await ask(.played, Item(id: trackID, at: Int64(date.timeIntervalSince1970 * 1000)))
    }
}

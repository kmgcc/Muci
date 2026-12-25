import Foundation
import Testing
@testable import MusicSources

@Suite struct PluginTests {
    func source(_ script: String, network: String = "127.0.0.1", settings: [String: String] = [:]) throws -> PluginMusicSource {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"id":"test.plugin","name":"Test","permissions":{"network":["\#(network)"]},"settings":[{"key":"server","label":"S"}]}"#.utf8)
            .write(to: folder.appendingPathComponent("plugin.json"))
        try Data(script.utf8).write(to: folder.appendingPathComponent("index.js"))
        return try PluginMusicSource(PluginPackage(directory: folder), services: PluginServices(setting: { settings[$0] ?? "" }))
    }

    @Test func offersWhatItExports() async throws {
        let plugin = try source("""
            const all = [{ id: "1", name: "One" }];
            async function search_({ query }) { return { tracks: all.filter((t) => t.name.includes(query)) }; }
            export { search_ as search };
            export const stream = ({ id }) => ({ url: `http://127.0.0.1/${id}` });
            export function helper() {}
            """)
        #expect(plugin.capabilities == [.search, .stream])
        #expect(try await plugin.search("On", kind: .tracks, offset: 0).tracks?.map(\.name) == ["One"])
        #expect(try await plugin.stream("7", quality: .original).url == "http://127.0.0.1/7")
        await #expect(throws: SourceError.unsupported(.lyrics)) { try await plugin.lyrics("1") }
    }

    @Test func reachesOnlyTheHostsItNames() async throws {
        let plugin = try source("""
            export const testConnection = async () => { await fetch("http://elsewhere.test/"); return "no"; };
            export const stream = () => ({ url: "file:///etc/passwd" });
            """)
        await #expect(throws: SourceError.hostNotAllowed("elsewhere.test")) { try await plugin.testConnection() }
        await #expect(throws: SourceError.hostNotAllowed("")) { try await plugin.stream("1", quality: .original) }
    }

    @Test func errorsKeepTheirMeaning() async throws {
        let plugin = try source("""
            export async function testConnection() { const e = new Error("wrong password"); e.code = "signIn"; throw e; }
            export const playlists = () => ({ not: "a list" });
            """)
        await #expect(throws: SourceError.signIn("wrong password")) { try await plugin.testConnection() }
        await #expect(throws: SourceError.self) { try await plugin.playlists() }
    }

    @Test func aScriptThatNeverReturnsIsStopped() async throws {
        let plugin = try source("export const testConnection = () => { while (true) {} };\nexport const playlists = () => [];")
        await #expect(throws: SourceError.timedOut) { try await plugin.testConnection() }
        #expect(try await plugin.playlists() == [])
    }

    @Test func fetchesAndWaits() async throws {
        let server = try await TestServer { _, _ in .text(200, "application/json", #"{"name":"小机器"}"#) }
        let plugin = try source("""
            export async function testConnection() {
              await new Promise((done) => setTimeout(done, 20));
              const r = await fetch(host.setting("server") + "/x?" + new URLSearchParams({ q: "a b&c" }));
              return (await r.json()).name + " " + host.crypto.md5("a");
            }
            """, network: "{setting:server}", settings: ["server": "http://127.0.0.1:\(server.port)"])
        #expect(try await plugin.testConnection() == "小机器 0cc175b9c0f1b6a831c399e269772661")
        #expect(server.requests.first?.path == "/x?q=a%20b%26c")
    }

    @Test func manifestsAreChecked() throws {
        func parse(_ text: String) throws -> PluginManifest { try .parse(Data(text.utf8)) }
        #expect(throws: PluginManifest.Invalid.self) { try parse(#"{"id":"../x","name":"X"}"#) }
        #expect(throws: PluginManifest.Invalid.self) { try parse(#"{"id":"x","name":"X","main":"../a.js"}"#) }
        #expect(throws: PluginManifest.Invalid.self) { try parse(#"{"id":"x","name":"X","api":99}"#) }
        let manifest = try parse(#"{"id":"x","name":"X","permissions":{"network":["*.cdn.net","{setting:server}"]}}"#)
        func allows(_ url: String) -> Bool { manifest.allows(URL(string: url)!, settings: ["server": "nas.local:4533"]) }
        #expect(allows("https://a.cdn.net/1") && allows("http://nas.local:4533/rest"))
        #expect(!allows("https://cdn.net/1") && !allows("https://evilcdn.net") && !allows("ftp://a.cdn.net"))
    }

    @Test func theBundledPluginLoads() throws {
        let package = try #require(PluginPackage.bundled().first { $0.manifest.id == "opensubsonic" })
        let plugin = try PluginMusicSource(package, services: PluginServices(setting: { _ in "" }))
        #expect(plugin.capabilities == Set(SourceCapability.allCases))
    }
}

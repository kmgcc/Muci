import Foundation
import Testing
@testable import MuciLibraryStore

@Suite struct RegistryTests {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("registry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func listsWrittenBeforeTheModeWasKeptStillOpen() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("LibraryRegistry-v2.json")
        try Data("""
            {"schemaVersion":1,"activeLibraryID":"A","entries":[{"id":"A","instanceID":"I","displayName":"N","path":"/x","format":"v2"}]}
            """.utf8).write(to: url)
        var registry = try LibraryRegistryV2.load(url)
        #expect(registry.entry("A")?.mode == nil)
        registry.upsert(.init(id: "A", instanceID: "I", displayName: "N", path: "/y", mode: "managed", bookmark: Data([1]), lastOpenedAt: 5))
        registry.upsert(.init(id: "B", instanceID: "J", displayName: "M", path: "/z"))
        try registry.save(url)
        registry = try LibraryRegistryV2.load(url)
        #expect(registry.entries.map(\.id) == ["A", "B"])
        #expect(registry.entry("A")?.path == "/y" && registry.entry("A")?.bookmark == Data([1]))
        registry.remove("A")
        #expect(registry.activeLibraryID == nil && registry.entries.map(\.id) == ["B"])
    }

    @Test func aFolderSaysWhatItHolds() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(try LibraryFolder.inspect(root.appendingPathComponent("missing")) == .empty)
        #expect(try LibraryFolder.inspect(root) == .empty)

        let library = root.appendingPathComponent("Library")
        let store = try LibraryStore.create(at: library, name: "Mine", mode: "managed")
        // While it is open, too.
        guard case .library(let info) = try LibraryFolder.inspect(library) else { Issue.record("no library"); return }
        #expect(info.displayName == "Mine" && info.mode == "managed")
        try await store.renameLibrary("  Yours ")
        #expect(try store.libraryInfo().displayName == "Yours")
        await #expect(throws: CommandError.self) { try await store.renameLibrary("  ") }
        try store.close()
        guard case .library(let closed) = try LibraryFolder.inspect(library) else { Issue.record("no library"); return }
        #expect(closed.displayName == "Yours")

        let legacy = root.appendingPathComponent("Old")
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: legacy.appendingPathComponent("library.json"))
        #expect(try LibraryFolder.inspect(legacy) == .legacy)

        let other = root.appendingPathComponent("Other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data().write(to: other.appendingPathComponent("song.mp3"))
        #expect(try LibraryFolder.inspect(other) == .other)

        let foreign = root.appendingPathComponent("Foreign")
        try FileManager.default.createDirectory(at: foreign, withIntermediateDirectories: true)
        try Data("not a database, long enough to be read as one".utf8).write(to: foreign.appendingPathComponent("Library.sqlite"))
        #expect(throws: (any Error).self) { try LibraryFolder.inspect(foreign) }
    }

    @Test func syncedFoldersAreRefusedBeforeTheyExist() throws {
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        let iCloud = home.appendingPathComponent("Library/Mobile Documents/nobody-\(UUID().uuidString)/Library")
        guard case .cloudSync = LibraryLocation.problems(at: iCloud).first else { Issue.record("not refused"); return }
        #expect(LibraryLocation.problems(at: FileManager.default.temporaryDirectory).isEmpty)
    }
}

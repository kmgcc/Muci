import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore

/// Specification §16.3: everything a library does, at the same time.
@Suite struct ConcurrencyTests {
    @Test func importEditsPagesSearchAndBackupsTogether() async throws {
        let f = try CommandTests.Fixture()
        let store = f.store
        let mine = try await f.track("Mine", artist: "Me")
        var removed: [String] = []
        for n in 0..<20 { removed.append(try await f.track("Gone \(n)", artist: "Me")) }
        let playlist = try await store.createPlaylist(name: "P")
        let source = try await store.addSource(SourceInput(kind: .directory, displayName: "S", bookmark: nil, path: "/virtual"))
        let search = LibrarySearch(store: store, url: f.root.appendingPathComponent("Derived/Search.sqlite"))
        let imported = 3_000, edits = 150, leaving = removed

        let done = Flag()
        try await withThrowingTaskGroup(of: Void.self) { group in
            // Pages read whole snapshots: a list never disagrees with its count.
            for sort in [TrackSort.title, .playCount] {
                group.addTask {
                    while !done.isSet {
                        let (ids, count) = try await store.reading { store in
                            let page = try store.trackIDs(scope: .all, sort: sort)
                            _ = try store.trackRows(Array(page.value.suffix(60)))
                            _ = try store.albums(sortedBy: .title, ascending: true)
                            return (page.value, Set(page.value).count)
                        }
                        #expect(ids.count == count)
                    }
                }
            }
            group.addTask {
                while !done.isSet {
                    _ = try await store.reading { _ in try search.search("Mine") }
                    await search.catchUp()
                }
            }
            group.addTask {
                for n in 0..<6 {
                    let backup = try await store.reading { try $0.createBackup(named: "b\(n)") }
                    #expect(try LibraryStore.inspectBackup(backup.url).changeSeq == backup.changeSeq)
                }
            }
            try await withThrowingTaskGroup(of: Void.self) { writers in
                writers.addTask {
                    let summary = try await store.importFiles(
                        from: VirtualBatchSequence(count: imported, batchSize: 100, sourceID: source),
                        to: ImportDestination(isManual: true), preparer: ReaderImportPreparer(SyntheticMetadataReader()))
                    #expect(summary.imported == imported && summary.failed == 0)
                }
                // Two askers, as the window and the command line.
                for asker in 0..<2 {
                    writers.addTask {
                        for n in 0..<edits { try await store.setTrackMetadata([mine], [.title: .text("Mine \(asker)-\(n)")], source: .user(at: Int64(n))) }
                    }
                }
                writers.addTask { for id in leaving { try await store.removeTracks([id]) } }
                writers.addTask { for _ in 0..<50 { try await store.setSetting("position", .integer(Int64.random(in: 0..<Int64.max))) } }
                try await writers.waitForAll()
            }
            done.set()
            try await group.waitForAll()
        }

        await search.catchUp()
        #expect(try store.trackCount() == imported + 1)
        let title: String? = try f.column("SELECT title FROM track WHERE id = ?", [mine])
        #expect(title?.hasSuffix("-\(edits - 1)") == true)
        #expect(try search.search(try #require(title)).hits.first?.id == mine)
        #expect(try search.search("Gone").hits.isEmpty)
        #expect(try store.integrityProblems(full: true).isEmpty)
        #expect(try store.playlistRecords().value.map(\.id) == [playlist])
        await search.close()
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }
}

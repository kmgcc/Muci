import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore

/// Files without codec and bitrate are read once, saved, and shown in rows.
@Suite struct AudioPropertiesTests {
    private func fixture() async throws -> (CommandTests.Fixture, String) {
        let f = try CommandTests.Fixture()
        let id = try await f.track("T", asset: "a")
        try await AnalysisTests().locate(f, asset: "a")
        return (f, id)
    }

    @Test func unreadFilesAreListedUntilTheirPropertiesAreSaved() async throws {
        let (f, id) = try await fixture()
        let other = try await f.track("Second half", asset: "a", segment: 1)
        #expect(try f.store.trackRows([id]).first?.audio == ImportedAudio())

        // Two songs of one file are one item.
        let backlog = try f.store.audioPropertiesBacklog(limit: 10)
        #expect(backlog.items.map(\.target.assetID) == ["a"])
        #expect(backlog.remaining == 1 && backlog.completed == 0)

        let audio = ImportedAudio(format: "FLAC", codec: "FLAC", bitrateKbps: 2800, sampleRate: 96_000, bitDepth: 24, channels: 2, isLossless: true)
        let batch = try #require(try await f.store.recordAudioProperties([(backlog.items[0].target, audio)]))
        #expect(batch.tracksUpdated == [id: [.display], other: [.display]])
        #expect(try f.store.trackRows([id]).first?.audio == audio)
        #expect(try f.store.trackEditFields([id]).first?.audio == audio)
        let after = try f.store.audioPropertiesBacklog(limit: 10)
        #expect(after.items.isEmpty && after.remaining == 0 && after.completed == 1)
    }

    @Test func aFileThatChangedMeanwhileIsReadAgain() async throws {
        let (f, _) = try await fixture()
        let target = try #require(try f.store.audioPropertiesBacklog(limit: 10).items.first).target
        try await f.store.pool.write { db in try db.execute(sql: "UPDATE media_location SET mtime_ns = 8 WHERE media_asset_id = 'a'") }
        #expect(try await f.store.recordAudioProperties([(target, ImportedAudio(codec: "MP3"))]) == nil)
        #expect(try f.store.audioPropertiesBacklog(limit: 10).items.count == 1)
    }

    @Test func aNewerReaderReadsKnownFilesOnceMore() async throws {
        let (f, id) = try await fixture()
        let work = try #require(try f.store.audioPropertiesBacklog(limit: 10).items.first)
        let old = ImportedAudio(codec: "MP3", bitrateKbps: 268)
        try await f.store.recordAudioProperties([(work.target, old)])

        try f.store.rereadAudioProperties(revision: 2)
        let backlog = try f.store.audioPropertiesBacklog(limit: 10)
        #expect(backlog.items == [work] && backlog.remaining == 1)
        // The old values are shown meanwhile.
        #expect(try f.store.trackRows([id]).first?.audio == old)

        let job = try #require(try f.store.claimJob(.readAudioProperties, for: work.target.job, generation: "g", payload: work.target.inputKey))
        try await f.store.recordAudioProperties([(work.target, ImportedAudio(codec: "MP3", bitrateKbps: 160))])
        try f.store.completeJob(job.id, generation: "g")
        #expect(try f.store.trackRows([id]).first?.audio.bitrateKbps == 160)
        // Once per revision.
        try f.store.rereadAudioProperties(revision: 2)
        let after = try f.store.audioPropertiesBacklog(limit: 10)
        #expect(after.items.isEmpty && after.completed == 1)
    }

    @Test func anUnreadableFileWaitsForAChange() async throws {
        let (f, _) = try await fixture()
        let work = try #require(try f.store.audioPropertiesBacklog(limit: 10).items.first)
        let job = try #require(try f.store.claimJob(.readAudioProperties, for: work.target.job, generation: "g", payload: work.target.inputKey))
        #expect(try f.store.audioPropertiesBacklog(limit: 10).items.isEmpty)
        try f.store.failJob(job.id, generation: "g", error: "undecodable", retryable: false)
        let held = try f.store.audioPropertiesBacklog(limit: 10)
        #expect(held.items.isEmpty && held.failed == 1)
        try await f.store.pool.write { db in try db.execute(sql: "UPDATE media_location SET mtime_ns = 9 WHERE media_asset_id = 'a'") }
        #expect(try f.store.audioPropertiesBacklog(limit: 10).items.count == 1)
    }
}

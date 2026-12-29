import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore

/// design §10: one queue and one table for background work.
@Suite struct JobTests {
    typealias Fixture = CommandTests.Fixture
    static let minute: Int64 = 60_000

    @Test func urgentWorkGoesFirstAndRunsOnce() async throws {
        let f = try Fixture()
        let a = try await f.track("A"), b = try await f.track("B")
        func request(_ id: String, _ priority: Int) -> JobRequest { JobRequest(kind: .enrichTrack, target: .track(id), priority: priority) }
        #expect(try f.store.enqueueJobs([request(a, 0), request(b, JobRequest.importPriority)], now: 1) == 2)
        // Asked again: the same job, at the higher priority.
        #expect(try f.store.enqueueJobs([request(a, JobRequest.userPriority)], now: 2) == 0)
        #expect(try f.count("SELECT count(*) FROM background_job") == 2)
        let first = try #require(try f.store.claimJob([.enrichTrack], generation: "g", now: 3))
        #expect(first.target?.id == a && first.state == .running && first.attempts == 0)
        #expect(try f.store.claimJob([.enrichTrack], generation: "g", now: 3)?.target?.id == b)
        #expect(try f.store.claimJob([.enrichTrack], generation: "g", now: 3) == nil)
        try f.store.finishJob(first.id, generation: "g", result: "done", now: 4)
        #expect(try f.store.job(first.id)?.state == .succeeded)
        #expect(try f.store.jobCounts([.enrichTrack]).outstanding == 1)
    }

    @Test func failuresWaitLongerThenStop() async throws {
        let f = try Fixture()
        let id = try await f.track("A")
        try f.store.enqueueJobs([JobRequest(kind: .enrichTrack, target: .track(id))], now: 0)
        var now: Int64 = 0
        for wait in [10, 60, 360, 1440] as [Int64] {
            let job = try #require(try f.store.claimJob([.enrichTrack], generation: "g", now: now))
            #expect(try f.store.failJob(job.id, generation: "g", error: "offline", now: now) == .willRetry(at: now + wait * Self.minute))
            #expect(try f.store.claimJob([.enrichTrack], generation: "g", now: now + wait * Self.minute - 1) == nil)
            #expect(try f.store.nextJobRetry([.enrichTrack], after: now) == now + wait * Self.minute)
            #expect(try f.store.nextJobRetry([.enrichTrack], after: now + wait * Self.minute) == nil, "due already")
            now += wait * Self.minute
        }
        let last = try #require(try f.store.claimJob([.enrichTrack], generation: "g", now: now))
        #expect(try f.store.failJob(last.id, generation: "g", error: "offline", now: now) == .gaveUp)
        #expect(try f.store.claimJob([.enrichTrack], generation: "g", now: .max / 2) == nil)
        #expect(try f.store.retryFailedJobs([.enrichTrack], now: now) == 1)
        #expect(try f.store.claimJob([.enrichTrack], generation: "g", now: now) != nil)
    }

    @Test func anEarlierSessionsWorkStartsOver() async throws {
        let f = try Fixture()
        let id = try await f.track("A")
        try f.store.enqueueJobs([JobRequest(kind: .enrichTrack, target: .track(id))], now: 0)
        let job = try #require(try f.store.claimJob([.enrichTrack], generation: "old", now: 0))
        #expect(try f.store.recoverJobs(generation: "new", now: 1) == 1)
        // The old session's late answer changes nothing.
        try f.store.finishJob(job.id, generation: "old", now: 2)
        #expect(try f.store.job(job.id)?.state == .queued)
        // A song leaves with its jobs.
        try await f.store.removeTracks([id])
        #expect(try f.store.claimJob([.enrichTrack], generation: "new", now: 3) == nil)
    }

    @Test func finishedRowsLeaveAfterAMonth() async throws {
        let f = try Fixture()
        let id = try await f.track("A")
        try f.store.enqueueJobs([JobRequest(kind: .enrichTrack, target: .track(id))], now: 0)
        let job = try #require(try f.store.claimJob([.enrichTrack], generation: "g", now: 0))
        try f.store.finishJob(job.id, generation: "g", now: 0)
        #expect(try f.store.cleanUpJobs(now: 29 * 24 * 60 * Self.minute) == 0)
        #expect(try f.store.cleanUpJobs(now: 31 * 24 * 60 * Self.minute) == 1)
    }
}

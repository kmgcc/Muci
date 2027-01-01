import Foundation
import MuciLibraryStore

/// One exchange between the library and a service: reads what is new, takes
/// it in, then sends what differs here. Broken off anywhere, the next round
/// goes on from there.
public struct DeviceSyncRound: Sendable {
    /// Whether the music server has its own lyrics or cover; `nil`: it
    /// cannot be asked now.
    public typealias Question = @Sendable (DeviceSyncChange.Question) async throws -> Bool?

    public struct Report: Sendable, Equatable {
        public var received = 0
        public var sent = 0
        /// Values kept here only, as the server has its own.
        public var unneeded = 0
        /// Something has to be tried another time.
        public var isIncomplete = false
        /// Nothing moved, and nothing is left to do.
        public var isEmpty: Bool { self == Report() }
    }

    /// Everything is compared this often, beside what was noted as changed.
    static let compareInterval: Int64 = 24 * 3600 * 1000
    private static let changesAtOnce = 200
    private static let filesAtOnce = 4
    /// Few enough that an edit made meanwhile need not wait.
    private static let arrivalsAtOnce = 50
    /// Another device may change the same again while this one sends.
    private static let attempts = 4

    private let store: LibraryStore
    private let id: String
    private let service: any DeviceSyncService
    private let question: Question

    public init(_ id: String, in store: LibraryStore, with service: any DeviceSyncService, question: @escaping Question) {
        self.id = id
        self.store = store
        self.service = service
        self.question = question
    }

    public func run() async throws -> Report {
        var report = Report()
        report.received = try await read()
        var epoch = ""
        for attempt in 1...Self.attempts {
            guard let sync = try await sync() else { return report }
            epoch = sync.epoch
            if attempt == 1, sync.comparedAt.map({ LibraryStore.nowMs() - $0 > Self.compareInterval }) ?? true {
                try await store.compareAllForDeviceSync(id)
            }
            report.isIncomplete = try await !takeIn()
            guard try await send(epoch: epoch, &report) else { break }
            if attempt == Self.attempts { report.isIncomplete = true }
        }
        try await store.noteDeviceSynced(id)
        return report
    }

    private func sync() async throws -> DeviceSync? {
        try await store.reading { [id] in try $0.deviceSyncs().first { $0.id == id } }
    }

    // MARK: Reading

    private func read() async throws -> Int {
        guard let sync = try await sync() else { return 0 }
        if sync.position == 0 || sync.format < DeviceSync.format { return try await readAll(sync) }
        var position = sync.position, count = 0
        do {
            while true {
                let page = try await service.changes(after: position, epoch: sync.epoch, full: false)
                try Task.checkCancellation()
                try await store.receiveDeviceSync(id, page.records, position: page.next)
                count += page.records.count
                position = page.next
                guard page.hasMore else { return count }
            }
        } catch DeviceSyncProblem.resync {
            return try await readAll(sync)
        }
    }

    /// The position is kept only at the end: what is missing can be told
    /// once all of it was read.
    private func readAll(_ sync: DeviceSync) async throws -> Int {
        var position: Int64 = 0, epoch: String?, keys: Set<DeviceSyncKey> = []
        while true {
            let page = try await service.changes(after: position, epoch: epoch, full: true)
            try Task.checkCancellation()
            if epoch == nil, page.epoch != sync.epoch { try await store.forgetDeviceSyncRecords(id) }
            epoch = page.epoch
            try await store.receiveDeviceSync(id, page.records, position: nil)
            keys.formUnion(page.records.map(\.key))
            position = page.next
            if !page.hasMore { break }
        }
        try await store.completeDeviceSyncReading(id, keys: keys, epoch: epoch ?? sync.epoch, position: position)
        return keys.count
    }

    // MARK: Taking in

    /// Returns whether every file needed arrived.
    private func takeIn() async throws -> Bool {
        var after: DeviceSyncEntityKey?, isComplete = true
        repeat {
            let page = try await store.reading { [id, after] in try $0.deviceSyncArrivals(id, after: after, limit: Self.arrivalsAtOnce) }
            let found = try await inParallel(page.files) { file -> (String, String?)? in
                let data: Data
                do { data = try await service.file(file.hash) } catch DeviceSyncProblem.notFound { return nil }
                if file.isLyrics { return LibraryStore.contentHash(data) == file.hash ? (file.hash, String(decoding: data, as: UTF8.self)) : nil }
                guard LibraryStore.contentHash(data) == file.hash else { return nil }
                _ = try await store.reading { try $0.storeArtwork(data: data, ext: file.ext) }
                return (file.hash, nil)
            }
            try Task.checkCancellation()
            if found.contains(where: { $0 == nil }) { isComplete = false }
            var lyrics: [String: String] = [:]
            for case let (hash, text?)? in found { lyrics[hash] = text }
            if !page.entities.isEmpty { try await store.takeInDeviceSync(id, page.entities, lyrics: lyrics) }
            after = page.next
        } while after != nil
        return isComplete
    }

    // MARK: Sending

    /// Returns whether another device was faster with something, which is
    /// to be taken in first.
    private func send(epoch: String, _ report: inout Report) async throws -> Bool {
        var after: DeviceSyncEntityKey?, hasConflicts = false, asks = true
        repeat {
            let page = try await store.reading { [id, after] in try $0.deviceSyncDepartures(id, after: after) }
            let changes = page.entities.flatMap(\.changes)
            var outcomes = [DeviceSyncOutcome?](repeating: nil, count: changes.count)
            // What the server has itself is not sent.
            let questions = asks ? changes.indices.filter { changes[$0].question != nil } : []
            let answers = try await inParallel(questions) { index in try await (index, question(changes[index].question!)) }
            if answers.contains(where: { $0.1 == nil }) { asks = false }
            var sending = changes.indices.filter { changes[$0].question == nil }
            for (index, hasOwn) in answers {
                if hasOwn == true { outcomes[index] = .unneeded }
                if hasOwn == false { sending.append(index) }
            }
            for start in stride(from: 0, to: sending.count, by: Self.changesAtOnce) {
                let part = Array(sending[start..<min(start + Self.changesAtOnce, sending.count)])
                for (index, outcome) in try await submit(part.map { ($0, changes[$0]) }, epoch: epoch) { outcomes[index] = outcome }
            }
            var settled: [(entity: DeviceSyncDeparture, outcomes: [DeviceSyncOutcome?])] = [], first = 0
            for entity in page.entities {
                settled.append((entity, Array(outcomes[first..<first + entity.changes.count])))
                first += entity.changes.count
            }
            if !settled.isEmpty { try await store.settleDeviceSync(id, settled) }
            for outcome in outcomes {
                switch outcome {
                case .stored: report.sent += 1
                case .unneeded: report.unneeded += 1
                case .conflict: hasConflicts = true
                case nil: report.isIncomplete = true
                }
            }
            after = page.next
        } while after != nil
        return hasConflicts
    }

    private func submit(_ changes: [(Int, DeviceSyncChange)], epoch: String) async throws -> [(Int, DeviceSyncOutcome)] {
        var result: [(Int, DeviceSyncOutcome)] = [], again: [(Int, DeviceSyncChange)] = [], files: Set<String> = []
        for (item, answer) in zip(changes, try await service.send(changes.map(\.1), epoch: epoch)) {
            switch answer {
            case .outcome(let outcome): result.append((item.0, outcome))
            case .needsFiles(let missing):
                again.append(item)
                files.formUnion(missing)
            }
        }
        guard !again.isEmpty else { return result }
        let sent = try await inParallel(files.sorted()) { hash -> String? in
            guard let data = try await store.reading({ try $0.deviceSyncFile(hash) }) else { return nil }
            do { try await service.sendFile(hash, data) } catch DeviceSyncProblem.tooLarge { return nil }
            return hash
        }
        let arrived = Set(sent.compactMap { $0 })
        let ready = again.filter { $0.1.value?.hash.map(arrived.contains) ?? true }
        guard !ready.isEmpty else { return result }
        for (item, answer) in zip(ready, try await service.send(ready.map(\.1), epoch: epoch)) {
            if case .outcome(let outcome) = answer { result.append((item.0, outcome)) }
        }
        return result
    }

    private func inParallel<Item: Sendable, Value: Sendable>(_ items: [Item], _ body: @escaping @Sendable (Item) async throws -> Value) async throws -> [Value] {
        try await withThrowingTaskGroup(of: Value.self) { group in
            var rest = items.makeIterator(), result: [Value] = []
            for _ in 0..<Self.filesAtOnce {
                guard let item = rest.next() else { break }
                group.addTask { try await body(item) }
            }
            while let value = try await group.next() {
                result.append(value)
                if let item = rest.next() { group.addTask { try await body(item) } }
            }
            return result
        }
    }
}

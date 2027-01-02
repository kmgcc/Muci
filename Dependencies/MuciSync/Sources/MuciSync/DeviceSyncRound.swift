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
        /// Lyrics, covers and the like beyond what the round may send.
        public var filesLeft = 0
        /// Nothing moved, and nothing is left to do.
        public var isEmpty: Bool { self == Report() }
    }

    /// Everything is compared this often, beside what was noted as changed.
    static let compareInterval: Int64 = 24 * 3600 * 1000
    private static let changesAtOnce = 200
    private static let bytesAtOnce = 8 << 20
    private static let filesAtOnce = 4
    /// Few enough that an edit made meanwhile need not wait.
    private static let arrivalsAtOnce = 50
    /// Another device may change the same again while this one sends.
    private static let attempts = 4

    private let store: LibraryStore
    private let id: String
    private let service: any DeviceSyncService
    private let question: Question
    private let progress: @Sendable (Report) -> Void
    private let fileLimit: Int
    private let pause: @Sendable () async throws -> Void

    /// `progress`: how far it has come, now and then. `fileLimit`: how many
    /// values with a file it sends, the others stay for another round.
    /// `pause`: returns when the round may go on.
    public init(_ id: String, in store: LibraryStore, with service: any DeviceSyncService, progress: @escaping @Sendable (Report) -> Void = { _ in },
                fileLimit: Int = .max, pause: @escaping @Sendable () async throws -> Void = { try Task.checkCancellation() },
                question: @escaping Question) {
        self.id = id
        self.store = store
        self.service = service
        self.question = question
        self.progress = progress
        self.fileLimit = fileLimit
        self.pause = pause
    }

    public func run() async throws -> Report {
        var report = Report()
        report.received = try await read()
        progress(report)
        var epoch = "", files = fileLimit
        for attempt in 1...Self.attempts {
            guard let sync = try await sync() else { return report }
            epoch = sync.epoch
            if attempt == 1, sync.comparedAt.map({ LibraryStore.nowMs() - $0 > Self.compareInterval }) ?? true {
                try await store.compareAllForDeviceSync(id)
            }
            report.isIncomplete = try await !takeIn()
            guard try await send(epoch: epoch, files: &files, &report) else { break }
            if attempt == Self.attempts { report.isIncomplete = true }
        }
        try await store.noteDeviceSynced(id)
        return report
    }

    /// What a round would move. The library stays as it is.
    public func outlook() async throws -> DeviceSyncOutlook {
        _ = try await read()
        try await store.compareAllForDeviceSync(id)
        return try await store.reading { [id] in try $0.deviceSyncOutlook(id) }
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
                try await pause()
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
            try await pause()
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
                do {
                    if file.kind == .lyrics {
                        let data = try await service.file(file.hash)
                        return LibraryStore.contentHash(data) == file.hash ? (file.hash, String(decoding: data, as: UTF8.self)) : nil
                    }
                    let place = FileManager.default.temporaryDirectory.appendingPathComponent("DeviceSync-\(UUID().uuidString)")
                    defer { try? FileManager.default.removeItem(at: place) }
                    try await service.file(file.hash, to: place)
                    return try await store.reading { try $0.keepDeviceSyncFile(file, at: place) } ? (file.hash, nil) : nil
                } catch DeviceSyncProblem.notFound { return nil }
            }
            try await pause()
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
    private func send(epoch: String, files: inout Int, _ report: inout Report) async throws -> Bool {
        var after: DeviceSyncEntityKey?, hasConflicts = false, asks = true
        report.filesLeft = 0
        repeat {
            try await pause()
            let page = try await store.reading { [id, after] in try $0.deviceSyncDepartures(id, after: after) }
            let changes = page.entities.flatMap(\.changes)
            var outcomes = [DeviceSyncOutcome?](repeating: nil, count: changes.count)
            var later: Set<Int> = []
            for index in changes.indices where changes[index].value?.hash != nil {
                if files > 0 { files -= 1 } else { later.insert(index) }
            }
            report.filesLeft += later.count
            // What the server has itself is not sent.
            let questions = asks ? changes.indices.filter { changes[$0].question != nil && !later.contains($0) } : []
            let answers = try await inParallel(questions) { index in try await (index, question(changes[index].question!)) }
            if answers.contains(where: { $0.1 == nil }) { asks = false }
            var sending = changes.indices.filter { changes[$0].question == nil && !later.contains($0) }
            for (index, hasOwn) in answers {
                if hasOwn == true { outcomes[index] = .unneeded }
                if hasOwn == false { sending.append(index) }
            }
            while !sending.isEmpty {
                try await pause()
                var size = 0
                let part = sending.prefix(Self.changesAtOnce).prefix {
                    defer { size += changes[$0].size }
                    return size == 0 || size + changes[$0].size <= Self.bytesAtOnce
                }
                sending.removeFirst(part.count)
                for (index, outcome) in try await submit(part.map { ($0, changes[$0]) }, epoch: epoch) { outcomes[index] = outcome }
            }
            var settled: [(entity: DeviceSyncDeparture, outcomes: [DeviceSyncOutcome?])] = [], first = 0
            for entity in page.entities {
                settled.append((entity, Array(outcomes[first..<first + entity.changes.count])))
                first += entity.changes.count
            }
            if !settled.isEmpty { try await store.settleDeviceSync(id, settled) }
            defer { progress(report) }
            for (index, outcome) in outcomes.enumerated() where !later.contains(index) {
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
            guard let content = try await store.reading({ try $0.deviceSyncFile(hash) }) else { return nil }
            do { try await service.sendFile(hash, content) } catch DeviceSyncProblem.tooLarge { return nil }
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

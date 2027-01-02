import Foundation
import MuciLibraryStore
@testable import MuciSync

/// Behaves as the service's `docs/api.md` says.
actor MemoryService: DeviceSyncService {
    private struct Stored { var record: DeviceSyncRecord; var json: Data? }
    private var records: [DeviceSyncKey: Stored] = [:]
    private var files: [String: Data] = [:]
    private var seq: Int64 = 0
    private var epoch = UUID().uuidString
    private var forgotten: Int64 = 0

    func changes(after position: Int64, epoch: String?, full: Bool) throws -> DeviceSyncPage {
        if epoch != self.epoch, epoch != nil || position > 0 { throw DeviceSyncProblem.resync }
        if !full, position > 0, position < forgotten { throw DeviceSyncProblem.resync }
        let found = records.values.map(\.record).filter { $0.seq > position }.sorted { $0.seq < $1.seq }
        let page = Array(found.prefix(100))
        return DeviceSyncPage(records: page, next: found.count > 100 ? page.last!.seq : seq, hasMore: found.count > 100, epoch: self.epoch)
    }

    func send(_ changes: [DeviceSyncChange], epoch: String) throws -> [DeviceSyncAnswer] {
        guard epoch == self.epoch else { throw DeviceSyncProblem.resync }
        return changes.map { change in
            let current = records[change.key]
            if let current, current.record.value == change.value { return .outcome(.stored(seq: current.record.seq)) }
            if current == nil, change.value == nil { return .outcome(.stored(seq: 0)) }
            guard change.base == current?.record.seq ?? 0 else { return .outcome(.conflict(current?.record)) }
            if let hash = change.value?.hash, files[hash] == nil { return .needsFiles([hash]) }
            seq += 1
            records[change.key] = Stored(record: DeviceSyncRecord(key: change.key, value: change.value, modifiedAt: change.modifiedAt, seq: seq))
            return .outcome(.stored(seq: seq))
        }
    }

    func file(_ hash: String) throws -> Data {
        guard let data = files[hash] else { throw DeviceSyncProblem.notFound }
        return data
    }

    func file(_ hash: String, to place: URL) throws { try file(hash).write(to: place) }

    func sendFile(_ hash: String, _ content: DeviceSyncContent) throws {
        switch content {
        case .data(let data): files[hash] = data
        case .file(let url): files[hash] = try Data(contentsOf: url)
        }
    }

    /// As from a backup made before `position`.
    func restore(to position: Int64) {
        records = records.filter { $0.value.record.seq <= position }
        seq = position
        epoch = UUID().uuidString
    }

    /// Deletions are only kept for a time.
    func forgetDeletions() {
        records = records.filter { $0.value.record.value != nil }
        forgotten = seq
    }

    var position: Int64 { seq }
}

enum Services {
    /// A running Muci Sync to test against, which takes any account.
    static let address = ProcessInfo.processInfo.environment["MUCI_SYNC_URL"].flatMap(URL.init(string:))

    /// One connection for each device, to an account of its own.
    static func make(_ devices: Int) async throws -> [(any DeviceSyncService, epoch: String)] {
        guard let address else {
            let service = MemoryService()
            return Array(repeating: (service, "none"), count: devices)
        }
        let account = UUID().uuidString
        var result: [(any DeviceSyncService, epoch: String)] = []
        for device in 1...devices {
            let connection = try await MuciSyncService.connect(address, signIn: .init(username: account, token: "t", salt: "s"),
                                                               deviceName: "Mac \(device)", deviceID: nil)
            result.append((MuciSyncService(address: address, token: connection.token), connection.epoch))
        }
        return result
    }
}

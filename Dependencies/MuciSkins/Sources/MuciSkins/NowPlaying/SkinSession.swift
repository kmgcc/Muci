import Foundation
import Observation

/// Host-local identity and asynchronous work. Playback and lyrics keep their existing owners.
@Observable
@MainActor
public final class SkinSession {
    private static let activeSessions = NSHashTable<SkinSession>.weakObjects()

    /// Shared caches stay warm while any host still presents the skin. The
    /// weak index does not extend a host's lifetime.
    static var activeSkinIDs: Set<String> {
        autoreleasepool {
            Set(activeSessions.allObjects.compactMap(\.activeSkinID))
        }
    }

    public private(set) var generation: UInt64 = 0
    @ObservationIgnored private var activeSkinID: String?
    @ObservationIgnored private var activeRevision: UInt64 = 0
    @ObservationIgnored private var work: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var cleanups: [UUID: @MainActor () -> Void] = [:]

    public init() {}

    public func activate(_ skinID: String, revision: UInt64 = 0) {
        guard activeSkinID != skinID || activeRevision != revision else { return }
        if activeSkinID != nil {
            cancelWork()
            generation &+= 1
        }
        activeSkinID = skinID
        activeRevision = revision
        Self.activeSessions.add(self)
    }

    public func deactivate() {
        cancelWork()
        Self.activeSessions.remove(self)
        activeSkinID = nil
        generation &+= 1
    }

    public func identity(for skinID: String) -> String {
        "\(skinID)_\(generation)"
    }

    public func perform(_ operation: @escaping @MainActor () async -> Void) {
        let id = UUID()
        work[id] = Task { [weak self] in
            await operation()
            self?.work.removeValue(forKey: id)
        }
    }

    /// Register instance-owned subscriptions or rendering resources. Shared services
    /// retain their owner; the cleanup only releases this scene's lease.
    @discardableResult
    func registerCleanup(_ cleanup: @escaping @MainActor () -> Void) -> UUID {
        let id = UUID()
        cleanups[id] = cleanup
        return id
    }

    func removeCleanup(_ id: UUID) { cleanups.removeValue(forKey: id) }

    private func cancelWork() {
        work.values.forEach { $0.cancel() }
        work.removeAll()
        let retiring = Array(cleanups.values)
        cleanups.removeAll()
        retiring.forEach { $0() }
    }
}

import Foundation
import GRDB

/// The library row as the app shows it.
public struct LibraryInfo: Sendable, Equatable {
    public var id: String
    public var instanceID: String
    public var displayName: String
    /// "managed", "referenced", or "undecided" before the first local song.
    public var mode: String
    public var migratedFrom: String?
}

/// What the session open sequence found (design §16.2).
public struct OpenedLibrary: Sendable {
    public let store: LibraryStore
    public let info: LibraryInfo
    /// `.copyOf` needs the user's answer before the session goes on:
    /// `becomeNewLibrary()` or open the original instead.
    public let identity: LibraryOpenIdentity
    public let compensation: FileOperationRecovery
}

/// Queries are synchronous GRDB reads. Calling them from the main actor
/// would block it (an `async` wrapper on its own stays on the caller under
/// Approachable Concurrency), so the app goes through this queue.
private let readQueue = DispatchQueue(label: "MuciLibraryStore.read", qos: .userInitiated, attributes: .concurrent)

extension LibraryStore {
    /// Runs `body` off the caller's thread; the caller only suspends.
    public func reading<T: Sendable>(_ body: @escaping @Sendable (LibraryStore) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            readQueue.async { continuation.resume(with: Result { try body(self) }) }
        }
    }

    public func libraryInfo() throws -> LibraryInfo {
        try pool.read { db in
            guard let info = try LibraryInfo.fetch(db) else { throw LibraryStoreError.damaged }
            return info
        }
    }

    /// §16.2 steps 2–5 for a resolved root: lease, schema check and upgrade,
    /// unfinished-migration refusal, copy detection, file operation
    /// compensation. A same, first-open or moved library records its file
    /// identity; a copy is left for the caller to decide.
    public static func openSession(at root: URL, registry: LibraryRegistryV2) throws -> OpenedLibrary {
        let store = try open(at: root)
        do {
            let identity = try store.checkOpenIdentity(registry: registry)
            switch identity {
            case .firstOpen, .moved: try store.recordFileIdentity()
            case .same, .copyOf: break
            }
            let compensation = try store.compensateFileOperations()
            try store.closeInterruptedImports()
            return OpenedLibrary(store: store, info: try store.libraryInfo(), identity: identity, compensation: compensation)
        } catch {
            try? store.close()
            throw error
        }
    }
}

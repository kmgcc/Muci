import Foundation
import MuciLibraryStore

/// Where records and files are kept for all devices of an account. It does
/// not know what they mean; it only makes sure that nobody overwrites a
/// version they have not seen.
public protocol DeviceSyncService: Sendable {
    /// Records after `position`, a page at a time. `full`: everything is being
    /// read from the start.
    func changes(after position: Int64, epoch: String?, full: Bool) async throws -> DeviceSyncPage
    /// One answer for each change, in order.
    func send(_ changes: [DeviceSyncChange], epoch: String) async throws -> [DeviceSyncAnswer]
    func file(_ hash: String) async throws -> Data
    /// Writes the file to `place`; videos are not held in memory.
    func file(_ hash: String, to place: URL) async throws
    func sendFile(_ hash: String, _ content: DeviceSyncContent) async throws
}

public struct DeviceSyncPage: Sendable {
    /// Without those this version does not know.
    public var records: [DeviceSyncRecord]
    public var next: Int64
    public var hasMore: Bool
    public var epoch: String

    public init(records: [DeviceSyncRecord], next: Int64, hasMore: Bool, epoch: String) {
        self.records = records
        self.next = next
        self.hasMore = hasMore
        self.epoch = epoch
    }
}

public enum DeviceSyncAnswer: Sendable {
    case outcome(DeviceSyncOutcome)
    /// These files have to be sent first.
    case needsFiles([String])
}

public enum DeviceSyncProblem: Error, Equatable {
    case unreachable
    /// This Mac has no network.
    case offline
    /// Something else answers at this address.
    case otherService
    case needsSecureAddress
    case wrongSignIn, tooManyAttempts
    /// The service cannot ask the music server about the sign-in.
    case serverUnreachable
    /// This device was removed, or its sign-in no longer holds.
    case signedOut
    /// The position is no longer known; everything has to be read again.
    case resync
    case noSpace, tooLarge, notFound
    /// The disk of this Mac is full.
    case noSpaceHere
    case failed(String)
}

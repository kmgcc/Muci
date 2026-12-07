import Darwin
import Foundation
import Synchronization

@_silgen_name("flock") private func bsdFlock(_ fd: Int32, _ operation: Int32) -> Int32

public enum LibraryLeaseError: Error, Equatable, Sendable {
    /// Another Muci process (or another open in this one) holds the lock.
    case inUse(URL)
    /// The volume cannot lock files, so a second writer could not be kept out.
    case unsupported(URL)
    case cannotOpen(String, Int32)
}

/// Cross-process single-writer lease (design §2.2 `Library.lock`): a BSD
/// advisory lock the kernel drops when the process exits. Same mechanism as
/// v1's `Settings/.writer.lock`, so the two can be checked the same way.
/// flock locks belong to the open file description: a second acquire in the
/// same process fails too.
public final class LibraryLease: Sendable {
    public let lockURL: URL
    private let descriptor: Mutex<Int32>

    private init(lockURL: URL, descriptor: Int32) {
        self.lockURL = lockURL
        self.descriptor = Mutex(descriptor)
    }

    deinit { release() }

    public var isHeld: Bool { descriptor.withLock { $0 >= 0 } }

    public func release() {
        let fd = descriptor.withLock { fd -> Int32 in defer { fd = -1 }; return fd }
        guard fd >= 0 else { return }
        _ = bsdFlock(fd, LOCK_UN)
        _ = Darwin.close(fd)
    }

    /// The v2 lease: a zero-byte `Library.lock` in the library root. The
    /// root must exist; a missing root is never recreated here.
    public static func acquire(libraryRoot root: URL) throws -> LibraryLease {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw LibraryLeaseError.cannotOpen(root.path, ENOENT)
        }
        let url = root.appendingPathComponent("Library.lock")
        let fd = Darwin.open(url.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, mode_t(S_IRUSR | S_IWUSR))
        guard fd >= 0 else { throw LibraryLeaseError.cannotOpen(url.path, errno) }
        return try lock(fd, url)
    }

    /// Holds a v1 library's writer lock for the length of a migration so an
    /// old build cannot write it meanwhile. Opened read-only and never
    /// created: the old library is not written (design §14.4). `nil` when
    /// the lock file does not exist (the old App never opened it).
    public static func holdLegacy(libraryRoot root: URL) throws -> LibraryLease? {
        let url = root.appendingPathComponent("Settings/.writer.lock")
        let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw LibraryLeaseError.cannotOpen(url.path, errno)
        }
        return try lock(fd, url)
    }

    private static func lock(_ fd: Int32, _ url: URL) throws -> LibraryLease {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            let code = errno
            _ = Darwin.close(fd)
            throw LibraryLeaseError.cannotOpen(url.path, code == 0 ? EINVAL : code)
        }
        guard bsdFlock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            _ = Darwin.close(fd)
            switch code {
            case EWOULDBLOCK: throw LibraryLeaseError.inUse(url)
            case ENOTSUP, EOPNOTSUPP: throw LibraryLeaseError.unsupported(url)
            default: throw LibraryLeaseError.cannotOpen(url.path, code)
            }
        }
        return LibraryLease(lockURL: url, descriptor: fd)
    }
}

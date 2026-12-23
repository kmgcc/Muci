import Darwin
import Foundation

/// How much an old library takes, and how much deleting it would give back.
/// The migration clones files on the same volume, so most of what Finder
/// shows may be shared with the new library.
public struct LegacyLibrarySize: Sendable, Equatable {
    /// What Finder shows.
    public var totalBytes: Int64 = 0
    /// Blocks nothing else uses.
    public var freeableBytes: Int64 = 0

    public static func measure(_ root: URL) -> LegacyLibrarySize {
        var result = LegacyLibrarySize()
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .totalFileAllocatedSizeKey]
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys)) else { return result }
        while let url = autoreleasepool(invoking: { walker.nextObject() as? URL }) {
            autoreleasepool {
                guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true else { return }
                result.totalBytes += Int64(values.fileSize ?? 0)
                result.freeableBytes += privateBytes(url) ?? Int64(values.totalFileAllocatedSize ?? 0)
            }
        }
        return result
    }

    /// APFS only; nil elsewhere.
    static func privateBytes(_ url: URL) -> Int64? {
        struct Answer {
            var length: UInt32 = 0
            var size: (UInt32, UInt32) = (0, 0)  // off_t, packed after the length
        }
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.forkattr = attrgroup_t(ATTR_CMNEXT_PRIVATESIZE)
        var answer = Answer()
        let options = UInt32(FSOPT_NOFOLLOW) | UInt32(FSOPT_ATTR_CMN_EXTENDED)
        guard getattrlist(url.path, &request, &answer, MemoryLayout<Answer>.size, options) == 0,
              answer.length == UInt32(MemoryLayout<Answer>.size) else { return nil }
        return Int64(bitPattern: UInt64(answer.size.0) | UInt64(answer.size.1) << 32)
    }
}

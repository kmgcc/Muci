import Foundation

// ICU collation C API from libicucore (exported by the public SDK's
// libicucore.tbd; the ucol.h header itself is not in the SDK).
@_silgen_name("ucol_open") private func ucol_open(_ locale: UnsafePointer<CChar>?, _ status: UnsafeMutablePointer<Int32>) -> OpaquePointer?
@_silgen_name("ucol_setStrength") private func ucol_setStrength(_ collator: OpaquePointer?, _ strength: Int32)
@_silgen_name("ucol_getSortKey") private func ucol_getSortKey(_ collator: OpaquePointer?, _ source: UnsafePointer<UInt16>?, _ length: Int32,
                                                              _ result: UnsafeMutablePointer<UInt8>?, _ capacity: Int32) -> Int32
@_silgen_name("ucol_close") private func ucol_close(_ collator: OpaquePointer?)

/// Sort keys whose byte order equals a locale's collation order (design
/// §8.4): `ORDER BY title_key` in SQLite then matches v1's
/// `localizedCaseInsensitiveCompare` without a Swift callback per compare.
/// ICU collators are not thread-safe; a lock serializes use of one instance.
public final class CollationKeyMaker: @unchecked Sendable {
    public let locale: String
    private let collator: OpaquePointer?
    private var buffer = [UInt8](repeating: 0, count: 512)
    private let lock = NSLock()

    /// strength: 0 primary, 1 secondary (case-insensitive), 2 tertiary.
    public init(locale: String = Locale.current.identifier, strength: Int32 = 1) {
        self.locale = locale
        var status: Int32 = 0
        collator = locale.withCString { ucol_open($0, &status) }
        ucol_setStrength(collator, strength)
    }

    deinit { ucol_close(collator) }

    public func key(_ text: String) -> Data {
        lock.lock()
        defer { lock.unlock() }
        let utf16 = Array(text.utf16)
        var length = utf16.withUnsafeBufferPointer { ucol_getSortKey(collator, $0.baseAddress, Int32($0.count), &buffer, Int32(buffer.count)) }
        if Int(length) > buffer.count {
            buffer = [UInt8](repeating: 0, count: Int(length))
            length = utf16.withUnsafeBufferPointer { ucol_getSortKey(collator, $0.baseAddress, Int32($0.count), &buffer, Int32(buffer.count)) }
        }
        // The key ends with a 0 byte; drop it so prefixes sort first under memcmp.
        return Data(buffer[0..<max(0, Int(length) - 1)])
    }
}

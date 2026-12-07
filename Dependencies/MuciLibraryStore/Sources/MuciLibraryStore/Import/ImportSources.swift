import Foundation

/// One file seen by the enumerator. Only identity and size; no metadata yet.
public struct ScannedFile: Sendable {
    public var url: URL
    public var relativePath: String
    public var volumeUUID: String?
    public var fileID: UInt64?
    public var size: Int64
    public var mtimeNs: Int64

    public init(url: URL, relativePath: String, volumeUUID: String?, fileID: UInt64?, size: Int64, mtimeNs: Int64) {
        self.url = url
        self.relativePath = relativePath
        self.volumeUUID = volumeUUID
        self.fileID = fileID
        self.size = size
        self.mtimeNs = mtimeNs
    }

    /// Dedupe key (design §9.5): physical identity when available, else the path.
    var dedupeKey: String {
        if let volumeUUID, let fileID { return "\(volumeUUID):\(fileID)" }
        return "path:\(relativePath)"
    }
}

/// Lazily walks a directory tree and yields batches of audio files. Nothing
/// is listed ahead of the consumer: each `next()` lists only as many
/// directories as it needs to fill one batch, so a 20k-file tree never sits
/// in memory as a URL array (design §9.5 「枚举是流」).
public struct DirectoryBatchSequence: AsyncSequence, Sendable {
    public typealias Element = [ScannedFile]

    public static let audioExtensions: Set<String> = [
        "mp3", "m4a", "aac", "flac", "wav", "aif", "aiff", "alac", "ogg", "opus",
        "wv", "ape", "dsf", "dff", "caf",
    ]

    let root: URL
    let batchSize: Int

    public init(root: URL, batchSize: Int) {
        self.root = root.standardizedFileURL
        self.batchSize = batchSize
    }

    public func makeAsyncIterator() -> Iterator {
        Iterator(root: root, batchSize: batchSize)
    }

    public struct Iterator: AsyncIteratorProtocol {
        private let root: URL
        private let rootPathLength: Int
        private let batchSize: Int
        private let volumeUUID: String?
        private var pendingDirectories: [URL]
        private var pendingFiles: [ScannedFile] = []

        private static let keys: [URLResourceKey] = [
            .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
            .fileSizeKey, .contentModificationDateKey, .fileIdentifierKey,
        ]

        init(root: URL, batchSize: Int) {
            self.root = root
            rootPathLength = root.path.count + 1
            self.batchSize = batchSize
            volumeUUID = try? root.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
            pendingDirectories = [root]
        }

        public mutating func next() async throws -> [ScannedFile]? {
            while pendingFiles.count < batchSize, let directory = pendingDirectories.popLast() {
                try Task.checkCancellation()
                list(directory)
            }
            guard !pendingFiles.isEmpty else { return nil }
            let take = Swift.min(batchSize, pendingFiles.count)
            let batch = Array(pendingFiles.prefix(take))
            pendingFiles.removeFirst(take)
            return batch
        }

        private mutating func list(_ directory: URL) {
            autoreleasepool {
                guard let children = try? FileManager.default.contentsOfDirectory(
                    at: directory,
                    includingPropertiesForKeys: Self.keys,
                    options: [.skipsHiddenFiles, .skipsPackageDescendants]
                ) else { return }
                var subdirectories: [URL] = []
                for child in children {
                    guard let values = try? child.resourceValues(forKeys: Set(Self.keys)) else { continue }
                    // Symbolic links inside a source are not followed (design §12.3).
                    if values.isSymbolicLink == true { continue }
                    if values.isDirectory == true {
                        subdirectories.append(child)
                        continue
                    }
                    guard values.isRegularFile == true,
                          Self.audioExtensionsContains(child.pathExtension) else { continue }
                    let path = child.path
                    let relative = path.count > rootPathLength ? String(path.dropFirst(rootPathLength)) : child.lastPathComponent
                    let mtime = values.contentModificationDate.map { Int64($0.timeIntervalSince1970 * 1_000_000_000) } ?? 0
                    pendingFiles.append(ScannedFile(
                        url: child,
                        relativePath: relative,
                        volumeUUID: volumeUUID,
                        fileID: values.fileIdentifier,
                        size: Int64(values.fileSize ?? 0),
                        mtimeNs: mtime
                    ))
                }
                // Reverse so popLast visits directories in listing order.
                pendingDirectories.append(contentsOf: subdirectories.sorted { $0.path > $1.path })
            }
        }

        private static func audioExtensionsContains(_ ext: String) -> Bool {
            DirectoryBatchSequence.audioExtensions.contains(ext.lowercased())
        }
    }
}

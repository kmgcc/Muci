import Foundation

/// One file seen by the enumerator. Only identity and size; no metadata yet.
public struct ScannedFile: Sendable, Equatable {
    public var url: URL
    /// The source it was found in; `nil`: chosen on its own.
    public var sourceID: String?
    /// Below the source's root.
    public var relativePath: String
    public var volumeUUID: String?
    public var fileID: UInt64?
    public var size: Int64
    public var mtimeNs: Int64

    public init(url: URL, sourceID: String? = nil, relativePath: String, volumeUUID: String?, fileID: UInt64?, size: Int64, mtimeNs: Int64) {
        self.url = url
        self.sourceID = sourceID
        self.relativePath = relativePath
        self.volumeUUID = volumeUUID
        self.fileID = fileID
        self.size = size
        self.mtimeNs = mtimeNs
    }

    /// A file on disk; `nil` when it is not a readable regular file.
    public init?(url: URL, sourceID: String? = nil, relativePath: String = "") {
        guard let stat = ImportFileStat.of(url) else { return nil }
        self.init(url: url, sourceID: sourceID, relativePath: relativePath, volumeUUID: stat.volumeUUID,
                  fileID: UInt64(bitPattern: stat.fileID), size: stat.size, mtimeNs: stat.mtimeNs)
    }

    public var stat: ImportFileStat {
        ImportFileStat(volumeUUID: volumeUUID, fileID: fileID.map { Int64(bitPattern: $0) } ?? 0, size: size, mtimeNs: mtimeNs)
    }

    /// Dedupe key (design §9.5): physical identity when available, else the path.
    var dedupeKey: String {
        if let volumeUUID, let fileID { return "\(volumeUUID):\(fileID)" }
        return "path:\(url.path)"
    }
}

/// One place an import reads: a folder with everything below it, or a file.
public struct ImportRoot: Sendable {
    public var url: URL
    public var sourceID: String?
    /// Where `url` lies below the source's root: a folder inside a source,
    /// or the file's path in its source. Empty for the root itself.
    public var basePath: String
    /// Folders of the source the user left out.
    public var excludedPaths: Set<String>

    public init(url: URL, sourceID: String? = nil, basePath: String = "", excludedPaths: Set<String> = []) {
        self.url = url
        self.sourceID = sourceID
        self.basePath = basePath
        self.excludedPaths = excludedPaths
    }
}

/// Lazily walks folders and yields batches of audio files. Nothing is
/// listed ahead of the consumer: each `next()` lists only as many
/// directories as it needs to fill one batch, so a 20k-file tree never sits
/// in memory as a URL array (design §9.5 「枚举是流」).
public struct DirectoryBatchSequence: AsyncSequence, Sendable {
    public typealias Element = [ScannedFile]

    public static let audioExtensions: Set<String> = [
        "mp3", "m4a", "aac", "flac", "wav", "aif", "aiff", "alac", "ogg", "opus",
        "wv", "ape", "dsf", "dff", "caf",
    ]

    let roots: [ImportRoot]
    let batchSize: Int
    let extensions: Set<String>
    let skips: @Sendable (URL) -> Bool

    /// `skips`: files to pass over, such as audio the app made itself from
    /// an NCM file or a movie.
    public init(roots: [ImportRoot], batchSize: Int = 100, extensions: Set<String> = audioExtensions,
                skips: @escaping @Sendable (URL) -> Bool = { _ in false }) {
        self.roots = roots.map { ImportRoot(url: $0.url.standardizedFileURL, sourceID: $0.sourceID, basePath: $0.basePath, excludedPaths: $0.excludedPaths) }
        self.batchSize = batchSize
        self.extensions = extensions
        self.skips = skips
    }

    public init(root: URL, batchSize: Int) {
        self.init(roots: [ImportRoot(url: root)], batchSize: batchSize)
    }

    public func makeAsyncIterator() -> Iterator { Iterator(self) }

    /// How many files there are, for a progress bar; holds none of them.
    public func count() async throws -> Int {
        var total = 0
        for try await batch in self { total += batch.count }
        return total
    }

    public struct Iterator: AsyncIteratorProtocol {
        private let sequence: DirectoryBatchSequence
        private var pendingRoots: [ImportRoot]
        private var root: ImportRoot?
        private var volumeUUID: String?
        /// With their path below the root: the system may spell a child's
        /// full path otherwise (`/private/var`).
        private var pendingDirectories: [(url: URL, path: String)] = []
        private var pendingFiles: [ScannedFile] = []

        init(_ sequence: DirectoryBatchSequence) {
            self.sequence = sequence
            pendingRoots = sequence.roots.reversed()
        }

        public mutating func next() async throws -> [ScannedFile]? {
            while pendingFiles.count < sequence.batchSize {
                try Task.checkCancellation()
                if let directory = pendingDirectories.popLast() {
                    list(directory)
                } else if let next = pendingRoots.popLast() {
                    open(next)
                } else {
                    break
                }
            }
            guard !pendingFiles.isEmpty else { return nil }
            let take = Swift.min(sequence.batchSize, pendingFiles.count)
            let batch = Array(pendingFiles.prefix(take))
            pendingFiles.removeFirst(take)
            return batch
        }

        private mutating func open(_ root: ImportRoot) {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: root.url.path, isDirectory: &isDirectory) else { return }
            self.root = root
            volumeUUID = try? root.url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
            if isDirectory.boolValue {
                pendingDirectories = [(root.url, root.basePath)]
            } else {
                // A file chosen on its own is taken as it is: the user saw it.
                add(root.url, relativePath: root.basePath)
            }
        }

        private mutating func add(_ url: URL, relativePath: String) {
            var info = stat()
            guard stat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return }
            pendingFiles.append(ScannedFile(
                url: url, sourceID: root?.sourceID, relativePath: relativePath, volumeUUID: volumeUUID, fileID: UInt64(info.st_ino),
                size: Int64(info.st_size), mtimeNs: Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)))
        }

        private mutating func list(_ directory: (url: URL, path: String)) {
            guard let root else { return }
            guard let listing = try? FolderReader.list(directory.url) else { return }
            func inOrder(_ urls: [URL]) -> [(url: URL, path: String)] {
                urls.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                    .map { ($0, directory.path.isEmpty ? $0.lastPathComponent : directory.path + "/" + $0.lastPathComponent) }
            }
            for (file, path) in inOrder(listing.files) where sequence.extensions.contains(file.pathExtension.lowercased()) && !sequence.skips(file) {
                add(file, relativePath: path)
            }
            // Reversed, so popLast visits folders in listing order.
            pendingDirectories.append(contentsOf: inOrder(listing.folders).filter { !root.excludedPaths.contains($0.path) }.reversed())
        }
    }
}

/// Files already found, in batches: what the file sync hands to the import.
public struct ListedFiles: AsyncSequence, Sendable {
    public typealias Element = [ScannedFile]
    let files: [ScannedFile]
    let batchSize: Int

    public init(_ files: [ScannedFile], batchSize: Int = 100) {
        self.files = files
        self.batchSize = batchSize
    }

    public struct Iterator: AsyncIteratorProtocol {
        var rest: ArraySlice<ScannedFile>
        let batchSize: Int

        public mutating func next() async -> [ScannedFile]? {
            guard !rest.isEmpty else { return nil }
            defer { rest = rest.dropFirst(batchSize) }
            return Array(rest.prefix(batchSize))
        }
    }

    public func makeAsyncIterator() -> Iterator { Iterator(rest: files[...], batchSize: batchSize) }
}

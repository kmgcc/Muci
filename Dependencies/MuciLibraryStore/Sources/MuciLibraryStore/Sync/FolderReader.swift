import Foundation

/// One folder, not its subfolders. Imports and the file sync list folders
/// the same way: hidden files (`._` companions on exFAT), links, aliases
/// and packages are left out (design §12.3).
enum FolderReader {
    struct Listing {
        var files: [URL] = []
        var folders: [URL] = []
    }

    private static let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .isAliasFileKey, .isPackageKey]

    static func list(_ folder: URL) throws -> Listing {
        try autoreleasepool {
            var listing = Listing()
            for child in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) {
                guard let values = try? child.resourceValues(forKeys: keys), values.isSymbolicLink != true, values.isAliasFile != true else { continue }
                if values.isDirectory == true {
                    if values.isPackage != true { listing.folders.append(child) }
                } else if values.isRegularFile == true {
                    listing.files.append(child)
                }
            }
            return listing
        }
    }

    static func isPermissionError(_ error: any Error) -> Bool {
        let error = error as NSError
        if error.domain == NSCocoaErrorDomain, error.code == NSFileReadNoPermissionError { return true }
        if error.domain == NSPOSIXErrorDomain, error.code == Int(EACCES) || error.code == Int(EPERM) { return true }
        return (error.userInfo[NSUnderlyingErrorKey] as? any Error).map(isPermissionError) ?? false
    }
}

/// Which folders of a source to look at again (design §12.2). Paths are
/// relative to the source's root; "" is the root.
public struct DirtyFolders: Sendable, Equatable {
    /// Everything, after events were lost or the source came back.
    public var isAll = false
    /// Files directly inside these.
    public var folders: Set<String> = []
    /// These and everything below: a folder that was moved or renamed
    /// reports itself, not its files.
    public var trees: Set<String> = []

    public init(isAll: Bool = false, folders: Set<String> = [], trees: Set<String> = []) {
        self.isAll = isAll
        self.folders = folders
        self.trees = trees
    }

    public static let all = DirtyFolders(isAll: true)
    public var isEmpty: Bool { !isAll && folders.isEmpty && trees.isEmpty }

    public mutating func merge(_ other: DirtyFolders) {
        isAll = isAll || other.isAll
        folders.formUnion(other.folders)
        trees.formUnion(other.trees)
        normalize()
    }

    /// A tree holds its folders and the trees below it.
    public mutating func normalize() {
        guard !isAll, !trees.contains("") else { self = .all; return }
        func isCovered(_ path: String, bySelf: Bool) -> Bool {
            var path = path
            if bySelf, trees.contains(path) { return true }
            while let slash = path.lastIndex(of: "/") {
                path = String(path[..<slash])
                if trees.contains(path) { return true }
            }
            return false
        }
        trees = trees.filter { !isCovered($0, bySelf: false) }
        folders = folders.filter { !isCovered($0, bySelf: true) }
    }

    func contains(_ path: String) -> Bool {
        if isAll { return true }
        var parent = (path as NSString).deletingLastPathComponent
        if folders.contains(parent) || trees.contains(path) { return true }
        while !parent.isEmpty {
            if trees.contains(parent) { return true }
            parent = (parent as NSString).deletingLastPathComponent
        }
        return false
    }
}

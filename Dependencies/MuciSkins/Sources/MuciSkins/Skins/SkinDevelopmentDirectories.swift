import Foundation
import MuciFoundation

/// Bookmarked author directories are linked, never copied into or deleted with installations.
@MainActor
public final class SkinDevelopmentDirectories {
    private unowned let catalog: SkinCatalog
    private let defaults: UserDefaults
    private let key = "skin.developmentDirectories.v2"
    private var tasks: [String: Task<Void, Never>] = [:]
    private var scopes: [String: URL] = [:]

    init(catalog: SkinCatalog, defaults: UserDefaults = .standard) { self.catalog = catalog; self.defaults = defaults }

    func restore() {
        for data in defaults.array(forKey: key) as? [Data] ?? [] {
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope], bookmarkDataIsStale: &stale) else { continue }
            do { try attach(url) } catch { Log.warning("Skin development directory failed: \(error.localizedDescription)", category: .ui) }
        }
    }

    /// Links the chosen package, or every package directly inside a chosen folder of packages.
    @discardableResult
    public func attachChosen(_ directory: URL) throws -> [String] {
        let manager = FileManager.default
        func isPackage(_ url: URL) -> Bool { manager.fileExists(atPath: url.appendingPathComponent("manifest.json").path) }
        if isPackage(directory) { return [try attach(directory)] }
        // The parent's scope stays open while its packages are linked; they live inside it.
        let scoped = directory.startAccessingSecurityScopedResource()
        let packages = ((try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
            .filter(isPackage).sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !packages.isEmpty else {
            if scoped { directory.stopAccessingSecurityScopedResource() }
            throw SkinPackageError.folder("所选文件夹里没有 manifest.json")
        }
        var ids: [String] = [], failures: [String] = []
        for package in packages {
            do { ids.append(try attach(package)) } catch { failures.append("\(package.lastPathComponent)：\(error.localizedDescription)") }
        }
        if ids.isEmpty, scoped { directory.stopAccessingSecurityScopedResource() }
        if !failures.isEmpty { throw SkinPackageError.folder(failures.joined(separator: "\n")) }
        return ids
    }

    @discardableResult
    func attach(_ directory: URL) throws -> String {
        let scoped = directory.startAccessingSecurityScopedResource()
        do {
            let package = try catalog.packages.validateDirectory(directory)
            if let existing = catalog.registeredSkin(for: package.id) {
                // A linked folder stands in front of a shipped or imported package with the same ID while it stays linked.
                let origin = (existing as? PackagedSkin)?.origin
                let isSameLink: Bool = { if case .development(let current)? = origin { return current == directory }; return false }()
                guard isSameLink || (origin?.precedence ?? 2) < 2 else {
                    throw SkinPackageError.invalidManifest("已有相同 ID 的皮肤")
                }
            }
            let bookmark = try directory.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
            // A fresh bookmark replaces every older one for the same folder, including one saved
            // under the folder's earlier name, so restoring at launch never adds a second link.
            var bookmarks = (defaults.array(forKey: key) as? [Data] ?? []).filter { Self.path(of: $0) != Self.path(of: directory) }
            bookmarks.append(bookmark)
            defaults.set(bookmarks, forKey: key)
            tasks[package.id]?.cancel()
            if let old = scopes.removeValue(forKey: package.id) { old.stopAccessingSecurityScopedResource() }
            if scoped { scopes[package.id] = directory }
            catalog.install(package)
            watch(directory, id: package.id)
            return package.id
        } catch {
            if scoped { directory.stopAccessingSecurityScopedResource() }
            throw error
        }
    }

    func detach(_ id: String) {
        tasks.removeValue(forKey: id)?.cancel()
        if let url = scopes.removeValue(forKey: id) { url.stopAccessingSecurityScopedResource() }
        let retained = (defaults.array(forKey: key) as? [Data] ?? []).filter { data in
            guard let package = catalog.registeredSkin(for: id) as? PackagedSkin,
                  case .development(let directory) = package.origin else { return true }
            return Self.path(of: data) != Self.path(of: directory)
        }
        defaults.set(retained, forKey: key)
    }

    /// The folder a saved bookmark points to now, following renames and moves; nil when it no longer resolves.
    private static func path(of bookmark: Data) -> String? {
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting], bookmarkDataIsStale: &stale) else { return nil }
        return path(of: url)
    }

    private static func path(of directory: URL) -> String {
        directory.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private func watch(_ directory: URL, id: String) {
        let limit = SkinArchiveInspection.maximumFiles
        tasks[id] = Task { @MainActor [weak self] in
            var previous = await Self.scan(directory, limit: limit)
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                let next = await Self.scan(directory, limit: limit)
                guard !Task.isCancelled else { return }
                guard next != previous else { continue }
                previous = next
                do { try self?.catalog.packages.reloadPackage(id) }
                catch { Log.warning("Skin reload kept the previous program: \(error.localizedDescription)", category: .ui) }
            }
        }
    }

    /// Walking the package tree reads metadata for every file; it runs off the main
    /// actor so an idle App keeps its frames while a folder is linked.
    private nonisolated static func scan(_ directory: URL, limit: Int) async -> String {
        await Task.detached(priority: .utility) { fingerprint(directory, limit: limit) }.value
    }

    private nonisolated static func fingerprint(_ directory: URL, limit: Int) -> String {
        guard let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey], options: [.skipsHiddenFiles]) else { return "" }
        var values: [String] = []
        for case let url as URL in files {
            if values.count > limit { break }
            if let resource = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]) {
                values.append("\(url.path):\(resource.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0):\(resource.fileSize ?? 0)")
            }
        }
        return values.sorted().joined(separator: "|")
    }
}

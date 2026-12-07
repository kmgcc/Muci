import Darwin
import Foundation

/// design §14.1 compatibility (D4), §14.2 pre-checks, §14.3 space (D5) and
/// §16.5 location safety, all before anything is written. Reads the old
/// library only: no file in it is created, changed or locked here.
public struct MigrationAssessment: Codable, Sendable, Equatable {
    public enum Compatibility: Codable, Sendable, Equatable {
        case compatible
        /// No `library.json`: the pre-2.3 single-library format. Open it in
        /// v2.5.1 once, then come back.
        case needsIntermediateUpgrade
        /// A file is newer than this build understands (path, version, limit).
        case newerFormat(file: String, version: Int, supported: Int)
        /// `mode: appleMusic` (D3) or another kind that is not migrated.
        case unsupportedType(String)
        case unreadable(String)
    }

    public struct Issue: Codable, Sendable, Equatable {
        public var code: String
        public var detail: String
        public init(_ code: String, _ detail: String) { self.code = code; self.detail = detail }
    }

    public struct Space: Codable, Sendable, Equatable {
        /// Same volume as the old library and the volume clones files.
        public var clones: Bool
        public var fileSystem: String
        public var managedAudioBytes: Int64
        public var motionBytes: Int64
        public var artworkBytes: Int64
        public var databaseBytes: Int64
        public var stagingBytes: Int64
        public var requiredBytes: Int64
        public var availableBytes: Int64
    }

    public var compatibility: Compatibility = .compatible
    public var libraryID: String?
    public var displayName: String?
    public var mode: String?
    public var trackCount = 0
    /// Each stops the migration from starting.
    public var blockers: [Issue] = []
    /// Reported, never blocking (offline sources, exFAT, leftover v1 transactions).
    public var warnings: [Issue] = []
    public var space: Space?

    public var canStart: Bool { compatibility == .compatible && blockers.isEmpty }

    /// Highest formats tested (v2.3.4–v2.5.1); D4.
    static let trackSidecarLimit = 10
    static let sourceDescriptorLimit = 3
    static let scanManifestLimit = 2
    /// Spread-out sample of track sidecars read for format and damage.
    static let sidecarSample = 200

    /// `targetParent` is where `<name>.muci-migrating` and the final folder go.
    public static func assess(legacyRoot: URL, targetParent: URL) -> MigrationAssessment {
        var result = MigrationAssessment()
        let fm = FileManager.default
        let legacy = legacyRoot.standardizedFileURL

        // §14.2 read access.
        guard fm.isReadableFile(atPath: legacy.path) else {
            result.compatibility = .unreadable(legacy.path)
            return result
        }
        // §14.1 library.json.
        let manifestURL = legacy.appendingPathComponent("library.json")
        guard fm.fileExists(atPath: manifestURL.path) else {
            result.compatibility = .needsIntermediateUpgrade
            return result
        }
        guard let library = try? LJ.load(manifestURL) else {
            result.compatibility = .unreadable("library.json")
            return result
        }
        let schema = library["schemaVersion"].int ?? 0
        if schema > 1 {
            result.compatibility = .newerFormat(file: "library.json", version: schema, supported: 1)
            return result
        }
        guard schema == 1 else { result.compatibility = .unreadable("library.json schemaVersion"); return result }
        result.libraryID = library["libraryID"].string
        result.displayName = library["displayName"].string
        result.mode = library["mode"].string
        switch result.mode {
        case "referenced", "managed": break
        case let other:
            result.compatibility = .unsupportedType(other ?? "unknown")
            return result
        }
        if result.libraryID == nil { result.compatibility = .unreadable("library.json libraryID"); return result }

        // §14.1 sidecar formats (sampled) and §14.2 obvious damage.
        let trackDirs = ((try? fm.contentsOfDirectory(atPath: legacy.appendingPathComponent("Tracks").path)) ?? [])
            .filter { !$0.hasPrefix(".") }.sorted()
        result.trackCount = trackDirs.count
        let step = max(1, trackDirs.count / sidecarSample)
        var sampled = 0, broken = 0
        for name in stride(from: 0, to: trackDirs.count, by: step).map({ trackDirs[$0] }) {
            sampled += 1
            let url = legacy.appendingPathComponent("Tracks/\(name)/meta.json")
            guard let meta = try? LJ.load(url) else { broken += 1; continue }
            if let version = meta["schemaVersion"].int, version > trackSidecarLimit {
                result.compatibility = .newerFormat(file: "Tracks/\(name)/meta.json", version: version, supported: trackSidecarLimit)
                return result
            }
        }
        if sampled > 0, broken * 5 > sampled {
            result.blockers.append(Issue("legacy.damaged", "\(broken) of \(sampled) sampled track files cannot be read"))
        } else if broken > 0 {
            result.warnings.append(Issue("legacy.unreadableTracks", "\(broken) of \(sampled) sampled track files cannot be read; they are listed in the report"))
        }
        for name in (try? fm.contentsOfDirectory(atPath: legacy.appendingPathComponent("Sources").path)) ?? [] {
            let url = legacy.appendingPathComponent("Sources/\(name)/source.json")
            guard let source = try? LJ.load(url) else { continue }
            if let version = source["schemaVersion"].int, version > sourceDescriptorLimit {
                result.compatibility = .newerFormat(file: "Sources/\(name)/source.json", version: version, supported: sourceDescriptorLimit)
                return result
            }
            // §14.2 availability: offline sources migrate as offline (§14.4).
            if let path = source["lastKnownPath"].string, !fm.fileExists(atPath: path) {
                result.warnings.append(Issue("source.offline", path))
            }
        }
        // Scan manifests are supporting evidence only (D4): a newer one is
        // reported, since the migration never reads it.
        for folder in ["Cache/LibraryScan", "Cache/SourceScan"] {
            for name in (try? fm.contentsOfDirectory(atPath: legacy.appendingPathComponent(folder).path)) ?? [] where name.hasSuffix(".json") {
                if let version = (try? LJ.load(legacy.appendingPathComponent("\(folder)/\(name)")))?["schemaVersion"].int,
                   version > scanManifestLimit {
                    result.warnings.append(Issue("scanManifest.newer", "\(folder)/\(name) v\(version)"))
                }
            }
        }

        // §14.2 another process: v1's writer lock held means an old App has it open.
        switch Self.legacyLockState(legacy) {
        case .held: result.blockers.append(Issue("legacy.inUse", "Quit the older Muci that has this library open"))
        case .free, .absent: break
        }
        // §14.2 leftover v1 transactions: reported, never replayed.
        let pending = ((try? fm.contentsOfDirectory(atPath: legacy.appendingPathComponent("Transactions/Pending").path)) ?? [])
            .filter { !$0.hasPrefix(".") }
        if !pending.isEmpty {
            result.warnings.append(Issue("legacy.pendingTransactions", "\(pending.count) unfinished operations from the old App are not replayed"))
        }

        // §16.5 location safety of the target.
        result.blockers += locationBlockers(targetParent)
        if !fm.isWritableFile(atPath: targetParent.path) {
            result.blockers.append(Issue("target.notWritable", targetParent.path))
        }

        // §14.3 space.
        let space = estimateSpace(legacy: legacy, targetParent: targetParent, managed: result.mode == "managed")
        if !["apfs", "hfs"].contains(space.fileSystem) {
            result.warnings.append(Issue("target.limitedFileSystem", "\(space.fileSystem): no clones; files are copied and checked"))
        }
        if space.availableBytes < space.requiredBytes {
            result.blockers.append(Issue("space.insufficient", "needs \(space.requiredBytes) bytes, \(space.availableBytes) available"))
        }
        result.space = space
        return result
    }

    enum LockState { case absent, free, held }

    /// Probes v1's `Settings/.writer.lock` without keeping it.
    static func legacyLockState(_ legacy: URL) -> LockState {
        do {
            guard let lease = try LibraryLease.holdLegacy(libraryRoot: legacy) else { return .absent }
            lease.release()
            return .free
        } catch LibraryLeaseError.inUse {
            return .held
        } catch {
            return .free
        }
    }

    /// §16.5: network volumes and synced folders cannot hold a library.
    static func locationBlockers(_ target: URL) -> [Issue] {
        var issues: [Issue] = []
        let path = (realpath(target.path, nil).map { defer { free($0) }; return String(cString: $0) }) ?? target.path
        if let local = try? target.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal, !local {
            issues.append(Issue("target.network", path))
        }
        let home = (realpath(NSHomeDirectory(), nil).map { defer { free($0) }; return String(cString: $0) }) ?? NSHomeDirectory()
        for synced in ["Library/Mobile Documents", "Library/CloudStorage"] where path.hasPrefix("\(home)/\(synced)") {
            issues.append(Issue("target.cloudSync", path))
        }
        return issues
    }

    static let audioExtensions: Set<String> = ["mp3", "m4a", "aac", "alac", "flac", "wav", "aif", "aiff", "ape", "wv", "wvc", "ogg", "opus",
                                               "dsf", "dff", "iso", "tta", "tak", "mka", "caf", "wma"]
    static let videoExtensions: Set<String> = ["mp4", "mov", "m4v", "webm"]
    static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "webp", "gif", "tif", "tiff", "bmp"]
    /// Rebuildable or not migrated (D10).
    static let skippedPrefixes = ["Cache/", "Index/", "Enrichment/Assets/", "Transactions/", "Recovery/"]

    static func estimateSpace(legacy: URL, targetParent: URL, managed: Bool) -> Space {
        var audio: Int64 = 0, motion: Int64 = 0, artwork: Int64 = 0, text: Int64 = 0, history: Int64 = 0, largest: Int64 = 0
        var images = 0
        // Each copied file takes whole allocation units on the target: on
        // exFAT (128 KB clusters) 500 small files took twice their bytes.
        let probe = allocationUnit(targetParent)
        let unit = max(probe.unit, 512)
        func allocated(_ size: Int64) -> Int64 { (size + unit - 1) / unit * unit }
        var placedFiles: [Int64] = [0, 0, 0]  // audio, motion, artwork
        for entry in LegacyMigrator.statTree(legacy) {
            if skippedPrefixes.contains(where: { entry.path.hasPrefix($0) }) { continue }
            let ext = (entry.path as NSString).pathExtension.lowercased()
            if entry.path.hasPrefix("PlaybackHistory/") { history += entry.size; continue }
            if audioExtensions.contains(ext) || entry.path.hasPrefix("MediaAssets/") {
                // Referenced libraries keep audio outside; anything here is not moved.
                guard managed else { continue }
                audio += allocated(entry.size); placedFiles[0] += 1
            } else if videoExtensions.contains(ext) {
                motion += allocated(entry.size); placedFiles[1] += 1
            } else if imageExtensions.contains(ext) {
                artwork += allocated(entry.size); placedFiles[2] += 1
                images += 1
            } else {
                text += entry.size
            }
            largest = max(largest, entry.size)
        }
        let clones = sameVolume(legacy, targetParent) && supportsCloning(targetParent)
        // Metadata, lyrics and history move into SQLite; 256 px thumbnails
        // average about 25 KB (prototype report §5).
        let database = text + history + Int64(images) * 25_000
        var files = clones ? 0 : audio + motion + artwork
        if probe.appleDouble {
            // One `._` unit per placed file and per bucket folder (≤ 256 per area).
            let entries = placedFiles.reduce(0) { $0 + $1 + min($1, 256) }
            files += entries * unit
        }
        let staging = largest + (database + files) / 20
        return Space(clones: clones, fileSystem: fileSystemName(targetParent),
                     managedAudioBytes: audio, motionBytes: motion, artworkBytes: artwork,
                     databaseBytes: database, stagingBytes: staging,
                     requiredBytes: files + database + staging,
                     availableBytes: HashFileArea.availableBytes(targetParent))
    }

    /// What one small file really takes on the target. statfs's block size
    /// is not the exFAT cluster (32 KB reported, 128 KB used), so a 1-byte
    /// probe file in the target folder is measured and removed.
    static func allocationUnit(_ url: URL) -> (unit: Int64, appleDouble: Bool) {
        let name = ".muci-probe-\(UUID().uuidString)"
        let probe = url.appendingPathComponent(name)
        let sidecar = url.appendingPathComponent("._\(name)")
        defer { unlink(probe.path); unlink(sidecar.path) }
        var fs = statfs()
        let reported = statfs(url.path, &fs) == 0 ? Int64(fs.f_bsize) : 4096
        guard FileManager.default.createFile(atPath: probe.path, contents: Data([0])) else { return (reported, false) }
        // macOS tags every new file with com.apple.provenance; a volume
        // without native extended attributes (exFAT, FAT) stores it in a
        // `._` AppleDouble file of its own.
        let appleDouble = FileManager.default.fileExists(atPath: sidecar.path)
        var info = stat()
        guard stat(probe.path, &info) == 0, info.st_blocks > 0 else { return (reported, appleDouble) }
        return (max(reported, Int64(info.st_blocks) * 512), appleDouble)
    }

    static func sameVolume(_ a: URL, _ b: URL) -> Bool {
        var sa = stat(), sb = stat()
        guard stat(a.path, &sa) == 0, stat(b.path, &sb) == 0 else { return false }
        return sa.st_dev == sb.st_dev
    }

    static func supportsCloning(_ url: URL) -> Bool {
        ((try? url.resourceValues(forKeys: [.volumeSupportsFileCloningKey]))?.volumeSupportsFileCloning) ?? false
    }

    static func fileSystemName(_ url: URL) -> String {
        var fs = statfs()
        guard statfs(url.path, &fs) == 0 else { return "unknown" }
        return withUnsafeBytes(of: fs.f_fstypename) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}

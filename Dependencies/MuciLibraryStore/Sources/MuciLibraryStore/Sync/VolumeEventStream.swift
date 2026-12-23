import CoreServices
import Foundation

/// One file system event of a volume, already asked the only question the
/// sync has: what to look at again.
public struct VolumeEvent: Sendable, Equatable {
    /// Absolute, in the spelling `DeviceVolume.path(of:)` gives.
    public var path: String
    public var isFolder: Bool
    /// The folder itself appeared, left or changed its name or rights.
    public var concernsTree: Bool
    /// Events below `path` were lost or merged.
    public var lostEvents: Bool
    /// The watched folder itself was moved or replaced.
    public var rootChanged: Bool
}

/// A mounted volume as FSEvents names it.
public struct DeviceVolume: Sendable, Hashable {
    public var device: dev_t
    public var mountPoint: String
    /// Changes when the volume's event history starts over; `nil`: the
    /// volume keeps none (network shares, hidden mounts).
    public var historyUUID: String?

    /// The volume a file or folder lies on.
    public init?(containing url: URL) {
        var info = stat(), fs = statfs()
        guard stat(url.path, &info) == 0, statfs(url.path, &fs) == 0 else { return nil }
        device = info.st_dev
        mountPoint = Self.mountPoint(of: fs)
        historyUUID = FSEventsCopyUUIDForDevice(info.st_dev).map { CFUUIDCreateString(nil, $0) as String }
    }

    /// The file's path from its volume's mount point, without links and
    /// firmlinks (`/Users` lies on the data volume).
    public static func path(of url: URL) -> String? {
        let descriptor = open(url.path, O_EVTONLY)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        var fs = statfs()
        guard fcntl(descriptor, F_GETPATH_NOFIRMLINK, &buffer) == 0, fstatfs(descriptor, &fs) == 0 else { return nil }
        let path = buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        // Other disks are mounted below a firmlink themselves: their paths
        // come back with the data volume in front.
        let dataVolume = "/System/Volumes/Data", mount = mountPoint(of: fs)
        return mount != dataVolume && path.hasPrefix(dataVolume + mount) ? String(path.dropFirst(dataVolume.count)) : path
    }

    private static func mountPoint(of fs: statfs) -> String {
        withUnsafeBytes(of: fs.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    func relative(_ path: String) -> String {
        let root = mountPoint == "/" ? "/" : mountPoint + "/"
        return path.hasPrefix(root) ? String(path.dropFirst(root.count)) : ""
    }

    func absolute(_ path: String) -> String {
        let path = path.hasPrefix("/") ? String(path.dropFirst()) : path
        return mountPoint == "/" ? "/" + path : path.isEmpty ? mountPoint : mountPoint + "/" + path
    }
}

/// FSEvents of one volume below some folders (design §12.1), from a saved
/// event ID on. The app's own writes are left out; its commands update the
/// database themselves. Each folder has a system stream of its own: macOS 27.3
/// refuses a stream of one device that names several folders.
public final class VolumeEventStream: @unchecked Sendable {
    public struct Batch: Sendable {
        public var events: [VolumeEvent]
        /// The newest event ID so far; 0 while a folder still replays its
        /// history, as older events may follow.
        public var lastEventID: UInt64
        /// Everything that happened before the stream started has arrived.
        public var historyDone: Bool
    }

    public let volume: DeviceVolume
    private let queue = DispatchQueue(label: "muci.library.fsevents", qos: .utility)
    private let handler: @Sendable (Batch) -> Void
    // On `queue`.
    private var streams: [FSEventStreamRef] = []
    private var replaying: Int
    private var reached: UInt64 = 0

    /// `nil` when the system refuses one of the folders. `folders` are
    /// absolute, as `DeviceVolume.path(of:)` gives them.
    public init?(volume: DeviceVolume, folders: [String], since: UInt64?, latency: TimeInterval = 1, handler: @escaping @Sendable (Batch) -> Void) {
        self.volume = volume
        self.handler = handler
        replaying = since == nil ? 0 : folders.count
        guard volume.historyUUID != nil, !folders.isEmpty else { return nil }
        // The streams keep this object alive until `stop`.
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: { pointer in
            guard let pointer else { return nil }
            return UnsafeRawPointer(Unmanaged<VolumeEventStream>.fromOpaque(pointer).retain().toOpaque())
        }, release: { pointer in
            guard let pointer else { return }
            Unmanaged<VolumeEventStream>.fromOpaque(pointer).release()
        }, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, ids in
            guard let info else { return }
            Unmanaged<VolumeEventStream>.fromOpaque(info).takeUnretainedValue()
                .receive(unsafeBitCast(paths, to: NSArray.self) as? [String] ?? [], flags: UnsafeBufferPointer(start: flags, count: count),
                         ids: UnsafeBufferPointer(start: ids, count: count))
        }
        let options = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagIgnoreSelf | kFSEventStreamCreateFlagUseCFTypes
        let isComplete = queue.sync {
            for folder in folders {
                guard let stream = FSEventStreamCreateRelativeToDevice(
                    nil, callback, &context, volume.device, [volume.relative(folder)] as CFArray,
                    since ?? FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency, UInt32(options)) else { return false }
                FSEventStreamSetDispatchQueue(stream, queue)
                guard FSEventStreamStart(stream) else {
                    FSEventStreamInvalidate(stream)
                    FSEventStreamRelease(stream)
                    return false
                }
                streams.append(stream)
            }
            return true
        }
        guard isComplete else { stop(); return nil }
    }

    /// No batch arrives after this returns. Not from the handler.
    public func stop() {
        queue.sync {
            for stream in streams {
                FSEventStreamStop(stream)
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
            }
            streams = []
        }
    }

    private func receive(_ paths: [String], flags: UnsafeBufferPointer<FSEventStreamEventFlags>, ids: UnsafeBufferPointer<FSEventStreamEventId>) {
        func has(_ flag: FSEventStreamEventFlags, _ mask: Int) -> Bool { flag & FSEventStreamEventFlags(mask) != 0 }
        var batch = Batch(events: [], lastEventID: 0, historyDone: false)
        for index in 0..<min(paths.count, flags.count) {
            let flag = flags[index]
            if has(flag, kFSEventStreamEventFlagHistoryDone) {
                if replaying > 0 {
                    replaying -= 1
                    batch.historyDone = replaying == 0
                }
                continue
            }
            if ids[index] != FSEventStreamEventId(kFSEventStreamEventIdSinceNow) { reached = max(reached, ids[index]) }
            let isFolder = has(flag, kFSEventStreamEventFlagItemIsDir)
            let tree = kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed
                | kFSEventStreamEventFlagItemInodeMetaMod | kFSEventStreamEventFlagItemChangeOwner
            batch.events.append(VolumeEvent(
                path: volume.absolute(paths[index]), isFolder: isFolder, concernsTree: isFolder && has(flag, tree),
                lostEvents: has(flag, kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
                    | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagEventIdsWrapped),
                rootChanged: has(flag, kFSEventStreamEventFlagRootChanged)))
        }
        if replaying == 0 { batch.lastEventID = reached }
        handler(batch)
    }
}

extension DirtyFolders {
    /// Takes in an event if it lies at, below or above `root` (both as
    /// `DeviceVolume.path(of:)` spells them). Returns whether it did.
    @discardableResult
    public mutating func note(_ event: VolumeEvent, root: String) -> Bool {
        if event.path == root || root.hasPrefix(event.path + "/") || event.path == "/" {
            // The folder itself, or lost events above it. Its own times
            // change with every file in it, which report themselves.
            guard event.lostEvents || event.rootChanged || event.concernsTree else { return false }
            isAll = true
            return true
        }
        guard event.path.hasPrefix(root + "/") else { return false }
        let path = String(event.path.dropFirst(root.count + 1))
        // `.DS_Store`, `._song.flac` and temporary files of other programs.
        guard !path.split(separator: "/").contains(where: { $0.hasPrefix(".") }) else { return false }
        if event.lostEvents || event.concernsTree {
            trees.insert(path)
        } else if !event.isFolder {
            folders.insert((path as NSString).deletingLastPathComponent)
        } else {
            return false
        }
        return true
    }
}

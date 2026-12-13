import Foundation
import GRDB

/// v1 `AudioMediaSelection`: one CUE or SACD segment of a physical file.
struct LegacySegment {
    var groupID: String
    var trackNumber: Int
    var start: Int64
    var length: Int64
    var timeScale: Int64
    var area: Int?
    var descriptorPath: String?
    var descriptorFingerprint: (identity: LegacyFileIdentity, size: Int64?, mtimeNs: Int64?)

    init?(_ json: LJ) {
        guard let group = json["groupID"].string, let number = json["trackNumber"].int,
              let start = json["start"].int, let length = json["length"].int, let scale = json["timeScale"].int,
              scale > 0, length > 0 else { return nil }
        groupID = group.uppercased()
        trackNumber = number
        self.start = Int64(start)
        self.length = Int64(length)
        timeScale = Int64(scale)
        area = json["area"].int
        descriptorPath = json["descriptorPath"].string
        let fingerprint = json["descriptorFingerprint"]
        descriptorFingerprint = (LegacyFileIdentity(fingerprint["identity"]), fingerprint["fileSize"].int.map(Int64.init),
                                 fingerprint["modifiedAt"].double.map { Int64($0 * 1_000_000_000) })
    }

    /// design §6 `audio_analysis.segment_key`.
    var key: String { "\(start)+\(length)@\(timeScale)" }
}

/// Managed audio (design §2.1, §14.4 stage 7) and shared-program state.
extension LegacyMigrator {
    static func relative(_ path: String, under root: String) -> String? {
        if path == root { return "" }
        return path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : nil
    }

    /// v1 `Track.mediaSelection`: the referenced locator's properties first.
    static func selection(_ meta: LJ) -> LJ {
        let primary = meta["mediaLocator"]["referenced"]["primaryAudioProperties"]["mediaSelection"]
        return meta["mediaLocator"]["kind"].string == "referenced" && primary.exists ? primary : meta["audioProperties"]["mediaSelection"]
    }

    /// The physical file a v1 track plays, as text.
    private static func fileKey(_ meta: LJ) -> String {
        let locator = meta["mediaLocator"]
        if locator["kind"].string == "managed" { return locator["managed"]["libraryRelativePath"].string ?? "" }
        let identity = LegacyFileIdentity(locator["referenced"]["fingerprint"]["identity"])
        return ImportOrigins.key(identity.volumeUUID, identity.fileID) ?? locator["referenced"]["lastKnownPath"].string ?? ""
    }

    func noteProgramFile(_ meta: LJ) {
        guard let segment = LegacySegment(Self.selection(meta)) else { return }
        let key = LegacyGroupingTrack.own(Self.fileKey(meta)), group = LegacyGroupingTrack.own(segment.groupID)
        programFiles[group, default: [:]][key] = min(programFiles[group]?[key] ?? .max, segment.trackNumber)
    }

    /// The asset of a CUE or SACD segment. v1's group is the program, and
    /// its ID hashes the first file: a CUE sheet over several files puts
    /// them all in one group. Each file is an asset of its own here; the
    /// one with the first segment takes the group's ID.
    func programAsset(_ segment: LegacySegment, meta: LJ) -> String {
        _ = legacyAlbumGroups()
        let files = programFiles[segment.groupID] ?? [:], key = Self.fileKey(meta)
        guard files.count > 1, files.min(by: { ($0.value, $0.key) < ($1.value, $1.key) })?.key != key else { return segment.groupID }
        return Self.programAsset(group: segment.groupID, file: key)
    }

    static func programAsset(group: String, file: String) -> String { derivedID("v1-program-file:\(group):\(file)") }

    /// Every asset a v1 group became.
    private func programAssets(_ group: String, in assets: Set<String>) -> [String] {
        _ = legacyAlbumGroups()
        let files = (programFiles[group] ?? [:]).keys.map { Self.programAsset(group: group, file: $0) }
        return ([group] + files.sorted()).filter(assets.contains)
    }

    /// Places the managed file of one asset into `Media/` (clone, or copy
    /// checked by hash) and writes the asset, its location and companions.
    /// Returns the availability. Space and copy errors stop the migration:
    /// the batch is not committed and a rerun reuses what was placed.
    func managedMediaOps(_ ops: inout Ops, id: String, assetID: String, locator: LJ, segment: LegacySegment?, audio: LJ) throws -> String {
        let fm = FileManager.default
        let relative = locator["managed"]["libraryRelativePath"].string ?? ""
        let source = legacy.appendingPathComponent(relative)
        let ext = (relative as NSString).pathExtension
        let managedPath = ManagedMediaArea.relativePath(assetID: assetID, ext: ext)
        var placed: ManagedMediaArea.Placed?
        if !relative.isEmpty, !relative.hasPrefix("/"), !relative.contains(".."), fm.fileExists(atPath: source.path) {
            placed = try store.media.place(from: source, at: managedPath)
            switch placed?.cloned {
            case true?: report.files.mediaCloned += 1
            case false?: report.files.mediaCopied += 1; report.files.mediaCopiedBytes += placed?.bytes ?? 0
            case nil: report.files.mediaAlreadyPlaced += 1
            }
        } else {
            report.anomaly("managed.fileMissing", "\(id): \(relative)")
        }
        let availability = placed == nil ? "missing" : "available"
        ops.add("""
            INSERT INTO media_asset (id, kind, original_file_name, format, codec, bitrate, sample_rate, bit_depth, channels,
                                     decoded_sample_rate, is_lossless, byte_size, content_digest)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, [assetID, segment == nil ? "file" : "program", URL(fileURLWithPath: relative).lastPathComponent,
                  audio["format"].string, audio["codec"].string, audio["bitrateKbps"].int, audio["sampleRateHz"].double,
                  audio["bitDepth"].int, audio["channelCount"].int, audio["decodedSampleRateHz"].double, audio["isLossless"].bool,
                  placed?.bytes ?? 0, placed?.digest])
        ops.add("""
            INSERT INTO media_location (id, media_asset_id, kind, managed_path, is_primary, availability, availability_checked_at,
                                        volume_uuid, file_id, size, mtime_ns, content_digest)
            VALUES (?, ?, 'managed', ?, 1, ?, ?, ?, ?, ?, ?, ?)
            """, [derivedID("v1-location:\(assetID)"), assetID, managedPath, availability, Int64(Date().timeIntervalSince1970 * 1000),
                  placed?.volumeUUID, placed?.fileID, placed?.bytes ?? 0, placed?.mtimeNs ?? 0, placed?.digest])

        // Companions sit beside the audio in v1: the WavPack correction file
        // and, for a program, its CUE sheet (copied in by the managed import).
        let folder = (relative as NSString).deletingLastPathComponent
        var companions: [(role: String, legacy: String)] = []
        if ext.lowercased() == "wv" {
            companions.append(("wvc", (relative as NSString).deletingPathExtension + ".wvc"))
        }
        if let descriptor = segment?.descriptorPath, !descriptor.isEmpty {
            let name = URL(fileURLWithPath: descriptor).lastPathComponent
            if name != URL(fileURLWithPath: relative).lastPathComponent { companions.append(("cue", folder.isEmpty ? name : "\(folder)/\(name)")) }
        }
        for companion in companions {
            let file = legacy.appendingPathComponent(companion.legacy)
            guard fm.fileExists(atPath: file.path) else {
                if companion.role == "cue" { report.anomaly("managed.companionMissing", "\(id): \(companion.legacy)") }
                continue
            }
            let path = ManagedMediaArea.relativePath(assetID: assetID, role: companion.role, ext: (companion.legacy as NSString).pathExtension)
            let stored = try store.media.place(from: file, at: path)
            ops.add("""
                INSERT OR IGNORE INTO media_companion (media_asset_id, role, managed_path, volume_uuid, file_id, size, mtime_ns)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """, [assetID, companion.role, path, stored.volumeUUID, stored.fileID, stored.bytes, stored.mtimeNs])
            count("companions.\(companion.role)")
        }
        return availability
    }

    /// v1 `Sources/logical-track-removals.json` (removed segments stay
    /// removed when the program is expanded again) and
    /// `Sources/audio-program-options.json` (chosen SACD area / CUE sheet).
    func migrateSegmentState() throws {
        let assets = Set(try store.pool.read { db in try String.fetchAll(db, sql: "SELECT id FROM media_asset WHERE kind = 'program'") })
        var ops = Ops()
        ops.add("DELETE FROM track_segment_state", [])
        if let removals = load(url("Sources/logical-track-removals.json"), kind: "segmentRemovals") {
            for key in removals.strings {
                // logicalKey = "<groupID>:<area or -1>:<trackNumber>"
                let parts = key.split(separator: ":")
                guard parts.count == 3, let number = Int(parts[2]) else { report.anomaly("segment.badRemovalKey", key); continue }
                // v1 does not say which file of a group the segment was in;
                // numbers run through the whole sheet, so each may keep it.
                let targets = programAssets(String(parts[0]).uppercased(), in: assets)
                guard !targets.isEmpty else { dropped("segment.removal.programGone"); continue }
                for asset in targets {
                    ops.add("INSERT OR IGNORE INTO track_segment_state (media_asset_id, segment_index, state) VALUES (?, ?, 'removed')", [asset, number])
                }
                count("segments.removed")
            }
        }
        if let options = load(url("Sources/audio-program-options.json"), kind: "programOptions") {
            // Oldest format: a bare { groupID: area } map.
            let areas = options["areas"].exists ? options["areas"] : (options["cues"].exists ? LJ([String: Any]()) : options)
            let cues = options["cues"]
            for group in Set(areas.keys + cues.keys) {
                let targets = programAssets(group.uppercased(), in: assets)
                guard !targets.isEmpty else { dropped("segment.preference.programGone"); continue }
                var preference: [String: Any] = [:]
                if let area = areas[group].int { preference["area"] = area }
                if let cue = cues[group].string { preference["cue"] = cue }
                let text = String(decoding: try JSONSerialization.data(withJSONObject: preference, options: [.sortedKeys]), as: UTF8.self)
                for asset in targets { ops.add("UPDATE media_asset SET segment_preferences = ? WHERE id = ?", [text, asset]) }
                count("segments.preferences")
            }
        }
        try store.pool.write { db in try ops.apply(db) }
    }
}

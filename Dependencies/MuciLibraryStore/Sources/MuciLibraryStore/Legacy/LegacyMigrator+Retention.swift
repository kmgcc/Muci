import Foundation
import GRDB

/// D8 (global store), D10 (keep by reference and value) and D11 (analysis
/// and alignment keyed by input identity).
extension LegacyMigrator {
    func dropped(_ category: String, _ count: Int = 1) {
        guard count > 0 else { return }
        report.dropped[category, default: 0] += count
    }

    func unmigratedUserFile(_ path: String) {
        report.unmigratedUserFiles.append(path)
    }

    // MARK: Global store (D8)

    /// Newer choice wins when several old libraries hold one for the same key.
    private static func upsert(_ table: String, keys: [String], columns: [String]) -> String {
        let all = keys + columns + Provenance.columns.components(separatedBy: ", ")
        let updates = (columns + Provenance.columns.components(separatedBy: ", ")).map { "\($0) = excluded.\($0)" }.joined(separator: ", ")
        return """
            INSERT INTO \(table) (\(all.joined(separator: ", "))) VALUES (\(Array(repeating: "?", count: all.count).joined(separator: ", ")))
            ON CONFLICT(\(keys.joined(separator: ", "))) DO UPDATE SET \(updates)
            WHERE coalesce(excluded.recorded_at, 0) >= coalesce(\(table).recorded_at, 0)
            """
    }

    private func globalItem(_ ops: inout Ops, key: String, title: String?, artist: String?, album: String?, durationMs: Int64?, seenAt: Int64?) {
        ops.add("""
            INSERT INTO external_item (key, title, artist, album, duration_ms, last_seen_at) VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(key) DO UPDATE SET
              title = coalesce(excluded.title, title), artist = coalesce(excluded.artist, artist),
              album = coalesce(excluded.album, album), duration_ms = coalesce(excluded.duration_ms, duration_ms),
              last_seen_at = max(coalesce(excluded.last_seen_at, 0), coalesce(last_seen_at, 0))
            """, [key, title, artist, album, durationMs, seenAt])
    }

    private func globalLyrics(_ ops: inout Ops, key: String, text: String?, _ p: Provenance) {
        var hash: String?
        if let text, !text.isEmpty {
            let data = Data(text.utf8)
            let digest = HashFileArea.sha256(data)
            ops.add("INSERT OR IGNORE INTO resource (hash, kind, storage, ext, byte_size) VALUES (?, 'lyrics', 'inline', 'ttml', ?)", [digest, data.count])
            ops.add("INSERT OR IGNORE INTO resource_data (hash, data) VALUES (?, ?)", [digest, data])
            hash = digest
        }
        // nil hash = the user cleared the lyrics on purpose.
        ops.add(Self.upsert("external_resource_link", keys: ["owner_key", "role"], columns: ["resource_hash", "format"]),
                [key, "lyrics.ttml", hash, hash == nil ? nil : "ttml"] + p.values)
    }

    func globalAlbumMotion(identity: String, record: LJ) throws {
        var ops = Ops()
        let at = record["updatedAt"].isoMs
        let assets = record["assets"].array
        if assets.isEmpty {
            for variant in ["square", "tall"] {
                ops.add(Self.upsert("external_motion_link", keys: ["owner_key", "variant"], columns: ["motion_hash", "loop_start_ms", "loop_duration_ms"]),
                        [identity, variant, nil, nil, nil] + Provenance(origin: "user", selectedBy: "user", recordedAt: at, rawSource: "albumMotion:none").values)
            }
        }
        for asset in assets {
            guard let relative = asset["relativePath"].string, let file = motionFile(relative) else {
                report.anomaly("global.motionFileMissing", "\(identity): \(asset["relativePath"].string ?? "nil")")
                unmigratedUserFile("\(asset["relativePath"].string ?? "?") (user album motion, file missing)")
                continue
            }
            let ext = file.pathExtension.isEmpty ? "mp4" : file.pathExtension.lowercased()
            let stored = try global.motion.storeFile(at: file, ext: ext)
            count(stored.cloned == nil ? "global.motionDeduped" : "global.motionFiles")
            ops.add("INSERT OR IGNORE INTO motion_artwork (hash, ext, byte_size, width, height, duration_ms) VALUES (?, ?, ?, ?, ?, ?)",
                    [stored.hash, ext, stored.byteSize, asset["width"].int, asset["height"].int, asset["duration"].double.map { Int64($0 * 1000) }])
            var provenance = motionProvenance(asset: asset, selectedBy: "user", info: nil, manualSource: nil)
            provenance.recordedAt = at
            ops.add(Self.upsert("external_motion_link", keys: ["owner_key", "variant"], columns: ["motion_hash", "loop_start_ms", "loop_duration_ms"]),
                    [identity, asset["kind"].string ?? "square", stored.hash, asset["startTime"].double.map { Int64($0 * 1000) },
                     asset["duration"].double.map { Int64($0 * 1000) }] + provenance.values)
        }
        try global.pool.write { db in try ops.apply(db) }
        count("global.albumMotion")
    }

    /// External playback (D8): user choices go to the global store; match
    /// results, candidate downloads and automatic artwork are cache.
    func migrateExternalPlayback() throws {
        var ops = Ops()
        var keptArtwork: Set<String> = []
        let artworkDir = url("Cache/ExternalPlayback/Artwork")
        if let records = load(url("Cache/ExternalPlayback/records.json"), kind: "externalPlayback") {
            for mapKey in records.keys {
                let record = records[mapKey]
                let key = record["stableKey"].string ?? mapKey
                let at = record["updatedAt"].isoMs
                let shown = record["effective"].exists ? record["effective"] : record["input"]
                var userData = false
                if record["artworkSource"].string == "manualOverride" {
                    let name = record["networkArtworkFileName"].string
                    let file = name.map { artworkDir.appendingPathComponent($0) }
                    if let name, let file, FileManager.default.fileExists(atPath: file.path) {
                        let ext = file.pathExtension.isEmpty ? "img" : file.pathExtension.lowercased()
                        let stored = try global.artwork.storeFile(at: file, ext: ext)
                        let size = ImageProbe.size(of: file)
                        ops.add("INSERT OR IGNORE INTO resource (hash, kind, storage, ext, byte_size, original_file_name, width, height) VALUES (?, 'image', 'file', ?, ?, ?, ?, ?)",
                                [stored.hash, ext, stored.byteSize, name, size?.0, size?.1])
                        globalItem(&ops, key: key, title: shown["title"].string, artist: shown["artist"].string, album: shown["album"].string,
                                   durationMs: record["input"]["duration"].double.map { Int64($0 * 1000) }, seenAt: at)
                        ops.add(Self.upsert("external_resource_link", keys: ["owner_key", "role"], columns: ["resource_hash", "format"]),
                                [key, "artwork", stored.hash, nil] + Provenance(origin: "user_file", selectedBy: "user", recordedAt: at,
                                                                                 rawSource: "artworkSource:manualOverride").values)
                        keptArtwork.insert(name)
                        count("global.externalArtwork")
                        userData = true
                    } else {
                        report.anomaly("global.externalArtworkMissing", key)
                        unmigratedUserFile("Cache/ExternalPlayback/Artwork/\(name ?? "?") (user artwork for \(key), file missing)")
                    }
                }
                if record["lyricsSource"].string == "manualOverride" {
                    globalItem(&ops, key: key, title: shown["title"].string, artist: shown["artist"].string, album: shown["album"].string,
                               durationMs: record["input"]["duration"].double.map { Int64($0 * 1000) }, seenAt: at)
                    globalLyrics(&ops, key: key, text: record["networkLyrics"].string,
                                 Provenance(origin: "user", selectedBy: "user", recordedAt: at, rawSource: "lyricsSource:manualOverride"))
                    count("global.externalLyrics")
                    userData = true
                }
                if userData { count("global.externalItems") } else { dropped("cache.externalPlaybackRecord") }
            }
        }
        let artworkFiles = autoreleasepool { (try? FileManager.default.contentsOfDirectory(atPath: artworkDir.path)) ?? [] }
        dropped("cache.externalPlaybackArtwork", artworkFiles.filter { !$0.hasPrefix(".") && !keptArtwork.contains($0) }.count)

        // UserDefaults overrides (exported as JSON): all user data.
        if let file = externalOverrides, let overrides = load(file, kind: "externalOverrides") {
            for key in overrides.keys {
                let item = overrides[key]
                let at = item["updatedAt"].isoMs ?? item["updatedAt"].double.map { Int64(($0 + Date.timeIntervalBetween1970AndReferenceDate) * 1000) }
                globalItem(&ops, key: key, title: nil, artist: nil, album: nil, durationMs: nil, seenAt: at)
                for field in ["title", "artist", "album"] {
                    guard let value = item[field].string?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { continue }
                    ops.add(Self.upsert("external_value", keys: ["key", "field"], columns: ["value"]),
                            [key, field, value] + Provenance.user(at: at, raw: "matchOverrides.v1").values)
                }
                if let offset = item["lyricsTimeOffsetMs"].double {
                    ops.add(Self.upsert("external_value", keys: ["key", "field"], columns: ["value"]),
                            [key, "lyricsTimeOffsetMs", Int64(offset.rounded())] + Provenance.user(at: at, raw: "matchOverrides.v1").values)
                }
                if item["manuallySelectedLyrics"].exists {
                    let provider = item["manuallySelectedLyricsSource"].string
                    globalLyrics(&ops, key: key, text: item["manuallySelectedLyrics"].string,
                                 Provenance(origin: provider == nil ? "user" : "network", selectedBy: "user", provider: provider ?? "",
                                            recordedAt: at, rawSource: "matchOverrides.v1.manuallySelectedLyrics"))
                }
                count("global.externalOverrides")
            }
        }
        try global.pool.write { db in try ops.apply(db) }
    }

    // MARK: Analysis and alignment (D11)

    /// Each row is keyed by asset, segment and kind, and carries the input
    /// identity it was computed from; rows whose input no longer matches the
    /// migrated file are dropped (they would be recomputed anyway).
    func migrateAnalysis() throws {
        // v1 keys both caches by track; v2 by asset and segment (design §6).
        var locations: [String: (Int64, Int64)] = [:]
        var assets: [String: (asset: String, segment: String)] = [:]
        var motionPaths: [String: String] = [:]
        var motionSizes: [String: Int64] = [:]
        try store.pool.read { db in
            for row in try Row.fetchAll(db, sql: """
                SELECT t.id, t.media_asset_id, t.segment_start, t.segment_length, t.segment_timescale, l.size, l.mtime_ns
                FROM track t JOIN media_location l ON l.media_asset_id = t.media_asset_id AND l.is_primary = 1
                """) {
                let id: String = row["id"]
                let size: Int64 = row["size"], mtime: Int64 = row["mtime_ns"]
                locations[id] = (size, mtime)
                let start: Int64? = row["segment_start"]
                let segment = start.map { "\($0)+\(row["segment_length"] as Int64)@\(row["segment_timescale"] as Int64)" } ?? ""
                assets[id] = (row["media_asset_id"], segment)
            }
            let prefix = "motionPath\u{1}".count
            for row in try Row.fetchAll(db, sql: "SELECT key, value FROM migration_state WHERE key LIKE 'motionPath%'") {
                let key: String = row["key"]
                motionPaths[String(key.dropFirst(prefix))] = row["value"]
            }
            for row in try Row.fetchAll(db, sql: "SELECT hash, byte_size FROM motion_artwork") {
                let hash: String = row["hash"]
                motionSizes[hash] = row["byte_size"]
            }
        }
        var ops = Ops()
        for file in children("Cache/Loudness") where file.pathExtension == "json" {
            autoreleasepool {
                let id = file.deletingPathExtension().lastPathComponent
                guard let data = try? Data(contentsOf: file), let json = try? LJ(JSONSerialization.jsonObject(with: data)),
                      json["fileIdentity"].exists else { dropped("cache.loudnessOther"); return }
                guard let location = locations[id] else { dropped("analysis.loudness.trackGone"); return }
                let identity = json["fileIdentity"]
                let size = identity["fileSize"].int.map(Int64.init), mtime = identity["modificationTimeNanoseconds"].int.map(Int64.init)
                guard size == location.0, mtime == location.1 else { dropped("analysis.loudness.stale"); return }
                let analyzedAt = json["analyzedAt"].double.map { Int64(($0 + Date.timeIntervalBetween1970AndReferenceDate) * 1000) }
                ops.add("""
                    INSERT OR REPLACE INTO audio_analysis (media_asset_id, segment_key, kind, algorithm_version, input_size, input_mtime_ns,
                                                           input_digest, "values", analyzed_at)
                    VALUES (?, ?, 'loudness', ?, ?, ?, NULL, ?, ?)
                    """, [assets[id]!.asset, assets[id]!.segment, json["cacheRecordVersion"].int ?? 1, size, mtime, data, analyzedAt])
                count("analysis.loudness")
            }
        }
        // Alignment: v1 keeps the offset per track in MotionAlignment/<id>.json
        // (video path + size/mtime of video and song); the ledger
        // motion-alignment-v1.json only says matched / unmatched under a
        // fingerprint that hashes the old library path, so it cannot be
        // checked against the new files.
        for file in children("Enrichment/MotionAlignment") where file.pathExtension == "json" {
            let id = file.deletingPathExtension().lastPathComponent
            guard let json = load(file, kind: "alignment"), let videoPath = json["videoPath"].string else { continue }
            guard let location = locations[id] else { dropped("analysis.alignment.trackGone"); continue }
            let relative = ["/Enrichment/", "/Tracks/"].lazy
                .compactMap { videoPath.range(of: $0, options: .backwards).map { String(videoPath[$0.lowerBound...].dropFirst()) } }.first
            guard let relative, let hash = motionPaths[relative] else { dropped("analysis.alignment.videoNotMigrated"); continue }
            guard json["video"]["size"].int.map(Int64.init) == motionSizes[hash] else { dropped("analysis.alignment.stale"); continue }
            let songSize = json["song"]["size"].int.map(Int64.init)
            let songMtime = json["song"]["modified"].double.map { Int64((($0 + Date.timeIntervalBetween1970AndReferenceDate) * 1_000_000_000).rounded()) }
            guard songSize == location.0, songMtime.map({ abs($0 - location.1) < 1_000_000_000 }) == true else {
                dropped("analysis.alignment.stale"); continue
            }
            ops.add("""
                INSERT OR REPLACE INTO motion_alignment (media_asset_id, segment_key, motion_hash, algorithm_version, input_size, input_mtime_ns,
                                                         input_digest, offset_ms, matched, confidence, analyzed_at)
                VALUES (?, ?, ?, 1, ?, ?, NULL, ?, 1, NULL, NULL)
                """, [assets[id]!.asset, assets[id]!.segment, hash, location.0, location.1, json["offset"].double.map { Int64(($0 * 1000).rounded()) }])
            count("analysis.alignment")
        }
        if let ledger = load(url("Enrichment/motion-alignment-v1.json"), kind: "alignmentLedger") {
            let entries = ledger["entries"]
            let unmatched = entries.keys.filter { entries[$0]["matched"].bool == false }.count
            dropped("analysis.alignment.unmatchedLedger", unmatched)
        }
        try store.pool.write { db in try ops.apply(db) }
    }

    // MARK: Retention accounting (D10)

    func accountRetention() throws {
        let fm = FileManager.default
        func files(_ relative: String) -> [String] {
            guard let walker = fm.enumerator(atPath: url(relative).path) else { return [] }
            var result: [String] = []
            while let next = walker.nextObject() as? String {
                var directory: ObjCBool = false
                if fm.fileExists(atPath: url(relative).appendingPathComponent(next).path, isDirectory: &directory), !directory.boolValue,
                   !(next as NSString).lastPathComponent.hasPrefix(".") {
                    result.append(next)
                }
            }
            return result
        }
        var ops = Ops()

        // Unfinished v1 write transactions: v1 must replay them first.
        let pending = files("Transactions/Pending")
        if !pending.isEmpty {
            // verify() fails the migration on this (check legacy_transactions).
            report.anomaly("transactions.pending", "\(pending.count) unfinished v1 write transaction(s); open the library in v1 once to recover")
        }
        dropped("log.completedTransactions", files("Transactions/Completed").count)

        // Automation jobs: a client asks again for what it still wants; the
        // unfinished ones are named in the report.
        if let jobs = load(url("Settings/automation-jobs.json"), kind: "automationJobs") {
            for job in jobs["jobs"].array {
                let state = job["state"].string ?? ""
                dropped("log.automationJob.\(state.isEmpty ? "unknown" : state)")
                if !["completed", "cancelled", "failed"].contains(state) {
                    report.anomaly("jobs.unfinishedAutomation", "\(job["kind"].string ?? "unknown") \(job["id"].string ?? "")")
                }
            }
        }
        // Imported songs whose details were still being looked up.
        let tracks = try store.pool.read { db in Set(try String.fetchAll(db, sql: "SELECT id FROM track")) }
        func queue(_ kind: JobKind, _ ids: [String], priority: Int) {
            for id in ids {
                ops.add("INSERT OR IGNORE INTO background_job (id, kind, target_type, target_id, state, priority, created_at) VALUES (?, ?, 'track', ?, 'queued', ?, ?)",
                        [derivedID("v1-job:\(kind.rawValue):\(id)"), kind.rawValue, id, priority, Int64(Date().timeIntervalSince1970 * 1000)])
            }
        }
        if let tasks = load(url("Enrichment/ImportTasks.json"), kind: "importTasks") {
            // A dictionary keyed by UUID is written as [id, item, id, item, …].
            let items = tasks.array
            let open = stride(from: 0, to: items.count - 1, by: 2).compactMap { index -> String? in
                guard let id = items[index].string, tracks.contains(id) else { return nil }
                let parts = items[index + 1]["parts"]
                return parts.keys.contains { !["completed", "skipped"].contains(parts[$0].string ?? "") } ? id : nil
            }.sorted()
            queue(.enrichTrack, open, priority: JobRequest.importPriority)
            count("jobs.unfinishedImport", open.count)
        }
        // Artwork renovation: items still due for a retry continue; the rest is a log.
        if let renovation = load(url("Enrichment/artwork-renovation-v1.json"), kind: "artworkRenovation") {
            var last: [String: String] = [:]
            let results = renovation["results"].array
            for index in stride(from: 0, to: results.count - 1, by: 2) {
                if let id = results[index].string, let outcome = results[index + 1].string { last[id] = outcome }
            }
            var attempts: [String: Int] = [:]
            let raw = renovation["attempts"].array
            for index in stride(from: 0, to: raw.count - 1, by: 2) {
                if let id = raw[index].string { attempts[id] = raw[index + 1].int ?? 0 }
            }
            // v1 gives up after 3 attempts.
            let due = renovation["trackIDs"].strings.filter { tracks.contains($0) && (last[$0] == nil || (last[$0] == "failed" && attempts[$0, default: 0] < 3)) }
            if !due.isEmpty, renovation["declined"].bool != true {
                queue(.renovateArtwork, due, priority: 0)
                count("jobs.artworkRenovationDue", due.count)
            }
            dropped("log.artworkRenovationResults", last.count)
        }
        // Finished catalog scans stay finished for the song as it is now.
        if let completion = load(url("Enrichment/completion-v1.json"), kind: "completion") {
            let scanned = completion["scanned"].keys.filter { tracks.contains($0) }
            for id in scanned {
                ops.add("""
                    INSERT INTO enrichment_record (query_key, entity_type, payload, scan_key)
                    SELECT 'track:' || t.id, 'track', '{}', \(LibraryStore.scanKeySQL) FROM track t WHERE t.id = ?
                    ON CONFLICT(query_key) DO UPDATE SET scan_key = excluded.scan_key
                    """, [id])
            }
            count("enrichment.scanned", scanned.count)
            let open = completion["failures"].keys.count + completion["retries"].keys.count
            if open > 0 { report.anomaly("completion.openRetries", "\(open) retry entries; v2 completion rescans") }
        }

        // Candidate artwork downloads: cache unless the bytes back a migrated resource.
        let migrated = try store.pool.read { db in Set(try String.fetchAll(db, sql: "SELECT hash FROM resource WHERE storage = 'file'")) }
        var assetsInUse = 0, assetsCache = 0
        for name in files("Enrichment/Assets") {
            autoreleasepool {
                guard let data = try? Data(contentsOf: url("Enrichment/Assets/\(name)")) else { return }
                if migrated.contains(HashFileArea.sha256(data)) { assetsInUse += 1 } else { assetsCache += 1 }
            }
        }
        count("retention.assetsSameAsMigrated", assetsInUse)
        dropped("cache.enrichmentAssets", assetsCache)

        // Rebuildable caches.
        for name in ["Artwork", "Colors", "Home", "LibraryScan", "Lyrics", "SourceScan"] {
            dropped("cache.\(name)", files("Cache/\(name)").count)
        }
        dropped("cache.searchIndex", files("Index").count)
        // Files waiting to be imported are the user's.
        for name in files("Cache/ImportStaging") { unmigratedUserFile("Cache/ImportStaging/\(name) (import never finished)") }

        // Entity folders and playlists: files no field points to.
        for (folder, fields) in [("Artists", ["artworkFileName"]), ("Albums", ["artworkFileName"])] {
            for dir in children(folder) where isDirectory(dir) {
                let meta = load(dir.appendingPathComponent("meta.json"), kind: folder)
                let known = Set(["meta.json"] + fields.compactMap { meta?[$0].string })
                for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where !known.contains(name) && !name.hasPrefix(".") {
                    unmigratedUserFile("\(folder)/\(dir.lastPathComponent)/\(name)")
                }
            }
        }
        var playlistFiles: Set<String> = []
        for file in children("Playlists") where file.pathExtension == "json" {
            guard let playlist = load(file, kind: "playlist"), let id = playlist["id"].string else { continue }
            playlistFiles.formUnion([file.lastPathComponent, playlist["customHeaderArtworkFileName"].string ?? "\(id)_custom.png",
                                     playlist["generatedHeaderArtworkFileName"].string ?? "\(id)_generated.png"])
        }
        for file in children("Playlists") where !playlistFiles.contains(file.lastPathComponent) {
            unmigratedUserFile("Playlists/\(file.lastPathComponent)")
        }
        try store.pool.write { db in try ops.apply(db) }
    }
}

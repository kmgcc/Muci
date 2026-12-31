//
//  LibraryUpgradeText.swift
//  kmgccc_player
//
//  The words for what the assessment and the report say in codes.
//

import Foundation
import MuciLibraryStore
import MuciPlayer

enum LibraryUpgradeText {
    static func bytes(_ count: Int64) -> String { ByteCountFormatter.string(fromByteCount: count, countStyle: .file) }

    // MARK: Before

    static let callToUpgrade = "资料库有大更新，请升级以继续使用"
    static let whyRequired = "通常片刻即可"
    static let benefits = "歌曲信息、歌单与播放记录现在保存在数据库中，取代了原先零散的文件。搜索更快，浏览更流畅，占用的空间也更少。"

    /// Why a library cannot be upgraded by this build; nil when it can.
    static func incompatibility(_ compatibility: MigrationAssessment.Compatibility) -> String? {
        switch compatibility {
        case .compatible: nil
        case .needsIntermediateUpgrade: "这个资料库来自 2.3 之前的版本。请先用 Muci 2.5.1 打开一次，再回到这里升级。"
        case .newerFormat: "这个资料库由更新的 Muci 写入。请更新 Muci 后再升级。"
        case .unsupportedType: "这一类资料库已停用，其中的歌曲仍在“音乐”App 中。"
        case .unreadable: "资料库的信息文件缺失或损坏，无法读取。"
        }
    }

    static func blocker(_ issue: MigrationAssessment.Issue, space: MigrationAssessment.Space?) -> String {
        switch issue.code {
        case "legacy.damaged": return "旧资料库中有大量文件无法读取。"
        case "legacy.inUse": return "旧版 Muci 正在使用这个资料库，请先退出它。"
        case "target.network": return "新资料库需要存放在本机或直接连接的磁盘。"
        case "target.cloudSync": return "云端同步文件夹会损坏资料库，请选择其他位置。"
        case "target.notWritable": return "所选位置无法写入，请选择其他位置。"
        case "space.insufficient":
            guard let space else { return "磁盘空间不足。" }
            return "需要 \(bytes(space.requiredBytes)) 空间，目前可用 \(bytes(space.availableBytes))。"
        default: return issue.detail
        }
    }

    static func warnings(_ issues: [MigrationAssessment.Issue]) -> [String] {
        let offline = issues.count { $0.code == "source.offline" }
        var result = offline > 0 ? ["\(offline) 个音乐文件夹目前未连接，重新连接后即可播放。"] : []
        for issue in issues {
            switch issue.code {
            case "legacy.unreadableTracks": result.append("部分歌曲的信息无法读取，升级后会列在报告中。")
            case "legacy.pendingTransactions": result.append("旧版有未完成的操作，这些操作会略过。")
            case "target.limitedFileSystem": result.append("所选磁盘需要逐个复制文件，用时较长。")
            default: break
            }
        }
        return result
    }

    static func space(_ space: MigrationAssessment.Space) -> String { "新资料库，需要约 \(bytes(space.requiredBytes)) 空间" }

    // MARK: During

    static func title(_ step: LibraryMigrationController.Step, isManaged: Bool) -> String {
        switch step {
        case .reading: "读取旧资料库"
        case .songs: isManaged ? "歌曲、音乐文件、封面与歌词" : "歌曲、封面与歌词"
        case .rest: "歌单、播放记录与设置"
        case .verifying: "逐项核对"
        }
    }

    static func failure(_ failure: LibraryMigrationController.Failure) -> String {
        switch failure {
        case .notVerified: "核对时发现新资料库与旧资料库有出入，因此没有启用。旧资料库保持原样。"
        case .legacyInUse: "旧版 Muci 正在使用这个资料库。请退出它，再继续升级。"
        case .noSpace: "磁盘空间不足。腾出空间后可以继续升级，已完成的部分会保留。"
        case .keepsChanging: "旧资料库一直在变化。请退出正在使用它的程序，再继续升级。"
        case .other(let reason): "升级中断：\(reason)"
        }
    }

    // MARK: After

    static func summary(_ report: MigrationReport) -> String {
        let count = { (table: String) in report.counts["rows.\(table)", default: 0].formatted() }
        return "\(count("track")) 首歌曲，\(count("playlist")) 个歌单，\(count("playback_event")) 条播放记录"
    }

    /// What deleting the old library gives back.
    static func freeable(_ size: LegacyLibrarySize) -> String { "删除可腾出 \(bytes(size.freeableBytes))" }

    /// Why that is less than what Finder shows; nil when it is not.
    static func sharing(_ size: LegacyLibrarySize, isManaged: Bool) -> String? {
        guard size.totalBytes - size.freeableBytes > size.totalBytes / 20 else { return nil }
        return "共 \(bytes(size.totalBytes))，\(isManaged ? "音乐、封面" : "封面")等文件与新资料库共用，会保留"
    }

    static func removalMessage(_ root: URL?, size: LegacyLibrarySize? = nil) -> String {
        "位置：\(root?.path ?? "")\n清空废纸篓后腾出\(size.map { " \(bytes($0.freeableBytes)) " } ?? "")空间。此后旧版 Muci 无法再打开它。"
    }

    /// Of no consequence to the listener; only in the report.
    private static let silent: Set<String> = [
        // Leftovers of the old format: the playlists themselves decide.
        "membership.notInPlaylist", "location.alternateMembership",
        // An artist who was only in the credits has a page now.
        "track.creditWithoutArtist",
        // Told by `unmigratedUserFiles`.
        "track.unreferencedFile",
    ]

    struct Content: Equatable {
        var title: String
        var count: Int
    }

    /// What the new library holds now.
    static func contents(_ report: MigrationReport) -> [Content] {
        [("歌曲", "rows.track"), ("专辑", "rows.album"), ("艺人", "rows.artist"), ("歌单", "rows.playlist"),
         ("播放记录", "rows.playback_event"), ("动态封面", "rows.motion_artwork"), ("音乐来源", "sources")]
            .map { Content(title: $0.0, count: report.counts[$0.1, default: 0]) }
            .filter { $0.count > 0 }
    }

    struct Finding: Equatable {
        var text: String
        /// Some of the songs it is about; the report names five of each kind.
        var songIDs: [String] = []
    }

    static func notes(_ report: MigrationReport) -> [String] { findings(report).map(\.text) }

    /// What was wrong in the old library, in the order it matters.
    static func findings(_ report: MigrationReport) -> [Finding] {
        var rest = report.anomalies.filter { !silent.contains($0.key) }.mapValues(\.count)
        func take(_ keys: [String]) -> Int { keys.reduce(0) { $0 + (rest.removeValue(forKey: $1) ?? 0) } }
        var result: [Finding] = []
        for (keys, text) in described {
            let count = take(keys)
            guard count > 0 else { continue }
            // "<song ID>", mostly with ": <detail>" after it.
            let songs = keys.flatMap { report.anomalies[$0]?.examples ?? [] }.map { String($0.prefix(36)) }.filter { UUID(uuidString: $0) != nil }
            result.append(Finding(text: String(format: text, count.formatted()), songIDs: songs))
        }
        let unreadable = take(rest.keys.filter { $0.hasSuffix(".unreadable") })
        if unreadable > 0 { result.append(Finding(text: "\(unreadable.formatted()) 个信息文件损坏，已略过。")) }
        if !report.unmigratedUserFiles.isEmpty { result.append(Finding(text: "\(report.unmigratedUserFiles.count.formatted()) 个文件没有歌曲在使用，留在旧资料库中。")) }
        let others = rest.values.reduce(0, +)
        if others > 0 { result.append(Finding(text: "另有 \(others.formatted()) 处细节写在报告中。")) }
        return result
    }

    private static let described: [(keys: [String], text: String)] = [
        (["managed.fileMissing"], "%@ 首歌曲的音乐文件早已缺失。"),
        (["track.unsupportedLocator", "track.badSegment"], "%@ 首歌曲没有可用的文件位置，已略过。"),
        (["location.unknownSource"], "%@ 首歌曲的音乐文件夹已不在资料库中。"),
        (["track.artworkFileMissing", "artwork.unreadable", "playlist.customArtworkMissing", "global.externalArtworkMissing"], "%@ 张封面缺失或无法读取。"),
        (["track.lyricsFileMissing"], "%@ 首歌曲的歌词文件缺失。"),
        (["motion.fileMissing", "motion.unreadable", "albumMotion.recordMissing", "global.motionFileMissing"], "%@ 个动态封面缺失。"),
        (["managed.companionMissing", "companion.outsideSource"], "%@ 个附属文件缺失。"),
        (["playlist.orphanItem"], "歌单中有 %@ 条记录指向已删除的歌曲，已略过。"),
        (["playlist.duplicateItem"], "歌单中有 %@ 条重复的歌曲，已合并。"),
        (["transactions.pending", "jobs.unfinishedAutomation", "completion.openRetries"], "旧版有 %@ 项未完成的操作，已略过。"),
    ]
}

//
//  LibraryUpgradeText.swift
//  kmgccc_player
//
//  The words for what the assessment and the report say in codes.
//

import Foundation
import MuciLibraryStore

enum LibraryUpgradeText {
    static func bytes(_ count: Int64) -> String { ByteCountFormatter.string(fromByteCount: count, countStyle: .file) }

    // MARK: Before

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

    static func space(_ space: MigrationAssessment.Space) -> String {
        space.clones
            ? "约占 \(bytes(space.requiredBytes))，音乐与图片和旧资料库共用同一份数据"
            : "约占 \(bytes(space.requiredBytes))，可用 \(bytes(space.availableBytes))"
    }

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

    /// What was wrong in the old library, in the order it matters.
    static func notes(_ report: MigrationReport) -> [String] {
        var rest = report.anomalies.mapValues(\.count)
        func take(_ keys: [String]) -> Int { keys.reduce(0) { $0 + (rest.removeValue(forKey: $1) ?? 0) } }
        var result: [String] = []
        for (keys, text) in described {
            let count = take(keys)
            if count > 0 { result.append(String(format: text, count.formatted())) }
        }
        let unreadable = take(rest.keys.filter { $0.hasSuffix(".unreadable") })
        if unreadable > 0 { result.append("\(unreadable.formatted()) 个信息文件损坏，已略过。") }
        if !report.unmigratedUserFiles.isEmpty { result.append("\(report.unmigratedUserFiles.count.formatted()) 个文件没有归属，仍在旧资料库中。") }
        let others = rest.values.reduce(0, +)
        if others > 0 { result.append("另有 \(others.formatted()) 处细节写在报告中。") }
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

//
//  WhatsNewConfiguration.swift
//  myPlayer2
//
//  kmgccc_player - WhatsNewKit configuration for feature announcements
//

import SwiftUI
import WhatsNewKit

// MARK: - WhatsNew Configuration

enum WhatsNewConfiguration {

    /// The current What's New content. Display version is separate from the build gate.
    static let current = WhatsNew(
        version: WhatsNewConfig.whatsNewVersion,
        title: "Muci 2.6.0",
        features: [
            WhatsNew.Feature(
                image: .init(systemName: "cylinder.split.1x2.fill", foregroundColor: .indigo),
                title: "全新的资料库",
                subtitle: "歌曲信息、歌单与播放记录改用数据库保存，搜索更快，浏览更流畅，占用的空间也更少。原有的资料库需要升级一次。"
            ),
            WhatsNew.Feature(
                image: .init(systemName: "menubar.rectangle", foregroundColor: .blue),
                title: "菜单栏播放器",
                subtitle: "菜单栏会显示歌曲名称或实时歌词，点开即可控制播放、查看歌词与队列，可在设置中关闭。"
            ),
            WhatsNew.Feature(
                image: .init(systemName: "clock.arrow.circlepath", foregroundColor: .teal),
                title: "自动备份",
                subtitle: "资料库有改动时，每天最多备份一次，保留最近的 5 份，可在设置的“存储与维护”中恢复。"
            ),
            WhatsNew.Feature(
                image: .init(systemName: "square.and.arrow.down.fill", foregroundColor: .orange),
                title: "更稳定的导入",
                subtitle: "一次导入数千首歌曲时，内存占用保持平稳。磁盘空间不足时会停下，已导入的歌曲都会保留。"
            )
        ],
        primaryAction: .init(
            title: "继续",
            backgroundColor: .accentColor
        )
    )
}

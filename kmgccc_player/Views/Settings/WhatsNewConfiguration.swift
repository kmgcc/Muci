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
                subtitle: "歌曲信息、歌单与播放记录改用数据库保存，搜索更快，浏览更流畅，占用的空间更少，导入大量歌曲也更稳定。资料库每天自动备份，可在设置的“存储与维护”中恢复。原有的资料库需要升级一次。"
            ),
            WhatsNew.Feature(
                image: .init(systemName: "menubar.rectangle", foregroundColor: .blue),
                title: "菜单栏播放器",
                subtitle: "菜单栏会显示歌曲名称或实时歌词，点开即可控制播放、查看歌词与队列，可在设置中关闭。"
            )
        ],
        primaryAction: .init(
            title: "继续",
            backgroundColor: .accentColor
        )
    )
}

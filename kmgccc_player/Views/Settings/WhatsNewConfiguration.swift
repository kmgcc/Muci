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
        title: "Muci 2.5.1",
        features: [
            WhatsNew.Feature(
                image: .init(systemName: "film", foregroundColor: .pink),
                title: "字潮新增「电影模式」",
                subtitle: "支持切换学院、IMAX、标准或宽银幕画幅，并可选抽帧与运动模糊风格；高质感下还加入了背景热浪效果。"
            ),
            WhatsNew.Feature(
                image: .init(systemName: "gauge.with.dots.needle.33percent", foregroundColor: .green),
                title: "曲库更快、后台更省电",
                subtitle: "曲库与自动化改为增量更新，空闲、暂停或窗口遮挡时停止冗余定时器和旋转刷新，大曲库更跟手也更省电。"
            ),
            WhatsNew.Feature(
                image: .init(systemName: "wand.and.sparkles", foregroundColor: .blue),
                title: "全库补全可转入后台",
                subtitle: "批量补全歌曲信息时支持在后台继续并在侧边栏查看进度；音乐设置新增自动扫描开关，侧边栏也可随时手动扫描。"
            ),
            WhatsNew.Feature(
                image: .init(systemName: "list.number", foregroundColor: .orange),
                title: "专辑曲序可手动选辑",
                subtitle: "在专辑编辑页可直接搜索并指定网络专辑来整理曲序，批量导入时整理更稳，待整理清单也更完整。"
            ),
            WhatsNew.Feature(
                image: .init(systemName: "sparkles", foregroundColor: .purple),
                title: "新手引导与细节完善",
                subtitle: "新增首次启动引导（可在通用设置重新进入），默认开启播放淡入淡出，Dock 图标改用实时播放进度并适配当前主题色。"
            )
        ],
        primaryAction: .init(
            title: "继续",
            backgroundColor: .accentColor
        )
    )
}

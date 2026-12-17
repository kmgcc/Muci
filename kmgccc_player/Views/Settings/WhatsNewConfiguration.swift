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
        title: "Muci 2.5.2",
        features: [
            WhatsNew.Feature(
                image: .init(systemName: "bolt.fill", foregroundColor: .indigo),
                title: "歌词与背景渲染升级",
                subtitle: "升级 MelismaKit 1.1.1，采用 Metal 原生歌词渲染和渐变背景，带来更流畅的播放体验。"
            ),
            WhatsNew.Feature(
                image: .init(systemName: "sun.max.fill", foregroundColor: .orange),
                title: "HDR 皮肤",
                subtitle: "自定义皮肤现已支持 HDR，在 XDR 屏幕上呈现更加丰富的光影。"
            ),
            WhatsNew.Feature(
                image: .init(systemName: "waveform", foregroundColor: .blue),
                title: "外部播放增强",
                subtitle: "频谱与皮肤动效现可随外部播放器的真实音频变化，也可手动锁定播放源。"
            ),
            WhatsNew.Feature(
                image: .init(systemName: "magnifyingglass", foregroundColor: .teal),
                title: "更自由的搜索",
                subtitle: "在专辑、艺人或歌单中搜索时，也能找到当前页面之外的歌曲。"
            ),
            WhatsNew.Feature(
                image: .init(systemName: "snowflake", foregroundColor: .cyan),
                title: "冬日限定",
                subtitle: "12 月 18 日起，迷你播放器将飘起雪花。平安夜，还有一些小小的圣诞惊喜等着你！"
            )
        ],
        primaryAction: .init(
            title: "继续",
            backgroundColor: .accentColor
        )
    )
}

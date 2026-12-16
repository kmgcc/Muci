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
                title: "MelismaKit 升级，渲染更快",
                subtitle: "歌词引擎升级到 MelismaKit 1.1，渐变背景改用 Metal 原生渲染，不再加载网页，性能大幅提升。"
            ),
            WhatsNew.Feature(
                image: .init(systemName: "sun.max.fill", foregroundColor: .orange),
                title: "自定义皮肤现已支持 HDR",
                subtitle: "在支持 XDR 的屏幕上，色彩与光影可呈现更高的动态范围。"
            ),
            WhatsNew.Feature(
                image: .init(systemName: "waveform", foregroundColor: .blue),
                title: "外部播放实时可视化",
                subtitle: "开启「捕获外部播放器音频」后，频谱、波形与皮肤动效会跟随真实声音变化；也可固定播放源，避免在多个播放器间跳转。"
            ),
            WhatsNew.Feature(
                image: .init(systemName: "magnifyingglass", foregroundColor: .teal),
                title: "扩展搜索结果",
                subtitle: "在专辑、艺人、歌单等页面搜索时，当前页面之外的匹配曲目会显示在「更多结果」中。"
            ),
            WhatsNew.Feature(
                image: .init(systemName: "snowflake", foregroundColor: .cyan),
                title: "12 月季节装饰",
                subtitle: "12 月 18 日至 31 日，迷你播放器会飘起雪花；24 日起，圣诞树、挂饰与礼盒也会出现，陪你和音乐一起跨年。可在「设置 → 通用」中关闭「季节装饰」。"
            ),
            WhatsNew.Feature(
                image: .init(systemName: "speaker.wave.2.fill", foregroundColor: .purple),
                title: "低音更干净",
                subtitle: "修复虚拟低音开启后明显的破音与失真。"
            )
        ],
        primaryAction: .init(
            title: "继续",
            backgroundColor: .accentColor
        )
    )
}

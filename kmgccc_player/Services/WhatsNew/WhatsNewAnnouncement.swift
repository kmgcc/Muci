//
//  WhatsNewAnnouncement.swift
//  kmgccc_player
//
//  What the current release announces. Edit `current` for each release.
//

import MuciPlayer
import SwiftUI

/// Four or five changes, told like a short letter: text first, with a picture
/// or a symbol in the line where it helps.
struct WhatsNewAnnouncement {
    struct Highlight {
        enum Layout {
            /// Opens the card in larger type; a picture goes below.
            case lead
            case text
            case pictureLeading
            case pictureBelow
        }

        let title: String
        var layout = Layout.text
        var action: WhatsNewAction? = nil
        /// Gets the sample covers, for pictures that show songs.
        var picture: (@MainActor ([OnboardingCover]) -> AnyView)? = nil
        /// The dashed line to the next change.
        var lineToNext: WhatsNewTrailLine? = nil
        /// Gets the accent color, for symbols set in the line.
        let text: @MainActor (Color) -> Text
    }

    /// Also picks the section of the changelog the card links to;
    /// `WhatsNewConfig.targetBuild` decides who sees the card.
    let version: String
    /// The name of the release and a line about it.
    let tagline: String
    let highlights: [Highlight]
}

/// What the button beside a change does.
enum WhatsNewAction: Equatable {
    /// Opens the real menu bar player; the card stays.
    case tryMenuBarPlayer
    /// Opens Settings at this place, above the card.
    case openSettings(SettingsCategory, anchor: String)
    /// Shows the music sources page. The card steps aside into the sidebar.
    case showMusicSources

    var title: String {
        switch self {
        case .tryMenuBarPlayer: "立即体验"
        case .openSettings: "前往设置"
        case .showMusicSources: "去看看"
        }
    }
}

extension WhatsNewAnnouncement {
    static let current = WhatsNewAnnouncement(
        version: "2.6.0",
        // The dot is part of the release name line, as its author wrote it.
        tagline: "Rhizome · 水下的岁月，自有其生之所向。",
        highlights: [
            Highlight(
                title: "全新的资料库",
                layout: .lead,
                picture: { _ in AnyView(WhatsNewSpeedFigure()) },
                // Down, then right to the title.
                lineToNext: WhatsNewTrailLine(
                    from: .init(part: .block, unit: UnitPoint(x: 0.2, y: 1), offset: CGSize(width: 0, height: 9)),
                    to: .init(part: .title, unit: .leading, offset: CGSize(width: -20, height: 0)),
                    pull: CGSize(width: -22, height: 17)
                )
            ) { accent in
                Text("""
                \(symbol("music.note", accent)) 歌曲、\(symbol("music.note.list", accent)) 歌单与 \
                \(symbol("clock.arrow.circlepath", accent)) 播放记录现已由数据库统一管理。\
                首次使用需升级，旧资料库将完整保留。
                """)
            },
            Highlight(
                title: "封面取色",
                layout: .pictureBelow,
                picture: { AnyView(WhatsNewAccentFigure(covers: $0)) },
                // Around the right, to the end of the text.
                lineToNext: WhatsNewTrailLine(
                    from: .init(part: .block, unit: UnitPoint(x: 0.67, y: 1), offset: CGSize(width: 0, height: 24)),
                    to: .init(part: .block, unit: .topTrailing, offset: CGSize(width: 15, height: 37)),
                    pull: CGSize(width: 49, height: 0)
                )
            ) { _ in
                Text("让音乐的色彩融入界面。在深浅外观下，按钮与进度条都更加鲜明。点击封面，感受变化。")
            },
            Highlight(
                title: "菜单栏播放器",
                layout: .pictureBelow,
                action: .tryMenuBarPlayer,
                picture: { AnyView(WhatsNewMenuBarFigure(covers: $0)) },
                // Down, then right to the drive.
                lineToNext: WhatsNewTrailLine(
                    from: .init(part: .block, unit: UnitPoint(x: 0.22, y: 1), offset: CGSize(width: 0, height: 35)),
                    to: .init(part: .picture, unit: .leading, offset: CGSize(width: -15, height: -3)),
                    pull: CGSize(width: -28, height: 19)
                )
            ) { _ in
                Text("无需打开主窗口，即可查看逐字歌词、控制播放与浏览队列。")
            },
            Highlight(
                title: "自动备份与恢复",
                layout: .pictureLeading,
                action: .openSettings(.library, anchor: "library.backups"),
                picture: { _ in AnyView(WhatsNewBackupFigure()) },
                // From the button around the right, to the end of the text.
                lineToNext: WhatsNewTrailLine(
                    from: .init(part: .action, unit: .bottomTrailing, offset: CGSize(width: 22, height: 18)),
                    to: .init(part: .block, unit: .topTrailing, offset: CGSize(width: 17, height: 39)),
                    pull: CGSize(width: 48, height: 0)
                )
            ) { _ in
                Text("资料库每日按需备份，保留约一个月的历史记录。\n音频文件需另行备份。")
            },
            Highlight(title: "音乐来源", action: .showMusicSources) { _ in
                Text("在一处浏览和管理所有音乐来源，导入时可自由选择保留、复制或移动音频文件。")
            },
        ]
    )

    private static func symbol(_ name: String, _ color: Color) -> Text {
        Text(Image(systemName: name)).foregroundStyle(color)
    }
}

//
//  WhatsNewAnnouncement.swift
//  kmgccc_player
//
//  What the current release announces. Edit `current` for each release.
//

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
        case .tryMenuBarPlayer: "试用"
        case .openSettings: "前往设置"
        case .showMusicSources: "去看看"
        }
    }
}

extension WhatsNewAnnouncement {
    static let current = WhatsNewAnnouncement(
        version: "2.6.0",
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
                \(symbol("music.note", accent)) 歌曲、\(symbol("music.note.list", accent)) 歌单和 \
                \(symbol("clock.arrow.circlepath", accent)) 播放记录，从零散的文件搬进了数据库。\
                首次使用时需要升级，旧资料库会完整保留。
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
                Text("按钮和进度条的颜色更鲜明，深色和浅色外观下都看得清。点封面试试。")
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
                Text("菜单栏会显示歌名或逐字歌词，点开即可控制播放、查看队列。")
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
                Text("资料库会自动备份，保留约一个月。音频文件需要另行备份。")
            },
            Highlight(title: "音乐来源", action: .showMusicSources) { accent in
                Text("""
                侧栏的 \(symbol("folder", accent)) 音乐来源集中了各个文件夹，可以在这里浏览和管理。\
                导入时，文件可以留在原处，也可以复制或移动到资料库。
                """)
            },
        ]
    )

    private static func symbol(_ name: String, _ color: Color) -> Text {
        Text(Image(systemName: name)).foregroundStyle(color)
    }
}

//
//  Constants.swift
//  myPlayer2
//
//  kmgccc_player - App Constants
//

import Foundation

/// App-wide constants.
nonisolated enum Constants {

    // MARK: - App Info

    static var appName: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Muci" }
    static let appVersion =
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"

    // MARK: - Layout

    enum Layout {
        static let sidebarMinWidth: CGFloat = 200
        static let sidebarMaxWidth: CGFloat = 310
        static let sidebarDefaultWidth: CGFloat = 220

        static let lyricsPanelMinWidth: CGFloat = 280
        static let lyricsPanelMaxWidth: CGFloat = 560
        static let lyricsPanelDefaultWidth: CGFloat = 320
        static let detailContentMinWidth: CGFloat = 620

        static let miniPlayerHeight: CGFloat = 50
        static let miniPlayerPadding: CGFloat = 16
        static let listHorizontalPadding: CGFloat = 20

        enum TrackRow {
            static let height: CGFloat = 52
            static let lyricSnippetHeight: CGFloat = 64
            static let artworkSize: CGFloat = 44
            static let horizontalSpacing: CGFloat = 13
            static let textColumnSpacing: CGFloat = 10
            static let textVerticalSpacing: CGFloat = 3
            static let horizontalPadding: CGFloat = 10
            static let verticalPadding: CGFloat = 5
            static let titleLineHeight: CGFloat = 25
            static let titleFontSize: CGFloat = 14.5
            static let subtitleFontSize: CGFloat = 12.5
            static let lyricSnippetFontSize: CGFloat = 11.5
            static let durationFontSize: CGFloat = 11.5
            static let qualityBadgeFontSize: CGFloat = 9.5
            static let qualityBadgeColumnWidth: CGFloat = 46
            static let playingIndicatorFontSize: CGFloat = 12.5
            static let cornerRadius: CGFloat = 9
            static let artworkCornerRadius: CGFloat = 7
            static let downloadMarkWidth: CGFloat = 14
            static let trailingMenuGlyphSize: CGFloat = 14
            static let trailingMenuHitSize: CGFloat = 30
            /// Album pages reserve this leading column for the track number.
            /// The number is centered in the column; the row's own content
            /// shifts right instead of growing wider.
            static let indexColumnWidth: CGFloat = 22
            static let indexColumnSpacing: CGFloat = 10
        }

        static let artworkSmallSize: CGFloat = TrackRow.artworkSize
    }
}

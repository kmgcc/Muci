//
//  Constants.swift
//  myPlayer2
//
//  kmgccc_player - App Constants
//

import Foundation

/// App-wide constants.
public nonisolated enum Constants {

    // MARK: - App Info

    public static var appName: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Muci" }
    public static let appVersion =
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"

    // MARK: - Layout

    public enum Layout {
        public static let sidebarMinWidth: CGFloat = 200
        public static let sidebarMaxWidth: CGFloat = 310
        public static let sidebarDefaultWidth: CGFloat = 220

        public static let lyricsPanelMinWidth: CGFloat = 280
        public static let lyricsPanelMaxWidth: CGFloat = 560
        public static let lyricsPanelDefaultWidth: CGFloat = 320
        public static let detailContentMinWidth: CGFloat = 620

        public static let miniPlayerHeight: CGFloat = 50
        static let miniPlayerPadding: CGFloat = 16
        public static let listHorizontalPadding: CGFloat = 20

        public enum TrackRow {
            public static let height: CGFloat = 52
            public static let lyricSnippetHeight: CGFloat = 64
            public static let artworkSize: CGFloat = 44
            public static let horizontalSpacing: CGFloat = 13
            public static let textColumnSpacing: CGFloat = 10
            public static let textVerticalSpacing: CGFloat = 3
            public static let horizontalPadding: CGFloat = 10
            public static let verticalPadding: CGFloat = 5
            static let titleLineHeight: CGFloat = 25
            public static let titleFontSize: CGFloat = 14.5
            public static let subtitleFontSize: CGFloat = 12.5
            public static let lyricSnippetFontSize: CGFloat = 11.5
            public static let durationFontSize: CGFloat = 11.5
            public static let qualityBadgeFontSize: CGFloat = 9.5
            public static let qualityBadgeColumnWidth: CGFloat = 46
            public static let playingIndicatorFontSize: CGFloat = 12.5
            public static let cornerRadius: CGFloat = 9
            public static let artworkCornerRadius: CGFloat = 7
            public static let downloadMarkWidth: CGFloat = 14
            public static let trailingMenuGlyphSize: CGFloat = 14
            public static let trailingMenuHitSize: CGFloat = 30
            /// Album pages reserve this leading column for the track number.
            /// The number is centered in the column; the row's own content
            /// shifts right instead of growing wider.
            public static let indexColumnWidth: CGFloat = 22
            public static let indexColumnSpacing: CGFloat = 10
        }

        public static let artworkSmallSize: CGFloat = TrackRow.artworkSize
    }
}

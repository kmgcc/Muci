//
//  LibraryHeaderEnvironment.swift
//  myPlayer2
//
//  Environment values the detail-page header publishes to the page below it
//  (presented accent, semantic and foreground palettes), and the header's
//  play button.
//

import SwiftUI

private struct LibraryPresentedAccentColorKey: EnvironmentKey {
    static let defaultValue: Color = ThemeStore.shared.accentColor
}

private struct LibraryHeaderSemanticPaletteKey: EnvironmentKey {
    static let defaultValue: SemanticPalette? = nil
}

private struct LibraryHeaderForegroundPaletteKey: EnvironmentKey {
    static let defaultValue: AppForegroundPalette? = nil
}

extension EnvironmentValues {
    var libraryPresentedAccentColor: Color {
        get { self[LibraryPresentedAccentColorKey.self] }
        set { self[LibraryPresentedAccentColorKey.self] = newValue }
    }

    var libraryHeaderSemanticPalette: SemanticPalette? {
        get { self[LibraryHeaderSemanticPaletteKey.self] }
        set { self[LibraryHeaderSemanticPaletteKey.self] = newValue }
    }

    var libraryHeaderForegroundPalette: AppForegroundPalette? {
        get { self[LibraryHeaderForegroundPaletteKey.self] }
        set { self[LibraryHeaderForegroundPaletteKey.self] = newValue }
    }
}

struct HeaderPlayButton: View {
    @Environment(\.libraryPresentedAccentColor) private var presentedAccentColor

    let canPlay: Bool
    let colorScheme: ColorScheme
    let buttonHeight: CGFloat
    let action: () -> Void

    var body: some View {
        let _ = LyricsRuntimeProfile.markBody("HeaderPlayButton.body")
        let _ = TintTimelineProbe.noteHeaderConsumer("HeaderPlayButton")
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "play.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white.opacity(colorScheme == .dark ? 0.95 : 0.90))
                Text("播放")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(colorScheme == .dark ? 0.95 : 0.90))
            }
            .padding(.horizontal, 16)
            .frame(height: buttonHeight)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!canPlay)
        .background {
            Capsule()
                .fill(presentedAccentColor)
        }
        .background {
            Capsule()
                .fill(Color.black.opacity(colorScheme == .dark ? 0.22 : 0.08))
        }
        .glassEffect(.clear, in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(Color.white.opacity(0.15), lineWidth: 0.5)
        }
        .clipShape(Capsule())
        .transaction { transaction in
            transaction.animation = nil
        }
    }
}

enum LibraryDetailHeaderMetrics {
    /// Side of the square artwork in a detail-page header.
    static let artworkSide: CGFloat = 220
}

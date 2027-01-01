//
//  LibraryHeaderEnvironment.swift
//  myPlayer2
//
//  Environment values the detail-page header publishes to the page below it
//  (presented accent, semantic and foreground palettes), and the header's
//  play button.
//

import ImageIO
import MuciColor
import MuciInterface
import MuciTheme
import SwiftUI
import UniformTypeIdentifiers

private struct LibraryHeaderSemanticPaletteKey: EnvironmentKey {
    static let defaultValue: SemanticPalette? = nil
}

private struct LibraryHeaderForegroundPaletteKey: EnvironmentKey {
    static let defaultValue: AppForegroundPalette? = nil
}

extension EnvironmentValues {
    var libraryHeaderSemanticPalette: SemanticPalette? {
        get { self[LibraryHeaderSemanticPaletteKey.self] }
        set { self[LibraryHeaderSemanticPaletteKey.self] = newValue }
    }

    var libraryHeaderForegroundPalette: AppForegroundPalette? {
        get { self[LibraryHeaderForegroundPaletteKey.self] }
        set { self[LibraryHeaderForegroundPaletteKey.self] = newValue }
    }
}

// The rims drawn over these buttons leave clicks to them: on macOS 26 a
// stroked shape in front of a button takes every click inside it.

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
                .allowsHitTesting(false)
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

struct HeaderArtworkProgressOverlay: View {
    @Environment(\.libraryPresentedAccentColor) private var presentedAccentColor

    var body: some View {
        let _ = LyricsRuntimeProfile.markBody("HeaderArtworkProgressOverlay.body")
        let _ = TintTimelineProbe.noteHeaderConsumer("HeaderArtworkProgressOverlay")
        ProgressView()
            .progressViewStyle(.circular)
            .scaleEffect(1.2)
            .tint(presentedAccentColor)
            .transaction { transaction in
                transaction.animation = nil
            }
    }
}

struct HeaderArtworkActionButton: View {
    @Environment(\.libraryPresentedAccentColor) private var presentedAccentColor

    let icon: String
    let colorScheme: ColorScheme
    let help: String
    let action: () -> Void

    var body: some View {
        let _ = LyricsRuntimeProfile.markBody("HeaderArtworkActionButton.body")
        let _ = TintTimelineProbe.noteHeaderConsumer("HeaderArtworkActionButton")
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(presentedAccentColor)
                .frame(width: 32, height: 32)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .background {
            Circle()
                .fill(.thinMaterial)
        }
        .background {
            Circle()
                .fill(Color.black.opacity(colorScheme == .dark ? 0.25 : 0.08))
        }
        .glassEffect(.clear, in: Circle())
        .overlay {
            Circle()
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .clipShape(Circle())
        .shadow(color: .black.opacity(0.2), radius: 3, x: 0, y: 1)
        .help(help)
        .transaction { transaction in
            transaction.animation = nil
        }
    }
}

struct HeaderEditButton: View {
    @Environment(\.libraryPresentedAccentColor) private var presentedAccentColor

    let isEditing: Bool
    let colorScheme: ColorScheme
    let buttonHeight: CGFloat
    let symbolName: String
    let action: () -> Void

    var body: some View {
        let _ = LyricsRuntimeProfile.markBody("HeaderEditButton.body")
        let _ = TintTimelineProbe.noteHeaderConsumer("HeaderEditButton")
        Button(action: action) {
            Image(systemName: isEditing ? "checkmark" : symbolName)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(presentedAccentColor.opacity(colorScheme == .dark ? 0.96 : 0.88))
                .frame(width: buttonHeight, height: buttonHeight)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .modifier(HeaderCircleGlass(colorScheme: colorScheme))
        .transaction { transaction in
            transaction.animation = nil
        }
    }
}

/// How far a page's downloads have come, in the place of its button.
struct HeaderDownloadProgress: View {
    @Environment(\.libraryPresentedAccentColor) private var presentedAccentColor

    let fraction: Double
    let colorScheme: ColorScheme
    let buttonHeight: CGFloat

    var body: some View {
        DownloadProgressRing(fraction: fraction, lineWidth: 2.5)
            .foregroundStyle(presentedAccentColor.opacity(colorScheme == .dark ? 0.96 : 0.88))
            .frame(width: 17, height: 17)
            .frame(width: buttonHeight, height: buttonHeight)
            .modifier(HeaderCircleGlass(colorScheme: colorScheme))
    }
}

/// The page's songs are all downloaded; stays in place of the download button.
struct HeaderDownloadedMark: View {
    @Environment(\.libraryPresentedAccentColor) private var presentedAccentColor

    let colorScheme: ColorScheme
    let buttonHeight: CGFloat

    var body: some View {
        Image(systemName: "checkmark")
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(presentedAccentColor.opacity(colorScheme == .dark ? 0.96 : 0.88))
            .frame(width: buttonHeight, height: buttonHeight)
            .modifier(HeaderCircleGlass(colorScheme: colorScheme))
            .accessibilityElement()
            .accessibilityLabel("已下载")
            .help("已下载")
            .transaction { transaction in
                transaction.animation = nil
            }
    }
}

/// Only the play button is filled with the page's color.
private struct HeaderCircleGlass: ViewModifier {
    let colorScheme: ColorScheme

    func body(content: Content) -> some View {
        content
            .background {
                Circle()
                    .fill(Color.black.opacity(colorScheme == .dark ? 0.22 : 0.08))
            }
            .glassEffect(.clear, in: Circle())
            .overlay {
                Circle()
                    .strokeBorder(Color.white.opacity(0.15), lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
            .clipShape(Circle())
    }
}

/// A picked header cover: a centered square, 512 pixels, PNG.
nonisolated enum HeaderArtworkImport {
    nonisolated static func normalizedPNGData(from url: URL) -> Data? {
        autoreleasepool {
            guard
                let source = CGImageSourceCreateWithURL(
                    url as CFURL,
                    [kCGImageSourceShouldCache: false] as CFDictionary
                )
            else { return nil }

            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: 1024,
            ]
            guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(
                source,
                0,
                options as CFDictionary
            ) else { return nil }

            let side = min(thumbnail.width, thumbnail.height)
            guard side > 0,
                  let cropped = thumbnail.cropping(to: CGRect(
                    x: (thumbnail.width - side) / 2,
                    y: (thumbnail.height - side) / 2,
                    width: side,
                    height: side
                  ))
            else { return nil }

            let outputSide = 512
            guard let context = CGContext(
                data: nil,
                width: outputSide,
                height: outputSide,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
            context.interpolationQuality = .high
            context.draw(cropped, in: CGRect(x: 0, y: 0, width: outputSide, height: outputSide))
            guard let normalized = context.makeImage() else { return nil }

            let output = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(
                output,
                UTType.png.identifier as CFString,
                1,
                nil
            ) else { return nil }
            CGImageDestinationAddImage(destination, normalized, nil)
            guard CGImageDestinationFinalize(destination) else { return nil }
            return output as Data
        }
    }
}

//
//  OnboardingFeaturesPage.swift
//  kmgccc_player
//
//  Three features, each with a moving picture and a line of text.
//

import MotionKit
import PopupKit
import SwiftUI

struct OnboardingFeaturesPage: View {
    let model: OnboardingModel
    let covers: [OnboardingCover]

    private struct AutoAdvance: Equatable {
        let featureIndex: Int
        let isPaused: Bool
    }

    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @State private var isHoveringPreview = false

    private static let previewHeight: CGFloat = 320

    private static let titles = ["艺术风格的界面", "字潮", "曲库自有章法"]
    private static let copy = [
        "界面从封面中汲取色彩，与形状、歌词相映，随每一首歌焕然一新。",
        "当字如潮水涌来，让心仪的音乐沁透每一片星空。",
        "音乐导入之后，封面、歌词、专辑与艺人资料自动补齐，曲库井然有序。",
    ]

    var body: some View {
        let style = PopupStyle()
        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                preview
                    .id(model.featureIndex)
                    .transition(.opacity)
            }
            .frame(height: Self.previewHeight)
            .frame(maxWidth: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: OnboardingView.innerCornerRadius, style: .continuous))
            .motionAnimation(.contentReplacement, value: model.featureIndex)
            .accessibilityHidden(true)
            .overlay(alignment: .leading) {
                if isHoveringPreview, model.featureIndex > 0 {
                    arrow("chevron.left", help: "上一项", step: -1)
                }
            }
            .overlay(alignment: .trailing) {
                if isHoveringPreview, model.featureIndex < OnboardingModel.featureCount - 1 {
                    arrow("chevron.right", help: "下一项", step: 1)
                }
            }
            .onHover { isHoveringPreview = $0 }
            .motionAnimation(.microInteraction, value: isHoveringPreview)

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(Self.titles[model.featureIndex])
                        .font(.system(size: 22, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 24)
                    pageIndicator
                }
                Text(Self.copy[model.featureIndex])
                    .font(.system(size: style.bodySize))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 12)
            .padding(.top, 16)
            .motionAnimation(.contentReplacement, value: model.featureIndex)

            Spacer(minLength: 0)
        }
        .padding([.top, .horizontal], OnboardingView.inset)
        // Each feature plays for a while and gives way to the next; the last
        // one stays until the user moves on, and so does one under the pointer.
        .task(id: AutoAdvance(featureIndex: model.featureIndex, isPaused: isHoveringPreview)) {
            guard !isHoveringPreview, model.featureIndex < OnboardingModel.featureCount - 1 else { return }
            do {
                try await Task.sleep(for: OnboardingModel.featureDuration)
            } catch {
                return
            }
            model.advanceFeature()
        }
    }

    @ViewBuilder private var preview: some View {
        switch model.featureIndex {
        case 0: OnboardingArtStyleFeature(covers: covers)
        case 1: kineticLyrics
        default: OnboardingLibraryFeature()
        }
    }

    @ViewBuilder private var kineticLyrics: some View {
        if case .loopingVideo(let name, let ext, let posterName, let posterExt) = FeatureDiscoveryCatalog.zichaoSkin.preview,
           let videoURL = Bundle.main.url(forResource: name, withExtension: ext) {
            SilentLoopingVideoView(
                videoURL: videoURL,
                posterURL: Bundle.main.url(forResource: posterName, withExtension: posterExt)
            )
        } else {
            themeStore.accentColor.opacity(0.12)
        }
    }

    private func arrow(_ symbol: String, help: String, step: Int) -> some View {
        Button {
            model.showFeature(model.featureIndex + step)
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(.primary.opacity(0.86))
                .frame(width: 32, height: 68)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .liquidGlassPill(colorScheme: colorScheme, accentColor: nil, materialStyle: .clear, isFloating: false)
        .help(help)
        .padding(.horizontal, 14)
        .transition(.opacity)
    }

    private var pageIndicator: some View {
        HStack(spacing: 0) {
            ForEach(0..<OnboardingModel.featureCount, id: \.self) { index in
                Button {
                    model.showFeature(index)
                } label: {
                    Capsule()
                        .fill(index == model.featureIndex ? themeStore.accentColor : Color.secondary.opacity(0.3))
                        .frame(width: index == model.featureIndex ? 18 : 6, height: 6)
                        .padding(.horizontal, 4)
                        .frame(height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("第 \(index + 1) 项，共 \(OnboardingModel.featureCount) 项")
                .accessibilityAddTraits(index == model.featureIndex ? .isSelected : [])
            }
        }
    }
}

// MARK: - Art style

/// A cover, and the interface taking its color.
private struct OnboardingArtStyleFeature: View {
    let covers: [OnboardingCover]

    @Environment(\.colorScheme) private var colorScheme
    @State private var colorIndex = 0

    private static let interval: Duration = .seconds(1.8)

    var body: some View {
        let cover = covers[colorIndex]
        let accent = Color(nsColor: cover.accent)

        ZStack {
            Color(nsColor: HomeAmbientPalette.ambientBaseColor(
                from: cover.accent, analysis: nil, colorScheme: colorScheme
            ))

            HStack(spacing: 24) {
                VStack(spacing: 14) {
                    ZStack {
                        OnboardingCoverView(cover: cover)
                            .id(colorIndex)
                            .transition(.opacity)
                    }
                    .frame(width: 168, height: 168)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    playbackBar(accent: accent)
                        .frame(width: 204)
                }
                lyrics(accent: accent)
            }
        }
        .motionAnimation(.backgroundTransition, value: colorIndex)
        .task {
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: Self.interval)
                } catch {
                    return
                }
                colorIndex = (colorIndex + 1) % covers.count
            }
        }
    }

    private func playbackBar(accent: Color) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "backward.fill").font(.system(size: 11))
            Image(systemName: "pause.fill").font(.system(size: 15))
            Image(systemName: "forward.fill").font(.system(size: 11))
            Capsule()
                .fill(accent.opacity(0.28))
                .frame(height: 4)
                .overlay(alignment: .leading) {
                    Capsule().fill(accent).frame(width: 44, height: 4)
                }
        }
        .foregroundStyle(accent)
        .padding(.horizontal, 16)
        .frame(height: 38)
        .background(.regularMaterial, in: Capsule())
    }

    private func lyrics(accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("让每一首歌")
                .foregroundStyle(accent)
            Text("都有自己的颜色")
                .foregroundStyle(accent.opacity(0.4))
        }
        .font(.system(size: 25, weight: .bold))
        .fixedSize()
    }
}

// MARK: - Library

/// Pieces of information gather one after another around a song.
private struct OnboardingLibraryFeature: View {
    private struct Piece {
        let symbol: String
        let title: String
        /// Where it waits before it is found, in points from its own place.
        let origin: CGSize
    }

    private static let pieces: [Piece] = [
        .init(symbol: "photo", title: "封面", origin: CGSize(width: -120, height: -60)),
        .init(symbol: "music.mic", title: "艺人", origin: CGSize(width: 0, height: -110)),
        .init(symbol: "square.stack", title: "专辑", origin: CGSize(width: 120, height: -60)),
        .init(symbol: "quote.bubble", title: "歌词", origin: CGSize(width: -120, height: 60)),
        .init(symbol: "person.crop.square", title: "艺人照片", origin: CGSize(width: 0, height: 110)),
        .init(symbol: "tag", title: "元数据", origin: CGSize(width: 120, height: 60)),
    ]
    private static let stepInterval: Duration = .milliseconds(450)
    private static let holdSteps = 4

    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.motionPolicy) private var motionPolicy
    @State private var foundCount = 0

    var body: some View {
        ZStack {
            themeStore.accentColor.opacity(0.10)

            HStack(spacing: 26) {
                song
                Grid(horizontalSpacing: 10, verticalSpacing: 10) {
                    ForEach(0..<2, id: \.self) { row in
                        GridRow {
                            ForEach(0..<3, id: \.self) { column in
                                tile(row * 3 + column)
                            }
                        }
                    }
                }
            }
        }
        .task {
            guard motionPolicy.resolving(accessibilityReduceMotion: reduceMotion) == .full else {
                foundCount = Self.pieces.count
                return
            }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: Self.stepInterval)
                } catch {
                    return
                }
                foundCount = foundCount >= Self.pieces.count + Self.holdSteps ? 0 : foundCount + 1
            }
        }
    }

    private var song: some View {
        let progress = min(1, Double(foundCount) / Double(Self.pieces.count))
        return VStack(spacing: 14) {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(themeStore.accentColor.opacity(0.18 + 0.5 * progress))
                .frame(width: 132, height: 132)
                .overlay {
                    Image(systemName: "music.note")
                        .font(.system(size: 46, weight: .medium))
                        .foregroundStyle(themeStore.accentColor.opacity(progress >= 1 ? 0 : 0.8))
                    Image(systemName: "checkmark")
                        .font(.system(size: 46, weight: .medium))
                        .foregroundStyle(themeStore.accentColor.accentForeground.opacity(progress >= 1 ? 1 : 0))
                }
            Capsule()
                .fill(themeStore.accentColor.opacity(0.18))
                .frame(width: 132, height: 5)
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(themeStore.accentColor)
                        .frame(width: 132 * progress, height: 5)
                }
        }
        .motionAnimation(.layout, value: foundCount)
    }

    private func tile(_ index: Int) -> some View {
        let piece = Self.pieces[index]
        let isFound = foundCount > index
        return VStack(spacing: 8) {
            Image(systemName: piece.symbol)
                .font(.system(size: 26, weight: .medium))
                .foregroundStyle(themeStore.accentColor)
                .frame(height: 32)
            Text(piece.title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.primary)
        }
        .frame(width: 78, height: 86)
        .background(
            themeStore.accentColor.opacity(0.14),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .opacity(isFound ? 1 : 0)
        .scaleEffect(isFound ? 1 : 0.7)
        .offset(isFound ? .zero : piece.origin)
        .motionAnimation(.layout, value: isFound)
    }
}

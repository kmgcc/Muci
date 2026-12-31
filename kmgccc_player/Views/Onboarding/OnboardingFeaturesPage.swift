//
//  OnboardingFeaturesPage.swift
//  kmgccc_player
//
//  Three features, each with a moving picture and a line of text.
//

import MotionKit
import MuciInterface
import MuciSkins
import MuciTheme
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
            Text("动态取色")
                .foregroundStyle(accent)
            Text("让界面沉浸歌曲的风格")
                .foregroundStyle(accent.opacity(0.4))
        }
        .font(.system(size: 25, weight: .bold))
        .fixedSize()
    }
}

// MARK: - Library

/// Pieces of information fly in around a song one after another. Each sets off
/// while the one before is still on its way.
private struct OnboardingLibraryFeature: View {
    private struct Piece {
        let symbol: String
        let title: String
        /// Where it flies in from, in points from its own place.
        let origin: CGSize
        /// The gaps are uneven and shorter than a flight, so the flights overlap.
        let delay: TimeInterval
    }

    private static let pieces: [Piece] = [
        .init(symbol: "photo", title: "封面", origin: CGSize(width: -90, height: -110), delay: 0),
        .init(symbol: "music.mic", title: "艺人", origin: CGSize(width: 10, height: -150), delay: 0.15),
        .init(symbol: "square.stack", title: "专辑", origin: CGSize(width: 140, height: -100), delay: 0.27),
        .init(symbol: "quote.bubble", title: "歌词", origin: CGSize(width: -90, height: 110), delay: 0.44),
        .init(symbol: "play.rectangle", title: "动态封面", origin: CGSize(width: 10, height: 150), delay: 0.55),
        .init(symbol: "tag", title: "元数据", origin: CGSize(width: 140, height: 100), delay: 0.70),
    ]
    private static let restDuration: Duration = .milliseconds(450)
    private static let holdDuration: Duration = .seconds(4.2)
    private static let flightDuration = 0.78
    private static let flightBounce = 0.12
    /// The song fills up until the last piece has landed.
    private static let songDuration = 1.4
    private static let flightScale = 1.35

    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.motionTokens) private var motionTokens
    @State private var isGathered = false

    private var policy: MotionPolicy { motionPolicy.resolving(accessibilityReduceMotion: reduceMotion) }

    var body: some View {
        ZStack {
            themeStore.accentColor.opacity(0.10)

            HStack(spacing: 26) {
                song
                Grid(horizontalSpacing: 10, verticalSpacing: 10) {
                    ForEach(0..<2, id: \.self) { row in
                        GridRow {
                            ForEach(0..<3, id: \.self) { column in
                                tile(Self.pieces[row * 3 + column])
                            }
                        }
                    }
                }
            }
        }
        .task {
            guard policy == .full else {
                isGathered = true
                return
            }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: isGathered ? Self.holdDuration : Self.restDuration)
                } catch {
                    return
                }
                isGathered.toggle()
            }
        }
    }

    /// Fast at first and slow to settle on the way in; everything leaves at once.
    private func flight(duration: TimeInterval, bounce: Double, delay: TimeInterval) -> Animation? {
        let spec = isGathered
            ? motionTokens.phaseSpec(for: .navigation, duration: duration, bounce: bounce)
            : motionTokens[.contentReplacement]
        return policy.animation(for: spec)?.delay(isGathered ? delay : 0)
    }

    private var song: some View {
        VStack(spacing: 14) {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(themeStore.accentColor.opacity(isGathered ? 0.68 : 0.18))
                .frame(width: 132, height: 132)
            Capsule()
                .fill(themeStore.accentColor.opacity(0.18))
                .frame(width: 132, height: 5)
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(themeStore.accentColor)
                        .frame(width: isGathered ? 132 : 0, height: 5)
                }
        }
        .animation(flight(duration: Self.songDuration, bounce: 0, delay: 0), value: isGathered)
    }

    private func tile(_ piece: Piece) -> some View {
        VStack(spacing: 8) {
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
        .opacity(isGathered ? 1 : 0)
        .modifier(OnboardingFigurePlacement(
            offset: isGathered ? .zero : piece.origin,
            scale: isGathered ? 1 : Self.flightScale
        ))
        .animation(flight(duration: Self.flightDuration, bounce: Self.flightBounce, delay: piece.delay), value: isGathered)
    }
}

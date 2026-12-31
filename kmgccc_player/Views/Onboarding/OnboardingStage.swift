//
//  OnboardingStage.swift
//  kmgccc_player
//
//  The panel on the left of the onboarding card: a title, and figures that
//  move in depth or in characters.
//

import MotionKit
import MuciColor
import MuciInterface
import MuciPlayer
import SwiftUI

/// What the panel shows. Each page after the features has its own, and so
/// does the upgrade of an old library.
enum OnboardingScene: Hashable {
    case sources, library, localMusic, server, appleMusic, otherPlayers, firstTrack, libraryUpgrade, libraryUpgraded

    /// The features fill the card and have no panel.
    init?(step: OnboardingModel.Step) {
        switch step {
        case .features: return nil
        case .sources: self = .sources
        case .library: self = .library
        case .localMusic: self = .localMusic
        case .server: self = .server
        case .appleMusic: self = .appleMusic
        case .otherPlayers: self = .otherPlayers
        case .firstTrack: self = .firstTrack
        }
    }

    var usesCharacters: Bool {
        switch self {
        case .sources, .library, .localMusic, .server, .libraryUpgrade, .libraryUpgraded: false
        case .appleMusic, .otherPlayers, .firstTrack: true
        }
    }

    var title: String {
        switch self {
        case .sources: "你的音乐，\n从这里开始"
        case .library: "添加\n音乐来源"
        case .localMusic: "收入\n你的音乐"
        case .server: "连接\n音乐服务器"
        case .appleMusic: "连接\n" + .appleMusicLogotype
        case .otherPlayers: "连接\n其他播放器"
        case .firstTrack: "播放你的\n第一首歌"
        case .libraryUpgrade: "升级\n你的资料库"
        case .libraryUpgraded: "你的资料库\n已升级"
        }
    }

    var tone: OnboardingBackdropPalette.Tone {
        switch self {
        case .sources: .orange
        case .library: .green
        case .localMusic: .blue
        case .server: .purple
        case .appleMusic: .red
        case .otherPlayers: .purple
        case .firstTrack: .yellow
        case .libraryUpgrade, .libraryUpgraded: .green
        }
    }
}

struct OnboardingSidePanel: View {
    let scene: OnboardingScene
    let covers: [OnboardingCover]
    let cornerRadius: CGFloat

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let fill = Color(nsColor: OnboardingBackdropPalette.color(scene.tone, for: colorScheme))
        ZStack(alignment: .bottomLeading) {
            Rectangle()
                .fill(fill)
            OnboardingStage(scene: scene, covers: covers, fill: fill)
                .id(scene)
                .transition(scene.usesCharacters ? .opacity : AnyTransition(.blurReplace))
                .accessibilityHidden(true)
            Text(scene.title)
                .font(.system(size: 28, weight: .semibold))
                .foregroundStyle(fill.accentForeground)
                .fixedSize()
                .padding(22)
                .id(scene)
                .transition(.blurReplace)
                .accessibilityLabel(scene.title.spokenLogotype)
                .accessibilityAddTraits(.isHeader)
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .allowsHitTesting(false)
        .motionAnimation(.navigation, value: scene)
    }
}

// MARK: - Placement

/// Moves, scales and turns a figure around its center in one transform.
/// `position` and `offset` round to whole pixels, which makes a slow glide
/// advance in visible steps.
struct OnboardingFigurePlacement: GeometryEffect {
    var offset: CGSize
    var scale: Double = 1
    var degrees: Double = 0

    var animatableData: AnimatablePair<CGSize.AnimatableData, AnimatablePair<Double, Double>> {
        get { AnimatablePair(offset.animatableData, AnimatablePair(scale, degrees)) }
        set {
            offset.animatableData = newValue.first
            scale = newValue.second.first
            degrees = newValue.second.second
        }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(
            CGAffineTransform(translationX: size.width / 2 + offset.width, y: size.height / 2 + offset.height)
                .rotated(by: degrees * .pi / 180)
                .scaledBy(x: scale, y: scale)
                .translatedBy(x: -size.width / 2, y: -size.height / 2)
        )
    }
}

// MARK: - Stage

/// Figures glide from one pose to the next and rest in between. The glide
/// follows the navigation spring of the motion system, slowed down.
private struct OnboardingStage: View {
    let scene: OnboardingScene
    let covers: [OnboardingCover]
    let fill: Color

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.motionTokens) private var motionTokens
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var start = Date.now

    private static let period: TimeInterval = 3.6
    private static let pace = 0.28
    private static let appleMusicNoteSize: CGFloat = 108
    private static let rippleTileSide: CGFloat = 112
    private static let rippleClearanceMargin: CGFloat = 12
    private static let appleMusicClearance = OnboardingCharacterClearance(
        shape: OnboardingAppleMusicNote().path(in: CGRect(
            x: -appleMusicNoteSize / 2, y: -appleMusicNoteSize / 2,
            width: appleMusicNoteSize, height: appleMusicNoteSize
        )),
        margin: rippleClearanceMargin
    )
    private static let tileClearance = OnboardingCharacterClearance(
        shape: RoundedRectangle(cornerRadius: rippleTileSide * 0.27, style: .continuous).path(in: CGRect(
            x: -rippleTileSide / 2, y: -rippleTileSide / 2,
            width: rippleTileSide, height: rippleTileSide
        )),
        margin: rippleClearanceMargin
    )

    var body: some View {
        let isStill = motionPolicy.resolving(accessibilityReduceMotion: reduceMotion) != .full
        TimelineView(.animation(minimumInterval: nil, paused: isStill)) { timeline in
            let time = isStill ? 0 : max(0, timeline.date.timeIntervalSince(start))
            GeometryReader { proxy in
                ZStack {
                    figures(
                        time: time, beat: isStill ? 0 : beat(at: time),
                        reveal: isStill ? 1 : min(1, time / 0.9), size: proxy.size
                    )
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
            }
        }
    }

    private func beat(at time: TimeInterval) -> Double {
        let count = (time / Self.period).rounded(.down)
        let glide = MotionSpringEvaluator(spec: motionTokens[.navigation])
            .normalizedValue(at: (time - count * Self.period) * Self.pace)
        return count + glide
    }

    @ViewBuilder private func figures(
        time: TimeInterval, beat: Double, reveal: Double, size: CGSize
    ) -> some View {
        switch scene {
        case .sources:
            orbit(count: 3, beat: beat, size: size) { index in
                let icons: [OnboardingIcon] = [
                    .symbol(MusicServers.areOffered ? "music.note.house" : "internaldrive"), .appleMusic, .symbol("play.rectangle.on.rectangle"),
                ]
                tile(icons[index], tone: [.yellow, .red, .blue][index], side: 104)
            }
        case .library:
            orbit(count: 2, beat: beat, size: size) { index in
                tile(.symbol(["folder.fill", "server.rack"][index]), tone: [.yellow, .blue][index], side: 104)
            }
        case .localMusic, .server:
            ZStack {
                tide(
                    ["music.note", "waveform", "opticaldisc", "music.quarternote.3", "music.note", "music.mic"],
                    beat: beat, size: size
                ) { symbol, depth in
                    Image(systemName: symbol)
                        .font(.system(size: 22 + 40 * depth, weight: .semibold))
                        .foregroundStyle(fill.accentForeground)
                }
            }
            .frame(width: size.width, height: size.height)
            .zIndex(0)
            tile(.symbol(scene == .server ? "server.rack" : "folder.fill"), tone: .yellow, side: 112)
                .rotationEffect(.degrees(sin(beat * .pi) * 4 - 6))
                .position(x: size.width * 0.5, y: size.height * 0.42)
                .zIndex(1)
        case .appleMusic:
            ripples(time: time, reveal: reveal, size: size, clearance: Self.appleMusicClearance) {
                OnboardingIconView(icon: .appleMusic, size: Self.appleMusicNoteSize)
                    .foregroundStyle(.black)
            }
        case .otherPlayers:
            ripples(time: time, reveal: reveal, size: size, clearance: Self.tileClearance) {
                tile(.symbol("play.rectangle.on.rectangle"), fillColor: otherPlayersTileColor, side: Self.rippleTileSide)
            }
        case .firstTrack:
            record(time: time, size: size)
        case .libraryUpgrade, .libraryUpgraded:
            ZStack {
                tide(
                    ["music.note", "text.quote", "photo", "music.note.list", "heart.fill", "clock"],
                    beat: beat, size: size
                ) { symbol, depth in
                    Image(systemName: symbol)
                        .font(.system(size: 22 + 40 * depth, weight: .semibold))
                        .foregroundStyle(fill.accentForeground)
                }
            }
            .frame(width: size.width, height: size.height)
            .zIndex(0)
            tile(.symbol("externaldrive.fill"), tone: .yellow, side: 112)
                .rotationEffect(.degrees(sin(beat * .pi) * 4 - 6))
                .position(x: size.width * 0.5, y: size.height * 0.42)
                .zIndex(1)
        }
    }

    // MARK: Arrangements

    /// Figures circle on a tilted ring. The front one is large and sharp; the
    /// others recede out of focus.
    private func orbit<Figure: View>(
        count: Int, beat: Double, size: CGSize,
        @ViewBuilder figure: @escaping (Int) -> Figure
    ) -> some View {
        ForEach(0..<count, id: \.self) { index in
            let angle = 2 * Double.pi * (Double(index) - beat) / Double(max(1, count))
            let depth = cos(angle)
            let side = sin(angle)
            let nearness = (depth + 1) / 2
            let scale = 0.56 + 0.56 * nearness
            figure(index)
                .blur(radius: 7 * (1 - nearness) / scale)
                .opacity(0.5 + 0.5 * nearness)
                .modifier(OnboardingFigurePlacement(
                    offset: CGSize(
                        width: size.width * 0.35 * side,
                        height: size.height * -0.15 + depth * 46 + side * 30
                    ),
                    scale: scale,
                    degrees: side * 9 - 4
                ))
                .zIndex(depth)
        }
    }

    /// Figures rise through the panel and leave past its top edge, each at its
    /// own distance from the plane of focus.
    private func tide<Item: Hashable, Figure: View>(
        _ items: [Item], beat: Double, size: CGSize,
        @ViewBuilder figure: @escaping (Item, Double) -> Figure
    ) -> some View {
        ForEach(items.indices, id: \.self) { index in
            let order = Double(index)
            let progress = Self.fraction(order / Double(items.count) + beat * 0.15)
            let depth = Self.fraction(order * 0.618 + 0.2)
            let lane = 0.1 + 0.8 * Self.fraction(order * 0.382 + 0.08)
            let visibility = min(1, progress * 5) * min(1, (1 - progress) * 4)
            figure(items[index], depth)
                .blur(radius: (1 - depth) * 2.2 + (1 - visibility) * 1.0)
                .opacity(visibility * (0.45 + 0.55 * depth))
                .modifier(OnboardingFigurePlacement(
                    offset: CGSize(
                        width: size.width * (lane - 0.5) + sin(beat * 0.9 + order) * 12,
                        height: size.height * (0.22 - 0.84 * progress)
                    ),
                    degrees: sin(beat * 0.8 + order * 2) * 8
                ))
                .zIndex(depth)
        }
    }

    /// Rings of characters spread from one figure.
    @ViewBuilder private func ripples<Center: View>(
        time: TimeInterval, reveal: Double, size: CGSize,
        clearance: OnboardingCharacterClearance,
        @ViewBuilder centerFigure: () -> Center
    ) -> some View {
        let center = UnitPoint(x: 0.5, y: 0.41)
        let angleDegrees = sin(time * 0.9) * 3
        OnboardingCharacterField(
            time: time, reveal: reveal, center: center,
            clearance: clearance, angle: angleDegrees * .pi / 180,
            color: fill.mix(with: fill.accentForeground, by: 0.45)
        )
        centerFigure()
            .rotationEffect(.degrees(angleDegrees))
            .position(x: size.width * center.x, y: size.height * center.y)
    }

    /// A turning cover in a large record of characters. The record sits on the
    /// panel's edge, which keeps half of it out of the picture.
    @ViewBuilder private func record(time: TimeInterval, size: CGSize) -> some View {
        let side = size.width * 1.76
        let center = CGPoint(x: size.width, y: size.height * 0.36)
        OnboardingCharacterDisc(time: time, color: fill.accentForeground)
            .frame(width: side, height: side)
            .position(center)
        OnboardingCoverView(cover: covers[0])
            .frame(width: side * 0.4, height: side * 0.4)
            .clipShape(Circle())
            .rotationEffect(.degrees(time * 20))
            .position(center)
    }

    private static func fraction(_ value: Double) -> Double {
        value - value.rounded(.down)
    }

    // MARK: Figures

    private var otherPlayersTileColor: Color {
        let lch = colorScheme == .dark
            ? OKColor.OKLCH(l: 0.85, c: 0.145, h: 94.0 / 360.0)
            : OKColor.OKLCH(l: 0.88, c: 0.135, h: 94.0 / 360.0)
        return Color(nsColor: OKColor.okLCHToNSColor(lch, alpha: 1))
    }

    /// The Apple Music tile keeps its own black and white.
    private func tile(_ icon: OnboardingIcon, tone: OnboardingBackdropPalette.Tone, side: CGFloat) -> some View {
        tile(icon, fillColor: Color(nsColor: OnboardingBackdropPalette.color(tone, for: colorScheme)), side: side)
    }

    private func tile(_ icon: OnboardingIcon, fillColor: Color, side: CGFloat) -> some View {
        let colors: (fill: Color, ink: Color) = switch icon {
        case .appleMusic: (.white, .black)
        case .symbol: (fillColor, fillColor.accentForeground)
        }
        return RoundedRectangle(cornerRadius: side * 0.27, style: .continuous)
            .fill(colors.fill)
            .frame(width: side, height: side)
            .overlay {
                OnboardingIconView(icon: icon, size: side * 0.42)
                    .foregroundStyle(colors.ink)
            }
    }
}

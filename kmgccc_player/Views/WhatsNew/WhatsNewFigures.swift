//
//  WhatsNewFigures.swift
//  kmgccc_player
//
//  The pictures of the 2.6.0 announcement. They stand still; the one about
//  colors answers to clicks.
//

import MotionKit
import MuciColor
import MuciInterface
import MuciMenuBar
import MuciTheme
import SwiftUI

private struct WhatsNewCover: View {
    let cover: OnboardingCover
    let side: CGFloat

    var body: some View {
        OnboardingCoverView(cover: cover)
            .frame(width: side, height: side)
            .clipShape(RoundedRectangle(cornerRadius: side * 0.16, style: .continuous))
    }
}

/// Play buttons and a progress bar in one color.
private struct WhatsNewPlayback: View {
    let color: Color
    let barWidth: CGFloat
    let scale: CGFloat

    var body: some View {
        VStack(spacing: 9 * scale) {
            HStack(spacing: 18 * scale) {
                Image(systemName: "backward.fill").font(.system(size: 11 * scale))
                Image(systemName: "play.fill").font(.system(size: 17 * scale))
                Image(systemName: "forward.fill").font(.system(size: 11 * scale))
            }
            .foregroundStyle(color)
            Capsule()
                .fill(color.opacity(0.24))
                .frame(width: barWidth, height: 4 * scale)
                .overlay(alignment: .leading) {
                    Capsule().fill(color).frame(width: barWidth * 0.58)
                }
        }
    }
}

// MARK: - Speed

/// How long the old and the new library take for the same work.
///
/// Measured with `Tools/LibraryBenchmark/bench.py` in the App itself, on one
/// M3 Mac with the same 1,000 songs: the old library on 2026-12-06, the new
/// one on 2026-12-23.
struct WhatsNewSpeedFigure: View {
    private struct Comparison {
        let title: String
        let gain: String
        let old: (label: String, value: Double)
        let new: (label: String, value: Double)
    }

    @Environment(\.colorScheme) private var colorScheme

    /// Green reads as “better” whatever the accent is; darker on a light card.
    private var gainColor: Color {
        colorScheme == .dark ? .green : .green.mix(with: .black, by: 0.25)
    }

    private static let comparisons = [
        Comparison(title: "批量导入千首歌曲", gain: "10 倍", old: ("73 秒", 72.7), new: ("7 秒", 7.3)),
        Comparison(title: "新增歌曲后的显示速度", gain: "40 倍", old: ("150 秒", 150), new: ("4 秒", 3.7)),
    ]
    private static let barWidth: CGFloat = 218
    private static let barHeight: CGFloat = 7

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            ForEach(Self.comparisons, id: \.title) { row($0) }
            Text("数据来自同一台 Mac、同一批歌曲的对比实测。")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
        }
    }

    private func row(_ comparison: Comparison) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(comparison.title)
                    .font(.system(size: 12, weight: .medium))
                Spacer(minLength: 8)
                Text("约")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text(comparison.gain)
                    .font(.system(size: 20, weight: .bold, design: .rounded))
                    .foregroundStyle(gainColor)
                Text("提速")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            bar("旧 \(comparison.old.label)", share: 1, color: .secondary.opacity(0.35))
            bar(
                "新 \(comparison.new.label)", share: comparison.new.value / comparison.old.value,
                color: gainColor
            )
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "\(comparison.title)，旧资料库 \(comparison.old.label)，新资料库 \(comparison.new.label)，约 \(comparison.gain)提速"
        )
    }

    private func bar(_ label: String, share: Double, color: Color) -> some View {
        HStack(spacing: 8) {
            Capsule()
                .fill(color)
                // Below this width a bar could no longer be seen.
                .frame(width: max(Self.barHeight, Self.barWidth * share), height: Self.barHeight)
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Accent color

/// Covers to pick from, and playback controls in the accent the App takes from
/// the picked one.
struct WhatsNewAccentFigure: View {
    let covers: [OnboardingCover]

    @Environment(\.colorScheme) private var colorScheme
    @State private var picked = 0
    @State private var accents: [(dark: NSColor, light: NSColor)] = []

    private static let side: CGFloat = 38

    var body: some View {
        HStack(spacing: 6) {
            ForEach(covers.indices, id: \.self) { index in
                Button { picked = index } label: {
                    WhatsNewCover(cover: covers[index], side: Self.side)
                        .opacity(index == picked ? 1 : 0.7)
                        .scaleEffect(index == picked ? 1 : 0.86)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("示例封面 \(index + 1)")
                .accessibilityAddTraits(index == picked ? .isSelected : [])
            }
            Spacer(minLength: 10)
            WhatsNewPlayback(color: accent, barWidth: 56, scale: 0.8)
                .accessibilityHidden(true)
        }
        .motionAnimation(.control, value: picked)
        .task(id: covers.contains { $0.image == nil }) { await readAccents() }
    }

    private var accent: Color {
        guard accents.indices.contains(picked) else { return Color(nsColor: covers[picked].accent) }
        return Color(nsColor: colorScheme == .dark ? accents[picked].dark : accents[picked].light)
    }

    /// Uses the App's own analysis, so the demo is what a real cover would do.
    private func readAccents() async {
        let images = covers.compactMap { $0.image?.cgImage(forProposedRect: nil, context: nil, hints: nil) }
        guard images.count == covers.count else { return }
        let analyses = await Task.detached(priority: .userInitiated) {
            images.map { ArtworkColorExtractor.analyze(from: $0) }
        }.value
        accents = zip(covers, analyses).map { cover, analysis in
            analysis.map(AccentColorPolicy.productionAccents) ?? (cover.accent, cover.accent)
        }
    }
}

// MARK: - Menu bar

/// The App's mark in the menu bar, and the player that opens under it.
struct WhatsNewMenuBarFigure: View {
    let covers: [OnboardingCover]

    @EnvironmentObject private var themeStore: ThemeStore

    var body: some View {
        VStack(spacing: 7) {
            WhatsNewWordmark()
                .fill(themeStore.accentColor.accentForeground)
                .frame(width: 11 * MuciMenuBarWordmarkGeometry.aspectRatio, height: 11)
                .padding(.horizontal, 13)
                .frame(height: 23)
                .background(themeStore.accentColor, in: Capsule())
            HStack(spacing: 12) {
                WhatsNewCover(cover: covers[1 % covers.count], side: 44)
                WhatsNewPlayback(color: themeStore.accentColor, barWidth: 74, scale: 0.8)
            }
            .padding(10)
            .background(
                themeStore.accentColor.opacity(0.12),
                in: RoundedRectangle(cornerRadius: 13, style: .continuous)
            )
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The same dots the menu bar item draws by default.
private struct WhatsNewWordmark: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        let scale = rect.height / MuciMenuBarWordmarkGeometry.viewBoxHeight
        return Path { path in
            for dot in MuciMenuBarWordmarkGeometry.dots {
                path.addEllipse(in: CGRect(
                    x: rect.minX + (dot.cx - dot.rx) * scale, y: rect.minY + (dot.cy - dot.ry) * scale,
                    width: dot.rx * 2 * scale, height: dot.ry * 2 * scale
                ))
            }
        }
    }
}

// MARK: - Backup

struct WhatsNewBackupFigure: View {
    @EnvironmentObject private var themeStore: ThemeStore

    var body: some View {
        Image(systemName: "externaldrive.badge.timemachine")
            .font(.system(size: 50, weight: .light))
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(themeStore.accentColor)
            .frame(width: 84)
            .accessibilityHidden(true)
    }
}

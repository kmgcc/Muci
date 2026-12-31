//
//  MenuBarPositionGuideCard.swift
//  myPlayer2
//
//  Minimalist vector macOS menu bar placement guide shown below menu bar display
//  settings when dynamic-width song titles or live lyrics are enabled. Syncs with
//  the user's active identifier style/color mode and uses strictly two ThemeStore
//  color roles (accent + complementary contrast) over neutral tones.
//

import MotionKit
import MuciInterface
import MuciMenuBar
import MuciModels
import MuciTheme
import SwiftUI

struct MenuBarPositionGuideCard: View {
    let displayMode: AppSettings.MenuBarDisplayMode
    let iconStyle: AppSettings.MenuBarIconStyle
    let nymphaeaStyle: AppSettings.MenuBarNymphaeaStyle
    let nymphaeaColorMode: AppSettings.MenuBarNymphaeaColorMode
    let wordmarkColorMode: AppSettings.MenuBarNymphaeaColorMode
    let capsuleBackgroundEnabled: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.motionTokens) private var motionTokens
    @EnvironmentObject private var themeStore: ThemeStore

    private enum DemoPhase: Int, Equatable {
        case rightMuci = 0
        case rightWhereWordsFail = 1
        case approachWithCommand = 2
        case draggingToLeft = 3
        case leftMuci = 4
        case leftWhereWordsFail = 5
        case leftMusicSpeaks = 6
    }

    private enum ArrowStage: Int, Equatable {
        case readyRight = 0
        case flyingLeft = 1
    }

    @State private var phase: DemoPhase = .rightMuci
    @State private var arrowStage: ArrowStage = .readyRight
    @State private var isArrowVisible: Bool = false

    private var effectivePhase: DemoPhase {
        motionPolicy == .disabled ? .leftMusicSpeaks : phase
    }

    private var accentColor: Color {
        themeStore.accentColor
    }

    /// Complementary contrasting color role derived from Muci's OKLCH theme palette.
    private var contrastColor: Color {
        let pair = themeStore.categoricalColors(count: 2)
        return pair.count > 1 ? pair[1] : themeStore.accentColor
    }

    private var brandVermilion: Color {
        Color(nsColor: MuciNymphaeaMarkGeometry.vermilionColor)
    }

    private var isMuciOnLeft: Bool {
        switch effectivePhase {
        case .rightMuci, .rightWhereWordsFail, .approachWithCommand:
            return false
        case .draggingToLeft, .leftMuci, .leftWhereWordsFail, .leftMusicSpeaks:
            return true
        }
    }

    private var isPushingNeighbors: Bool {
        effectivePhase == .rightWhereWordsFail
    }

    private var isDragging: Bool {
        effectivePhase == .draggingToLeft
    }

    private var isCommandPressed: Bool {
        effectivePhase == .approachWithCommand || effectivePhase == .draggingToLeft
    }

    private var isCursorVisible: Bool {
        effectivePhase == .approachWithCommand
            || effectivePhase == .draggingToLeft
            || effectivePhase == .leftMuci
    }

    private var sampleText: String {
        switch effectivePhase {
        case .rightMuci, .leftMuci:
            return "Muci"
        case .rightWhereWordsFail, .leftWhereWordsFail:
            return "Where words fail,"
        case .approachWithCommand, .draggingToLeft, .leftMusicSpeaks:
            return "music speaks."
        }
    }

    private var muciPillWidth: CGFloat {
        switch effectivePhase {
        case .rightMuci, .leftMuci:
            return 84
        case .rightWhereWordsFail, .leftWhereWordsFail:
            return 164
        case .approachWithCommand, .draggingToLeft, .leftMusicSpeaks:
            return 138
        }
    }

    /// Deliberate, unhurried drag curve so the user can clearly follow the gesture.
    private var dragTravelSpec: MotionSpec {
        motionTokens.phaseSpec(for: .layout, duration: 1.05, bounce: 0.04)
    }

    /// Slightly brisker spring when Muci width changes or neighbors shift out of the way.
    private var neighborShiftSpec: MotionSpec {
        motionTokens.phaseSpec(for: .layout, duration: 0.62, bounce: 0.06)
    }

    /// Long, sweeping nonlinear glide for the directional arrow crossing the whole stage.
    private var arrowSweepSpec: MotionSpec {
        motionTokens.phaseSpec(for: .navigation, duration: 1.25, bounce: 0.0)
    }

    private var arrowFadeSpec: MotionSpec {
        motionTokens.phaseSpec(for: .control, duration: 0.24, bounce: 0.0)
    }

    private var cursorMotionSpec: MotionSpec {
        isDragging ? dragTravelSpec : motionTokens.phaseSpec(for: .control, duration: 0.42, bounce: 0.04)
    }

    private var muciPositionSpec: MotionSpec {
        isDragging ? dragTravelSpec : neighborShiftSpec
    }

    private var guidanceActionLine: String {
        "按住 ⌘ 将 Muci 拖到菜单栏最左侧。"
    }

    private var guidanceReasonLine: String {
        switch displayMode {
        case .songTitle:
            return "歌名长度会随切歌变化，建议靠左放置，以让右侧元素保持原位。"
        case .lyrics, .iconOnly:
            return "歌词长度会随播放变化，建议靠左放置，以让右侧元素保持原位。"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            desktopMenuBarStage
                .frame(height: 108)
                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(guidanceActionLine)
                    .settingsDescriptionStyle()

                Text(guidanceReasonLine)
                    .settingsDescriptionStyle()
            }
        }
        .task(id: motionPolicy) {
            guard motionPolicy != .disabled else {
                phase = .leftMusicSpeaks
                arrowStage = .readyRight
                isArrowVisible = false
                return
            }
            await runDemoLoop()
        }
    }

    // MARK: - Scaled-Up Minimalist Neutral macOS Menu Bar Stage

    private var desktopMenuBarStage: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let barHeight: CGFloat = 38
            let barMidY: CGFloat = barHeight * 0.5
            let layout = StageLayout(
                stageWidth: width,
                muciWidth: muciPillWidth,
                isMuciOnLeft: isMuciOnLeft
            )

            ZStack(alignment: .topLeading) {
                // Pure neutral stage canvas.
                Rectangle()
                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.045 : 0.035))

                // Enlarged neutral macOS menu bar strip across the top.
                VStack(spacing: 0) {
                    Rectangle()
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.06))
                        .frame(height: barHeight)
                    Rectangle()
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.09))
                        .frame(height: 0.5)
                }

                // Soft contrast-role highlight pill behind the 3 neighboring icons
                // whenever Muci expands on the right and pushes them aside.
                Capsule()
                    .fill(contrastColor.opacity(isPushingNeighbors ? (colorScheme == .dark ? 0.22 : 0.18) : 0))
                    .frame(width: layout.neighborsGroupWidth + 16, height: 28)
                    .position(x: layout.neighborsGroupCenterX, y: barMidY)
                    .motionAnimation(muciPositionSpec, value: layout.neighborsGroupCenterX)
                    .motionAnimation(.control, value: isPushingNeighbors)

                // Neighboring reorderable status items (contrast role when pushed, neutral otherwise).
                neighborStatusIcon("moon.fill", size: 13)
                    .position(x: layout.focusCenterX, y: barMidY)
                    .motionAnimation(muciPositionSpec, value: layout.focusCenterX)

                neighborStatusIcon("icloud", size: 14)
                    .position(x: layout.cloudCenterX, y: barMidY)
                    .motionAnimation(muciPositionSpec, value: layout.cloudCenterX)

                neighborStatusIcon("wifi", size: 13.5)
                    .position(x: layout.wifiCenterX, y: barMidY)
                    .motionAnimation(muciPositionSpec, value: layout.wifiCenterX)

                // Pinned neutral far-right macOS system items.
                simulatedBatteryGlyph
                    .position(x: layout.batteryCenterX, y: barMidY)

                simulatedControlCenterGlyph
                    .position(x: layout.controlCenterX, y: barMidY)

                Text("21:14")
                    .font(.system(size: 13, weight: .medium).monospacedDigit())
                    .foregroundStyle(neutralInk.opacity(0.70))
                    .position(x: layout.clockCenterX, y: barMidY)

                // Hero: simulated Muci menu bar item synced with active icon style.
                simulatedMuciItem
                    .frame(width: muciPillWidth, height: 28)
                    .scaleEffect(isDragging ? 1.04 : 1.0)
                    .position(
                        x: layout.muciCenterX,
                        y: isDragging ? barMidY + 2.5 : barMidY
                    )
                    .motionAnimation(muciPositionSpec, value: layout.muciCenterX)
                    .motionAnimation(neighborShiftSpec, value: muciPillWidth)
                    .motionAnimation(.control, value: isDragging)

                // Full-width sweeping directional arrow: glides in from past the right edge
                // all the way across and out past the left edge, fading in and out at
                // brisk non-zero velocity via MotionKit.
                dynamicDashedArrowGlyph
                    .frame(width: 78, height: 12)
                    .opacity(effectiveArrowOpacity)
                    .position(
                        x: arrowCenterX(stageWidth: width),
                        y: 57
                    )
                    .motionAnimation(arrowSweepSpec, value: arrowStage)
                    .motionAnimation(arrowFadeSpec, value: isArrowVisible)

                // Compact Command keycap cue following the Muci menu bar item.
                let cueX = min(max(62, layout.muciCenterX), max(62, width - 62))
                HStack(spacing: 6) {
                    Text("⌘")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(isCommandPressed ? accentColor : neutralInk.opacity(0.55))
                        .frame(width: 24, height: 21)
                        .background {
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(
                                    isCommandPressed
                                        ? accentColor.opacity(colorScheme == .dark ? 0.24 : 0.16)
                                        : Color.primary.opacity(0.07)
                                )
                        }
                        .scaleEffect(isCommandPressed ? 0.92 : 1.0)

                    Text("拖动至最左")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(isCommandPressed ? accentColor : neutralInk.opacity(0.52))
                }
                .position(x: cueX, y: 84)
                .motionAnimation(muciPositionSpec, value: cueX)
                .motionAnimation(.control, value: isCommandPressed)

                // Crisp neutral macOS pointer arrow.
                macPointerArrow
                    .frame(width: 16, height: 21)
                    .scaleEffect(isDragging ? 0.94 : 1.0)
                    .opacity(isCursorVisible ? 1 : 0)
                    .position(
                        x: cursorX(for: layout),
                        y: cursorY
                    )
                    .motionAnimation(cursorMotionSpec, value: effectivePhase)
            }
        }
    }

    private var neutralInk: Color {
        Color.primary
    }

    private var effectiveArrowOpacity: Double {
        if motionPolicy == .disabled {
            return 0.72
        }
        return isArrowVisible ? 1 : 0
    }

    private func arrowCenterX(stageWidth: CGFloat) -> CGFloat {
        if motionPolicy == .disabled {
            return stageWidth * 0.5
        }
        switch arrowStage {
        case .readyRight:
            // Starts outside the right edge of the stage so it enters already at speed.
            return stageWidth + 46
        case .flyingLeft:
            // Flies all the way past the left edge so it exits with full leftward momentum.
            return -46
        }
    }

    private func neighborStatusIcon(_ systemName: String, size: CGFloat) -> some View {
        Image(systemName: systemName)
            .font(.system(size: size, weight: .medium))
            .foregroundStyle(
                isPushingNeighbors ? contrastColor : neutralInk.opacity(0.62)
            )
            .motionAnimation(.control, value: isPushingNeighbors)
    }

    /// Vector macOS battery status icon (pure filled paths, neutral ink).
    private var simulatedBatteryGlyph: some View {
        Canvas { context, _ in
            let ink = neutralInk.opacity(0.64)
            let bodyRect = CGRect(x: 0.5, y: 1.5, width: 22.0, height: 11.5)
            let outer = Path(roundedRect: bodyRect, cornerRadius: 3.0)
            let innerCut = Path(roundedRect: bodyRect.insetBy(dx: 1.35, dy: 1.35), cornerRadius: 1.9)
            var shell = Path()
            shell.addPath(outer)
            shell.addPath(innerCut)
            context.fill(shell, with: .color(ink), style: FillStyle(eoFill: true))

            let chargeRect = CGRect(x: 3.0, y: 3.8, width: 13.4, height: 6.9)
            context.fill(Path(roundedRect: chargeRect, cornerRadius: 1.3), with: .color(ink))

            let nubRect = CGRect(x: 23.6, y: 5.0, width: 1.9, height: 4.5)
            context.fill(Path(roundedRect: nubRect, cornerRadius: 0.9), with: .color(ink.opacity(0.70)))
        }
        .frame(width: 26, height: 15)
    }

    /// Vector macOS Control Center dual-toggle glyph (pure filled paths, neutral ink).
    private var simulatedControlCenterGlyph: some View {
        Canvas { context, _ in
            let ink = neutralInk.opacity(0.64)
            let topTrack = CGRect(x: 0.5, y: 0.5, width: 14, height: 6.0)
            context.fill(Path(roundedRect: topTrack, cornerRadius: 3.0), with: .color(ink.opacity(0.38)))
            context.fill(Path(ellipseIn: CGRect(x: 1.0, y: 1.0, width: 5.0, height: 5.0)), with: .color(ink))

            let bottomTrack = CGRect(x: 0.5, y: 8.5, width: 14, height: 6.0)
            context.fill(Path(roundedRect: bottomTrack, cornerRadius: 3.0), with: .color(ink.opacity(0.38)))
            context.fill(Path(ellipseIn: CGRect(x: 9.0, y: 9.0, width: 5.0, height: 5.0)), with: .color(ink))
        }
        .frame(width: 15, height: 15)
    }

    private var simulatedMuciItem: some View {
        HStack(spacing: 6) {
            if iconStyle != .hidden {
                simulatedMuciIcon
                    .frame(width: 20, height: 15)
            }

            Text(sampleText)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(isDragging ? accentColor : neutralInk.opacity(0.92))
                .lineLimit(1)
                .truncationMode(.tail)
                .contentTransition(.opacity)
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background {
            Capsule()
                .fill(muciPillFill)
        }
    }

    private var muciPillFill: Color {
        if isDragging {
            return accentColor.opacity(colorScheme == .dark ? 0.28 : 0.22)
        }
        if capsuleBackgroundEnabled {
            return accentColor.opacity(colorScheme == .dark ? 0.20 : 0.15)
        }
        return accentColor.opacity(colorScheme == .dark ? 0.16 : 0.12)
    }

    @ViewBuilder
    private var simulatedMuciIcon: some View {
        switch iconStyle {
        case .hidden:
            EmptyView()
        case .spectrum:
            HStack(alignment: .center, spacing: 1.5) {
                ForEach(Array([5.5, 11.0, 8.0, 13.0, 8.5, 5.0].enumerated()), id: \.offset) { _, barH in
                    Capsule()
                        .fill(accentColor)
                        .frame(width: 2.0, height: barH)
                }
            }
        case .wordmark:
            Canvas { context, size in
                let rect = CGRect(origin: .zero, size: size)
                for (index, dot) in MuciMenuBarWordmarkGeometry.dots.enumerated() {
                    let dotRect = MuciMenuBarWordmarkGeometry.dotRect(for: dot, in: rect)
                    let color = (wordmarkColorMode == .dualTone && index == MuciMenuBarWordmarkGeometry.accentDotIndex)
                        ? brandVermilion
                        : accentColor
                    context.fill(Path(ellipseIn: dotRect), with: .color(color))
                }
            }
        case .nymphaea:
            Canvas { context, size in
                let viewBox = nymphaeaStyle == .line
                    ? MuciNymphaeaMarkGeometry.lineViewBox
                    : MuciNymphaeaMarkGeometry.fillViewBox
                let side = min(size.width, size.height)
                let scale = side / viewBox.width
                let offsetX = (size.width - side) * 0.5 - viewBox.minX * scale
                let offsetY = (size.height - side) * 0.5 - viewBox.minY * scale
                let transform = CGAffineTransform(translationX: offsetX, y: offsetY)
                    .scaledBy(x: scale, y: scale)

                let leafPath = Path(MuciNymphaeaMarkGeometry.buildLeafPath()).applying(transform)
                if nymphaeaStyle == .line {
                    let outline = leafPath.strokedPath(
                        StrokeStyle(
                            lineWidth: MuciNymphaeaMarkGeometry.lineStrokeWidth * scale,
                            lineCap: .round,
                            lineJoin: .round
                        )
                    )
                    context.fill(outline, with: .color(accentColor))
                } else {
                    context.fill(leafPath, with: .color(accentColor))
                }

                let dotCenter = nymphaeaStyle == .line
                    ? MuciNymphaeaMarkGeometry.lineDotCenter
                    : MuciNymphaeaMarkGeometry.fillDotCenter
                let dotRadius = nymphaeaStyle == .line
                    ? MuciNymphaeaMarkGeometry.lineDotRadius
                    : MuciNymphaeaMarkGeometry.fillDotRadius
                let scaledCenter = dotCenter.applying(transform)
                let r = dotRadius * scale
                let dotRect = CGRect(x: scaledCenter.x - r, y: scaledCenter.y - r, width: r * 2, height: r * 2)
                let dotColor = nymphaeaColorMode == .dualTone ? brandVermilion : accentColor
                context.fill(Path(ellipseIn: dotRect), with: .color(dotColor))
            }
        }
    }

    /// Directional leftward dashed arrow with progressive tail falloff for crisp momentum.
    private var dynamicDashedArrowGlyph: some View {
        Canvas { context, size in
            let midY = size.height * 0.5

            var head = Path()
            head.move(to: CGPoint(x: 1.5, y: midY))
            head.addLine(to: CGPoint(x: 9.5, y: midY - 4.4))
            head.addLine(to: CGPoint(x: 9.5, y: midY + 4.4))
            head.closeSubpath()
            context.fill(head, with: .color(accentColor.opacity(0.95)))

            let dashSpecs: [(x: CGFloat, w: CGFloat, alpha: Double)] = [
                (13.0, 9.5, 0.90),
                (26.5, 9.0, 0.74),
                (39.5, 8.5, 0.56),
                (52.0, 7.5, 0.38),
                (63.5, 6.5, 0.22),
                (73.0, 4.5, 0.10),
            ]
            for dash in dashSpecs {
                let rect = CGRect(x: dash.x, y: midY - 1.0, width: dash.w, height: 2.0)
                context.fill(
                    Path(roundedRect: rect, cornerRadius: 1.0),
                    with: .color(accentColor.opacity(dash.alpha))
                )
            }
        }
    }

    /// Vector macOS pointer arrow (pure filled white outline + dark neutral core).
    private var macPointerArrow: some View {
        Canvas { context, size in
            let sx = size.width / 14.0
            let sy = size.height / 18.0

            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: x * sx, y: y * sy)
            }

            var outer = Path()
            outer.move(to: pt(1.0, 0.6))
            outer.addLine(to: pt(1.0, 15.2))
            outer.addLine(to: pt(4.6, 11.8))
            outer.addLine(to: pt(7.2, 17.0))
            outer.addLine(to: pt(9.8, 15.8))
            outer.addLine(to: pt(7.2, 10.6))
            outer.addLine(to: pt(12.2, 10.6))
            outer.closeSubpath()
            context.fill(outer, with: .color(.white))

            var inner = Path()
            inner.move(to: pt(2.1, 2.7))
            inner.addLine(to: pt(2.1, 13.0))
            inner.addLine(to: pt(4.9, 10.3))
            inner.addLine(to: pt(7.5, 15.5))
            inner.addLine(to: pt(8.6, 15.0))
            inner.addLine(to: pt(6.0, 9.7))
            inner.addLine(to: pt(9.9, 9.7))
            inner.closeSubpath()
            context.fill(inner, with: .color(Color(white: 0.10)))
        }
    }

    // MARK: - Cursor & Stage Geometry

    private func cursorX(for layout: StageLayout) -> CGFloat {
        switch effectivePhase {
        case .rightMuci, .rightWhereWordsFail:
            return layout.muciCenterX + 20
        case .approachWithCommand, .draggingToLeft:
            return layout.muciCenterX + 5
        case .leftMuci, .leftWhereWordsFail, .leftMusicSpeaks:
            return layout.muciCenterX + 14
        }
    }

    private var cursorY: CGFloat {
        switch effectivePhase {
        case .rightMuci, .rightWhereWordsFail:
            return 58
        case .approachWithCommand:
            return 28
        case .draggingToLeft:
            return 30
        case .leftMuci:
            return 42
        case .leftWhereWordsFail, .leftMusicSpeaks:
            return 58
        }
    }

    private struct StageLayout {
        let clockCenterX: CGFloat
        let controlCenterX: CGFloat
        let batteryCenterX: CGFloat
        let wifiCenterX: CGFloat
        let cloudCenterX: CGFloat
        let focusCenterX: CGFloat
        let neighborsGroupCenterX: CGFloat
        let neighborsGroupWidth: CGFloat
        let muciCenterX: CGFloat

        init(stageWidth: CGFloat, muciWidth: CGFloat, isMuciOnLeft: Bool) {
            let rightEdge = stageWidth - 14

            let clockW: CGFloat = 42
            self.clockCenterX = rightEdge - clockW * 0.5
            let controlW: CGFloat = 16
            self.controlCenterX = clockCenterX - clockW * 0.5 - 12 - controlW * 0.5
            let batteryW: CGFloat = 26
            self.batteryCenterX = controlCenterX - controlW * 0.5 - 14 - batteryW * 0.5

            let beforeBatteryRight = batteryCenterX - batteryW * 0.5 - 14
            let wifiW: CGFloat = 18
            let cloudW: CGFloat = 20
            let focusW: CGFloat = 16
            let iconGap: CGFloat = 13
            let groupW = wifiW + cloudW + focusW + iconGap * 2
            self.neighborsGroupWidth = groupW

            if isMuciOnLeft {
                self.wifiCenterX = beforeBatteryRight - wifiW * 0.5
                self.cloudCenterX = wifiCenterX - wifiW * 0.5 - iconGap - cloudW * 0.5
                self.focusCenterX = cloudCenterX - cloudW * 0.5 - iconGap - focusW * 0.5
                self.muciCenterX = focusCenterX - focusW * 0.5 - 16 - muciWidth * 0.5
            } else {
                self.muciCenterX = beforeBatteryRight - muciWidth * 0.5
                let leftOfMuci = muciCenterX - muciWidth * 0.5 - 14
                self.wifiCenterX = leftOfMuci - wifiW * 0.5
                self.cloudCenterX = wifiCenterX - wifiW * 0.5 - iconGap - cloudW * 0.5
                self.focusCenterX = cloudCenterX - cloudW * 0.5 - iconGap - focusW * 0.5
            }

            let groupLeft = focusCenterX - focusW * 0.5
            let groupRight = wifiCenterX + wifiW * 0.5
            self.neighborsGroupCenterX = (groupLeft + groupRight) * 0.5
        }
    }

    // MARK: - Looping Phase Driver (Varied Rhythms + Slow Drag + Full-Width Arrow Glide)

    private func runDemoLoop() async {
        while !Task.isCancelled {
            // 1. Brief opening beat on the right ("Muci")
            isArrowVisible = false
            arrowStage = .readyRight
            phase = .rightMuci
            try? await Task.sleep(nanoseconds: 750_000_000)
            guard !Task.isCancelled else { return }

            // 2. Expands to "Where words fail," -> lingers so the pushed neighbor icons stand out
            phase = .rightWhereWordsFail
            try? await Task.sleep(nanoseconds: 1_750_000_000)
            guard !Task.isCancelled else { return }

            // 3. Pointer glides onto Muci and presses Command
            phase = .approachWithCommand
            try? await Task.sleep(nanoseconds: 620_000_000)
            guard !Task.isCancelled else { return }

            // 4. Slow deliberate drag to the far left + long full-width arrow sweep
            phase = .draggingToLeft
            arrowStage = .flyingLeft
            // Fade in once the arrow has already picked up brisk leftward velocity
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            isArrowVisible = true

            // Keep visible across the sweep, then fade out while still moving fast toward the left edge
            try? await Task.sleep(nanoseconds: 580_000_000)
            guard !Task.isCancelled else { return }
            isArrowVisible = false

            // Let the slower drag finish settling gracefully
            try? await Task.sleep(nanoseconds: 850_000_000)
            guard !Task.isCancelled else { return }

            // 5. Settled at far left ("Muci"); silently reset hidden arrow outside right edge
            arrowStage = .readyRight
            phase = .leftMuci
            try? await Task.sleep(nanoseconds: 850_000_000)
            guard !Task.isCancelled else { return }

            // 6. Expands on far left ("Where words fail,") -> right icons stay completely still
            phase = .leftWhereWordsFail
            try? await Task.sleep(nanoseconds: 1_850_000_000)
            guard !Task.isCancelled else { return }

            // 7. Switches to "music speaks." -> right icons stay completely still
            phase = .leftMusicSpeaks
            try? await Task.sleep(nanoseconds: 1_250_000_000)
        }
    }
}

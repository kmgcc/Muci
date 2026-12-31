//
//  MenuBarNymphaeaMarkView.swift
//  myPlayer2
//
//  Small-size optical Nymphaea (water lily leaf + accent dot) brand mark
//  for the macOS menu bar. Geometry matches the distilled small-size SVGs:
//  - muci-mark-line-small.svg / muci-mark-line-small-red.svg
//  - muci-mark-fill-small.svg / muci-mark-fill-small-red.svg
//  Adapts foreground polarity automatically via NSColor.labelColor.
//  The dot is a layer of its own: while music plays it changes brightness in fixed steps,
//  which touches only its opacity and never redraws the menu bar item.
//

import AppKit
import CoreGraphics
import Foundation
import MuciModels
import QuartzCore

public nonisolated enum MuciNymphaeaMarkGeometry {
    public static let lineViewBox = CGRect(x: 8, y: 16, width: 236, height: 236)
    public static let fillViewBox = CGRect(x: 14, y: 22, width: 224, height: 224)
    public static let lineStrokeWidth: CGFloat = 17

    public static let lineDotCenter = CGPoint(x: 200, y: 54)
    public static let lineDotRadius: CGFloat = 22

    public static let fillDotCenter = CGPoint(x: 198, y: 55)
    public static let fillDotRadius: CGFloat = 21

    /// Warm vermilion accent matching `#D65845` (small-size optical tune).
    public static let vermilionColor = NSColor(
        srgbRed: 0xD6 / 255.0,
        green: 0x58 / 255.0,
        blue: 0x45 / 255.0,
        alpha: 1.0
    )

    /// Small-size optical water lily leaf path with slightly opened notch.
    public static func buildLeafPath() -> CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 136.5, y: 40))
        path.addCurve(
            to: CGPoint(x: 64, y: 204.5),
            control1: CGPoint(x: 53.5, y: 40),
            control2: CGPoint(x: -10, y: 141)
        )
        path.addCurve(
            to: CGPoint(x: 217, y: 106.5),
            control1: CGPoint(x: 138, y: 268),
            control2: CGPoint(x: 236, y: 208.5)
        )
        path.addCurve(
            to: CGPoint(x: 208.8, y: 96.2),
            control1: CGPoint(x: 216, y: 101.2),
            control2: CGPoint(x: 213.2, y: 96.5)
        )
        path.addCurve(
            to: CGPoint(x: 129.5, y: 130.8),
            control1: CGPoint(x: 187.5, y: 94.8),
            control2: CGPoint(x: 145, y: 117.5)
        )
        path.addCurve(
            to: CGPoint(x: 152.2, y: 58.2),
            control1: CGPoint(x: 147.8, y: 107.8),
            control2: CGPoint(x: 154.5, y: 78.5)
        )
        path.addCurve(
            to: CGPoint(x: 136.5, y: 40),
            control1: CGPoint(x: 151.1, y: 48.8),
            control2: CGPoint(x: 146.8, y: 40)
        )
        path.closeSubpath()
        return path
    }
}

@MainActor
public final class MenuBarNymphaeaMarkView: NSView {
    static let markSize: CGFloat = 17.0

    private var style: AppSettings.MenuBarNymphaeaStyle = .line
    private var colorMode: AppSettings.MenuBarNymphaeaColorMode = .dualTone
    private let cachedLeafPath: CGPath = MuciNymphaeaMarkGeometry.buildLeafPath()
    private let audio = MenuBarAudioListener()
    private var dotEffect: AppSettings.MenuBarNymphaeaDotEffect = .breathing
    private var breathTask: Task<Void, Never>?
    private let dotLayer = CALayer()
    private var beatLight = MenuBarBeatLight()
    private var lastLevelsUptime: TimeInterval = 0

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        dotLayer.actions = ["opacity": NSNull(), "backgroundColor": NSNull(), "bounds": NSNull(), "position": NSNull()]
        layer?.addSublayer(dotLayer)
        audio.onLevels = { [weak self] in self?.followBeat(levels: $0) }
        audio.onLiveChanged = { [weak self] in self?.restartBeat(isLive: $0) }
    }

    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override var isFlipped: Bool { true }

    public override func hitTest(_ point: NSPoint) -> NSView? { nil }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
        updateDot()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        audio.isInWindow = window != nil
        updateEffect()
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateDot()
    }

    // MARK: - Dot Effect

    public var conditions = MenuBarAudioListener.Conditions() {
        didSet { if conditions != oldValue { updateEffect() } }
    }

    /// Without a running effect the dot stays fully lit, as in the plain mark.
    private func updateEffect() {
        var audioConditions = conditions
        audioConditions.isEnabled = conditions.isEnabled && dotEffect == .audio
        audio.conditions = audioConditions

        let breathes = dotEffect == .breathing && conditions.isEnabled && conditions.isVisible
            && conditions.isPlaying && window != nil
        if breathes, breathTask == nil {
            breathTask = Task { @MainActor [weak self] in
                while true {
                    for (step, duration) in MenuBarDotLight.breath {
                        guard !Task.isCancelled, let self else { return }
                        self.show(step: step)
                        try? await Task.sleep(for: .seconds(duration))
                    }
                }
            }
        } else if !breathes, let breathTask {
            breathTask.cancel()
            self.breathTask = nil
            if !audio.isLive { show(step: MenuBarDotLight.opacities.count - 1) }
        }
    }

    private func followBeat(levels: [Float]) {
        let now = ProcessInfo.processInfo.systemUptime
        beatLight.update(levels: levels, dt: now - lastLevelsUptime)
        lastLevelsUptime = now
        show(step: beatLight.step)
    }

    private func restartBeat(isLive: Bool) {
        beatLight = MenuBarBeatLight()
        lastLevelsUptime = ProcessInfo.processInfo.systemUptime
        show(step: isLive ? beatLight.step : MenuBarDotLight.opacities.count - 1)
    }

    private func show(step: Int) {
        let opacity = MenuBarDotLight.opacities[step]
        if dotLayer.opacity != opacity { dotLayer.opacity = opacity }
    }

    // MARK: - Drawing

    private var isDarkMenuBar: Bool {
        let match = effectiveAppearance.bestMatch(from: [.darkAqua, .vibrantDark, .aqua, .vibrantLight])
        return match == .darkAqua || match == .vibrantDark
    }

    private var primaryColor: CGColor {
        isDarkMenuBar
            ? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.95)
            : CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.88)
    }

    /// Maps the mark's artwork space into the view.
    private var markTransform: CGAffineTransform {
        let viewBox = style == .line ? MuciNymphaeaMarkGeometry.lineViewBox : MuciNymphaeaMarkGeometry.fillViewBox
        let side = min(Self.markSize, min(bounds.width, bounds.height))
        let scale = side / viewBox.width
        return CGAffineTransform(
            a: scale, b: 0, c: 0, d: scale,
            tx: (bounds.width - side) * 0.5 - viewBox.minX * scale,
            ty: (bounds.height - side) * 0.5 - viewBox.minY * scale
        )
    }

    private func updateDot() {
        guard bounds.width > 1, bounds.height > 1 else { return }
        let isLine = style == .line
        let center = isLine ? MuciNymphaeaMarkGeometry.lineDotCenter : MuciNymphaeaMarkGeometry.fillDotCenter
        let radius = isLine ? MuciNymphaeaMarkGeometry.lineDotRadius : MuciNymphaeaMarkGeometry.fillDotRadius
        let frame = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
            .applying(markTransform)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dotLayer.frame = frame
        dotLayer.cornerRadius = frame.width * 0.5
        // Dual-tone vermilion accent is intentionally exempt from monochrome inversion.
        dotLayer.backgroundColor = colorMode == .dualTone
            ? MuciNymphaeaMarkGeometry.vermilionColor.cgColor
            : primaryColor
        CATransaction.commit()
    }

    public func configure(
        style: AppSettings.MenuBarNymphaeaStyle,
        colorMode: AppSettings.MenuBarNymphaeaColorMode,
        dotEffect: AppSettings.MenuBarNymphaeaDotEffect
    ) {
        if self.dotEffect != dotEffect {
            self.dotEffect = dotEffect
            updateEffect()
        }
        guard self.style != style || self.colorMode != colorMode else { return }
        self.style = style
        self.colorMode = colorMode
        needsDisplay = true
        updateDot()
    }

    public override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext,
              bounds.width > 1, bounds.height > 1 else {
            return
        }

        context.saveGState()
        context.setAllowsAntialiasing(true)
        context.setShouldAntialias(true)
        context.concatenate(markTransform)
        context.addPath(cachedLeafPath)
        switch style {
        case .line:
            context.setStrokeColor(primaryColor)
            context.setLineWidth(MuciNymphaeaMarkGeometry.lineStrokeWidth)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            context.strokePath()
        case .fill:
            context.setFillColor(primaryColor)
            context.fillPath()
        }
        context.restoreGState()
    }
}

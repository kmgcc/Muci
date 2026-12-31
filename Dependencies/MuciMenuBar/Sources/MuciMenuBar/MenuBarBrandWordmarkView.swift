//
//  MenuBarBrandWordmarkView.swift
//  myPlayer2
//
//  Monochrome circular dot-matrix "Mu" wordmark derived directly from
//  BoutiqueBitmap7x7_Circle_Dot (matching Resources/Brand/muci-menubar-wordmark.svg).
//  Draws vector paths with NSColor.labelColor so macOS adapts foreground polarity
//  automatically across light/dark modes and vibrant wallpapers.
//

import AppKit
import CoreGraphics
import Foundation
import MuciModels
import QuartzCore

/// Compact 17-dot monochrome geometry distilled from BoutiqueBitmap7x7_Circle_Dot
/// glyphs "M" + "u" for crisp legibility at menu bar scale.
/// Coordinate space matches `kmgccc_player/Resources/Brand/muci-menubar-wordmark.svg`
/// (`viewBox="0 0 1562 832"`).
public nonisolated enum MuciMenuBarWordmarkGeometry {
    static let viewBoxWidth: CGFloat = 1562
    public static let viewBoxHeight: CGFloat = 832
    public static let aspectRatio: CGFloat = viewBoxWidth / viewBoxHeight

    public struct Dot: Sendable {
        public let cx: CGFloat
        public let cy: CGFloat
        public let rx: CGFloat
        public let ry: CGFloat
    }

    public static let dots: [Dot] = [
        // Glyph "M" (11 circular dots)
        Dot(cx: 89.0, cy: 89.0, rx: 89.0, ry: 89.0),
        Dot(cx: 743.0, cy: 89.0, rx: 89.0, ry: 89.0),
        Dot(cx: 89.0, cy: 307.0, rx: 89.0, ry: 89.0),
        Dot(cx: 303.0, cy: 274.0, rx: 89.0, ry: 89.0),
        Dot(cx: 529.0, cy: 274.0, rx: 89.0, ry: 89.0),
        Dot(cx: 743.0, cy: 307.0, rx: 89.0, ry: 89.0),
        Dot(cx: 416.0, cy: 481.0, rx: 89.0, ry: 89.0),
        Dot(cx: 89.0, cy: 525.0, rx: 89.0, ry: 89.0),
        Dot(cx: 743.0, cy: 525.0, rx: 89.0, ry: 89.0),
        Dot(cx: 89.0, cy: 743.0, rx: 89.0, ry: 89.0),
        Dot(cx: 743.0, cy: 743.0, rx: 89.0, ry: 89.0),
        // Glyph "u" (6 circular dots)
        Dot(cx: 1037.0, cy: 307.0, rx: 89.0, ry: 89.0),
        Dot(cx: 1473.0, cy: 307.0, rx: 89.0, ry: 89.0),
        Dot(cx: 1037.0, cy: 525.0, rx: 89.0, ry: 89.0),
        Dot(cx: 1473.0, cy: 525.0, rx: 89.0, ry: 89.0),
        Dot(cx: 1255.0, cy: 743.0, rx: 89.0, ry: 89.0),
        Dot(cx: 1473.0, cy: 743.0, rx: 89.0, ry: 89.0),
    ]

    /// Index of the top-right dot of lowercase "u", rendered in brand vermilion when dual-tone is active.
    public static let accentDotIndex: Int = 12

    /// Indices into `dots` in the order the LED meter lights them, following the handwriting
    /// stroke. The foot of the M lights together with the first dot of the u, so the light
    /// crosses over without a jump and the M is never left incomplete beside a lit u.
    static let ledGroups: [[Int]] = [
        [9], [7], [2], [0],             // M left stem (bottom to top)
        [3], [6], [4],                  // M center V (left shoulder -> valley -> right shoulder)
        [1], [5], [8, 10, 11],          // M right stem (top to bottom), into the u
        [13], [15],                     // u left stem down to bottom curve
        [16], [14], [12],               // u bottom-right and up right stem
    ]

    /// How many groups the edge of the light spans. Dots inside it are partly lit.
    private static let ledEdgeSpan: CGFloat = 2.6

    /// Brightness (0...1) of a group at a level (0...1).
    static func ledBrightness(group: Int, level: CGFloat) -> CGFloat {
        let front = level * (CGFloat(ledGroups.count - 1) + ledEdgeSpan)
        let t = min(1, max(0, (front - CGFloat(group)) / ledEdgeSpan))
        return t * t * (3 - 2 * t)
    }

    /// The displayed level one audio update later. The step is limited, so a loud beat
    /// sweeps across the dots instead of lighting many of them at once.
    static func ledLevel(after level: CGFloat, target: CGFloat) -> CGFloat {
        let step = (target - level) * (target >= level ? 0.36 : 0.14)
        let next = level + min(0.075, max(-0.045, step))
        return abs(target - next) < 0.004 ? target : min(1, max(0, next))
    }

    public static func dotRect(for dot: Dot, in rect: CGRect) -> CGRect {
        let scale = min(rect.width / viewBoxWidth, rect.height / viewBoxHeight)
        let drawW = viewBoxWidth * scale
        let drawH = viewBoxHeight * scale
        let offsetX = rect.minX + (rect.width - drawW) * 0.5
        let offsetY = rect.minY + (rect.height - drawH) * 0.5
        return CGRect(
            x: offsetX + (dot.cx - dot.rx) * scale,
            y: offsetY + (dot.cy - dot.ry) * scale,
            width: dot.rx * 2 * scale,
            height: dot.ry * 2 * scale
        )
    }

    static func buildPath(in rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        for dot in dots {
            path.addEllipse(in: dotRect(for: dot, in: rect))
        }
        return path
    }
}

@MainActor
public final class MenuBarBrandWordmarkView: NSView {
    static let preferredWidth: CGFloat = 20
    static let glyphHeight: CGFloat = 13.0
    private static let dimmedDotAlpha: Float = 0.24

    private static let disabledLayerActions: [String: CAAction] = [
        "position": NSNull(),
        "bounds": NSNull(),
        "frame": NSNull(),
        "opacity": NSNull(),
        "backgroundColor": NSNull(),
        "cornerRadius": NSNull(),
        "contentsScale": NSNull(),
        "hidden": NSNull(),
    ]

    public let audio = MenuBarAudioListener()
    private var dotLayers: [CALayer] = []
    private var colorMode: AppSettings.MenuBarNymphaeaColorMode = .dualTone
    private var smoothedLevel: CGFloat = 0
    private var lastLaidOutSize: NSSize = .zero
    private var lastAppearanceName: NSAppearance.Name?
    private var lastBackingScale: CGFloat = 0

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setupDotLayers()
        audio.onLevels = { [weak self] in self?.handleAudioLevels($0) }
        audio.onLiveChanged = { [weak self] _ in
            self?.smoothedLevel = 0
            self?.applyDotOpacities(force: true)
        }
    }

    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override var isFlipped: Bool { true }

    public override func hitTest(_ point: NSPoint) -> NSView? { nil }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layoutDotLayersIfNeeded()
    }

    public override func layout() {
        super.layout()
        layoutDotLayersIfNeeded()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateDotColorsIfNeeded(force: false)
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDotBackingScaleIfNeeded()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateDotColorsIfNeeded(force: true)
        updateDotBackingScaleIfNeeded()
        layoutDotLayersIfNeeded()
        audio.isInWindow = window != nil
    }

    public func configure(colorMode: AppSettings.MenuBarNymphaeaColorMode) {
        guard self.colorMode != colorMode else { return }
        self.colorMode = colorMode
        updateDotColorsIfNeeded(force: true)
    }

    // MARK: - Pure GPU CALayer Setup & Layout (Zero NSView.draw / Backing-Store Uploads)

    private func setupDotLayers() {
        guard let root = layer else { return }
        root.actions = Self.disabledLayerActions

        let count = MuciMenuBarWordmarkGeometry.dots.count
        dotLayers.reserveCapacity(count)
        for _ in 0..<count {
            let dotLayer = CALayer()
            dotLayer.actions = Self.disabledLayerActions
            dotLayer.cornerCurve = .circular
            dotLayer.opacity = 1.0
            root.addSublayer(dotLayer)
            dotLayers.append(dotLayer)
        }

        updateDotColorsIfNeeded(force: true)
        updateDotBackingScaleIfNeeded()
        layoutDotLayersIfNeeded()
    }

    private func layoutDotLayersIfNeeded() {
        guard bounds.width > 1, bounds.height > 1 else { return }
        guard abs(bounds.width - lastLaidOutSize.width) > 0.25
            || abs(bounds.height - lastLaidOutSize.height) > 0.25 else {
            return
        }
        lastLaidOutSize = bounds.size

        let targetHeight = min(Self.glyphHeight, bounds.height)
        let targetWidth = min(bounds.width, targetHeight * MuciMenuBarWordmarkGeometry.aspectRatio)
        // Optical vertical alignment for macOS menu bar baseline.
        let targetRect = CGRect(
            x: (bounds.width - targetWidth) * 0.5,
            y: (bounds.height - targetHeight) * 0.5 + 0.5,
            width: targetWidth,
            height: targetHeight
        )

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, dot) in MuciMenuBarWordmarkGeometry.dots.enumerated() where index < dotLayers.count {
            let rect = MuciMenuBarWordmarkGeometry.dotRect(for: dot, in: targetRect)
            let dotLayer = dotLayers[index]
            dotLayer.frame = rect
            dotLayer.cornerRadius = min(rect.width, rect.height) * 0.5
        }
        CATransaction.commit()
    }

    private func updateDotColorsIfNeeded(force: Bool) {
        let appearanceName = effectiveAppearance.bestMatch(from: [.darkAqua, .vibrantDark, .aqua, .vibrantLight]) ?? .darkAqua
        guard force || appearanceName != lastAppearanceName else { return }
        lastAppearanceName = appearanceName

        let isDarkMenuBar = (appearanceName == .darkAqua || appearanceName == .vibrantDark)
        let resolvedColor = isDarkMenuBar
            ? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.96)
            : CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.88)
        // Dual-tone vermilion accent dot stays vivid across both light and dark menu bars.
        let accentCGColor = MuciNymphaeaMarkGeometry.vermilionColor.cgColor

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, dotLayer) in dotLayers.enumerated() {
            if colorMode == .dualTone && index == MuciMenuBarWordmarkGeometry.accentDotIndex {
                dotLayer.backgroundColor = accentCGColor
            } else {
                dotLayer.backgroundColor = resolvedColor
            }
        }
        CATransaction.commit()
    }

    private func updateDotBackingScaleIfNeeded() {
        let scale = max(1.0, min(3.0, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0))
        guard abs(scale - lastBackingScale) > 0.01 else { return }
        lastBackingScale = scale

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for dotLayer in dotLayers {
            dotLayer.contentsScale = scale
        }
        CATransaction.commit()
    }

    private func applyDotOpacities(force: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if audio.isLive {
            for (groupIndex, group) in MuciMenuBarWordmarkGeometry.ledGroups.enumerated() {
                let brightness = Float(
                    MuciMenuBarWordmarkGeometry.ledBrightness(group: groupIndex, level: smoothedLevel)
                )
                let alpha = Self.dimmedDotAlpha + (1 - Self.dimmedDotAlpha) * brightness
                for dotIndex in group where force || abs(dotLayers[dotIndex].opacity - alpha) > 0.004 {
                    dotLayers[dotIndex].opacity = alpha
                }
            }
        } else {
            for dotLayer in dotLayers {
                if force || abs(dotLayer.opacity - 1.0) > 0.008 {
                    dotLayer.opacity = 1.0
                }
            }
        }

        CATransaction.commit()
    }

    private func handleAudioLevels(_ levels: [Float]) {
        let target: CGFloat
        if levels.isEmpty {
            target = 0
        } else {
            var sum: Float = 0
            var peak: Float = 0
            for value in levels {
                let clamped = max(0, min(1, value))
                sum += clamped
                if clamped > peak { peak = clamped }
            }
            let mean = sum / Float(levels.count)
            // Blend RMS-like mean and peak for crisp, musical LED travel.
            target = CGFloat(min(1, max(0, (mean * 0.55 + peak * 0.45) * 1.15)))
        }

        let next = MuciMenuBarWordmarkGeometry.ledLevel(after: smoothedLevel, target: target)
        guard next != smoothedLevel else { return }
        smoothedLevel = next
        applyDotOpacities(force: false)
    }
}

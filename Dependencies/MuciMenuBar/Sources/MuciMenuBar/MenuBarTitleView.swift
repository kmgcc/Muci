//
//  MenuBarTitleView.swift
//  myPlayer2
//
//  Song title in the menu bar item, with a seamless marquee when it overflows.
//
//  AppKit lays out and redraws everything inside a status item once per Space and
//  display whenever the item changes. The title is therefore drawn once per tone into a
//  bitmap, and only layers move afterwards.
//

import AppKit
import MotionKit
import MuciInterface
import QuartzCore

public final class MenuBarTitleView: NSView {

    private static let gap: CGFloat = 32
    private static let speed: CGFloat = 24
    private static let pauseDuration: TimeInterval = 2.8
    private static let scrollKey = "marquee.translation"
    private static let fadeKey = "marquee.leadingFade"
    private static let font = NSFont.systemFont(ofSize: 12.5, weight: .medium)

    private struct TextureKey: Hashable {
        let isDark: Bool
        let scale: CGFloat
    }

    /// One rendered title: two copies side by side, so the loop reset is invisible.
    private final class Strip {
        let layer = CALayer()
        let copies = [CALayer(), CALayer()]
        let text: String
        let textSize: CGSize
        private var textures: [TextureKey: CGImage] = [:]

        init(text: String) {
            self.text = text
            textSize = MenuBarTitleView.textSize(of: text)
            layer.anchorPoint = .zero
            copies.forEach {
                $0.contentsGravity = .resize
                layer.addSublayer($0)
            }
        }

        func apply(_ key: TextureKey) {
            let image = textures[key] ?? MenuBarTitleView.makeImage(text: text, size: textSize, key: key)
            textures[key] = image
            copies.forEach {
                $0.contentsScale = key.scale
                $0.contents = image
            }
        }

        func layout(in height: CGFloat, x: CGFloat, scale: CGFloat, showsSecondCopy: Bool) {
            layer.bounds = CGRect(x: 0, y: 0, width: textSize.width * 2 + MenuBarTitleView.gap, height: height)
            layer.position = CGPoint(x: x, y: 0)
            let y = ((height - textSize.height) * 0.5 * scale).rounded() / scale
            copies[0].frame = CGRect(origin: CGPoint(x: 0, y: y), size: textSize)
            copies[1].frame = CGRect(
                origin: CGPoint(x: textSize.width + MenuBarTitleView.gap, y: y),
                size: textSize
            )
            copies[1].isHidden = !showsSecondCopy
        }
    }

    private var strip = Strip(text: "")
    private let edgeMask = CAGradientLayer()
    private var isScrollingAllowed = false
    private var isDark = true
    private var isCentered = false
    private var marqueeWidth: CGFloat?
    private var marqueeStart: CFTimeInterval = 0

    private let opaqueColor = CGColor(gray: 1, alpha: 1)
    private let transparentColor = CGColor(gray: 1, alpha: 0)

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.addSublayer(strip.layer)
        edgeMask.startPoint = CGPoint(x: 0, y: 0.5)
        edgeMask.endPoint = CGPoint(x: 1, y: 0.5)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override var isFlipped: Bool { true }
    public override func hitTest(_ point: NSPoint) -> NSView? { nil }

    public static func measuredWidth(of text: String) -> CGFloat {
        text.isEmpty ? 0 : textSize(of: text).width
    }

    public func update(
        text: String,
        isScrollingAllowed: Bool,
        isDark: Bool,
        isCentered: Bool,
        policy: MotionPolicy
    ) {
        let allowed = isScrollingAllowed && policy == .full
        let textChanged = strip.text != text
        guard textChanged || self.isScrollingAllowed != allowed
                || self.isDark != isDark || self.isCentered != isCentered else { return }
        self.isCentered = isCentered
        self.isScrollingAllowed = allowed
        self.isDark = isDark

        if textChanged {
            let outgoing = strip.layer
            strip = Strip(text: text)
            setAccessibilityLabel(text)
            layer?.addSublayer(strip.layer)
            crossfade(from: outgoing, policy: policy)
            marqueeWidth = nil
        }
        updateLayers()
    }

    public override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { updateLayers() }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { updateLayers() }
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateLayers()
    }

    // MARK: - Layers

    private func updateLayers() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let scale = max(1, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)
        let overflows = strip.textSize.width - bounds.width > 2
        layer?.compositingFilter = isDark ? "plusL" : "plusD"
        strip.apply(TextureKey(isDark: isDark, scale: scale))
        let slack = isCentered ? max(0, bounds.width - strip.textSize.width) : 0
        strip.layout(
            in: bounds.height,
            x: (slack * 0.5 * scale).rounded() / scale,
            scale: scale,
            showsSecondCopy: overflows
        )
        updateEdgeMask(overflows: overflows)
        updateMarquee(overflows: overflows)
    }

    private func updateEdgeMask(overflows: Bool) {
        guard overflows else {
            layer?.mask = nil
            return
        }
        let edge = fadeWidth / bounds.width
        edgeMask.frame = bounds
        edgeMask.colors = [opaqueColor, opaqueColor, opaqueColor, transparentColor]
        edgeMask.locations = [0, NSNumber(value: Double(edge)), NSNumber(value: Double(1 - edge)), 1]
        layer?.mask = edgeMask
    }

    private var fadeWidth: CGFloat { min(12, bounds.width / 4) }

    /// The compositor runs the loop. Moving the view to another window keeps its phase.
    private func updateMarquee(overflows: Bool) {
        guard overflows, isScrollingAllowed else {
            strip.layer.removeAnimation(forKey: Self.scrollKey)
            edgeMask.removeAnimation(forKey: Self.fadeKey)
            marqueeWidth = nil
            return
        }
        let isRunning = strip.layer.animation(forKey: Self.scrollKey) != nil
            && edgeMask.animation(forKey: Self.fadeKey) != nil
        guard !isRunning || marqueeWidth != bounds.width else { return }
        if marqueeWidth != bounds.width {
            marqueeWidth = bounds.width
            marqueeStart = CACurrentMediaTime()
        }

        let timing = SeamlessMarqueeTiming(
            distance: strip.textSize.width + Self.gap,
            speed: Self.speed,
            pauseDuration: Self.pauseDuration,
            fadeWidth: fadeWidth
        )
        let scroll = timing.scrollAnimation()
        scroll.beginTime = strip.layer.convertTime(marqueeStart, from: nil)
        strip.layer.add(scroll, forKey: Self.scrollKey)
        let fade = timing.fadeAnimation(
            restingColors: [opaqueColor, opaqueColor, opaqueColor, transparentColor],
            movingColors: [transparentColor, opaqueColor, opaqueColor, transparentColor]
        )
        fade.beginTime = edgeMask.convertTime(marqueeStart, from: nil)
        edgeMask.add(fade, forKey: Self.fadeKey)
    }

    private func crossfade(from outgoing: CALayer, policy: MotionPolicy) {
        let spec = MotionTokens.standard[.contentReplacement]
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { outgoing.removeFromSuperlayer() }
        MotionLayerAnimator.animate(
            layer: outgoing, keyPath: "opacity", fromValue: 1, toValue: 0,
            spec: spec, policy: policy, animationKey: "title.fade"
        )
        MotionLayerAnimator.animate(
            layer: strip.layer, keyPath: "opacity", fromValue: 0, toValue: 1,
            spec: spec, policy: policy, animationKey: "title.fade"
        )
        CATransaction.commit()
    }

    // MARK: - Drawing

    private static func textSize(of text: String) -> CGSize {
        guard !text.isEmpty else { return .zero }
        let size = (text as NSString).size(withAttributes: [.font: font])
        return CGSize(width: ceil(size.width) + 1, height: ceil(size.height))
    }

    private static func makeImage(text: String, size: CGSize, key: TextureKey) -> CGImage? {
        let width = Int(ceil(size.width * key.scale)), height = Int(ceil(size.height * key.scale))
        guard width > 0, height > 0,
              let context = CGContext(
                  data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        context.scaleBy(x: key.scale, y: key.scale)
        let color = key.isDark
            ? NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.95)
            : NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.88)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        (text as NSString).draw(at: .zero, withAttributes: [.font: font, .foregroundColor: color])
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }
}

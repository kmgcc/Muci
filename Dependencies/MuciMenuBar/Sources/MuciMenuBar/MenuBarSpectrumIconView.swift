//
//  MenuBarSpectrumIconView.swift
//  myPlayer2
//
//  Fixed-width six-band audio spectrum for the macOS menu bar.
//  Supports:
//  - Live audio visualization via CapsuleSpectrumHostView + AudioVisualizationService.shared
//    (never builds a second audio pipeline, never uses simulated/random bars, and never
//    prompts for external capture permissions)
//  - Sculpted static 6-bar silhouette with 0% CPU when audio visualization is off
//  - Monochrome foreground OR pre-baked blurred album artwork masked purely on the GPU
//    through the 6 capsule bars (zero real-time blur)
//

import AppKit
import CoreImage
import Foundation
import MuciColor
import MuciModels
import MuciSkins
import QuartzCore

/// Cover colors for the spectrum, one image for each menu bar tone. Colors keep their hue;
/// only lightness too close to the background is moved away from it.
public nonisolated struct MenuBarSpectrumArtwork: Sendable {
    /// For white menu bar text on a darkened capsule: dark colors are raised.
    let onDark: CGImage
    /// For black menu bar text on a brightened capsule: bright colors are lowered.
    let onLight: CGImage

    /// Lightness is OKLCH (0...1). The range beyond the knee is compressed rather than cut
    /// off, so neighboring colors stay distinct.
    static func readableLightness(_ lightness: CGFloat, onDark: Bool) -> CGFloat {
        let l = min(1, max(0, lightness))
        if onDark {
            let floor: CGFloat = 0.50
            let knee: CGFloat = 0.64
            return l >= knee ? l : floor + (knee - floor) * l / knee
        }
        let ceiling: CGFloat = 0.76
        let knee: CGFloat = 0.60
        return l <= knee ? l : knee + (ceiling - knee) * (l - knee) / (1 - knee)
    }
}

/// Off-main-actor baker that pre-blurs album artwork once per track change into
/// a tiny Retina CGImage (~10 KB) used as a static GPU fill behind the 6-bar
/// spectrum mask. Never performs per-frame or real-time blur.
public nonisolated enum MenuBarSpectrumArtworkBaker {
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private static let targetWidth = 60
    private static let targetHeight = 42

    public static func bake(from sourceImage: CGImage) -> MenuBarSpectrumArtwork? {
        let width = CGFloat(sourceImage.width)
        let height = CGFloat(sourceImage.height)
        guard width > 2, height > 2 else { return nil }

        // Normalize into a compact 64x64 working image first so blur radius is
        // resolution-independent and produces a lush, dreamy color cloud.
        let workSide: CGFloat = 64
        let ciRaw = CIImage(cgImage: sourceImage)
        let normScale = max(workSide / width, workSide / height)
        let scaledToWork = ciRaw.transformed(by: CGAffineTransform(scaleX: normScale, y: normScale))
        let workOriginX = (scaledToWork.extent.width - workSide) * 0.5 + scaledToWork.extent.minX
        let workOriginY = (scaledToWork.extent.height - workSide) * 0.5 + scaledToWork.extent.minY
        let workRect = CGRect(x: workOriginX, y: workOriginY, width: workSide, height: workSide)
        let workImage = scaledToWork
            .cropped(to: workRect)
            .transformed(by: CGAffineTransform(translationX: -workOriginX, y: -workOriginY))
        let canonicalRect = CGRect(x: 0, y: 0, width: workSide, height: workSide)

        // Heavy Gaussian blur (~28% of frame width) melts cover edges into pure soft color flow.
        let clamped = workImage.clampedToExtent()
        guard let blur = CIFilter(name: "CIGaussianBlur") else { return nil }
        blur.setValue(clamped, forKey: kCIInputImageKey)
        blur.setValue(18.0, forKey: kCIInputRadiusKey)
        guard let blurred = blur.outputImage?.cropped(to: canonicalRect) else { return nil }

        let enhanced: CIImage
        if let controls = CIFilter(name: "CIColorControls") {
            controls.setValue(blurred, forKey: kCIInputImageKey)
            controls.setValue(1.34, forKey: kCIInputSaturationKey)
            controls.setValue(0.06, forKey: kCIInputBrightnessKey)
            controls.setValue(1.06, forKey: kCIInputContrastKey)
            enhanced = controls.outputImage?.cropped(to: canonicalRect) ?? blurred
        } else {
            enhanced = blurred
        }

        // Aspect-fill crop to 60x42 target ratio so the 6 bars sample the full blurred cover.
        let outScale = max(CGFloat(targetWidth) / workSide, CGFloat(targetHeight) / workSide)
        let finalScaled = enhanced.transformed(by: CGAffineTransform(scaleX: outScale, y: outScale))
        let cropX = (finalScaled.extent.width - CGFloat(targetWidth)) * 0.5 + finalScaled.extent.minX
        let cropY = (finalScaled.extent.height - CGFloat(targetHeight)) * 0.5 + finalScaled.extent.minY
        let targetRect = CGRect(x: cropX, y: cropY, width: CGFloat(targetWidth), height: CGFloat(targetHeight))

        guard let cover = ciContext.createCGImage(finalScaled, from: targetRect),
              let onDark = readable(cover, onDark: true),
              let onLight = readable(cover, onDark: false) else { return nil }
        return MenuBarSpectrumArtwork(onDark: onDark, onLight: onLight)
    }

    private static func readable(_ image: CGImage, onDark: Bool) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil, width: targetWidth, height: targetHeight,
                  bitsPerComponent: 8, bytesPerRow: targetWidth * 4, space: space,
                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              ),
              let data = context.data else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))

        let count = targetWidth * targetHeight * 4
        let pixels = data.bindMemory(to: UInt8.self, capacity: count)
        for offset in stride(from: 0, to: count, by: 4) {
            let lab = OKColor.linearSRGBToOKLab(
                r: OKColor.sRGBToLinear(CGFloat(pixels[offset]) / 255),
                g: OKColor.sRGBToLinear(CGFloat(pixels[offset + 1]) / 255),
                b: OKColor.sRGBToLinear(CGFloat(pixels[offset + 2]) / 255)
            )
            var color = OKColor.okLabToOKLCH(lab)
            color.l = MenuBarSpectrumArtwork.readableLightness(color.l, onDark: onDark)
            let output = OKColor.okLCHToNSColor(color, alpha: 1)
            pixels[offset] = UInt8((output.redComponent * 255).rounded())
            pixels[offset + 1] = UInt8((output.greenComponent * 255).rounded())
            pixels[offset + 2] = UInt8((output.blueComponent * 255).rounded())
        }
        return context.makeImage()
    }
}

@MainActor
public final class MenuBarSpectrumIconView: NSView {
    static let preferredWidth: CGFloat = 20
    /// Height of the still icon shown when audio visualization is off.
    private static let staticHeight: CGFloat = 13.5
    static let bandCount: Int = 6
    private static let barWidth: CGFloat = 2.0
    private static let barSpacing: CGFloat = 1.5
    /// Sculpted harmonious 6-bar heights shown when audio visualization is turned off.
    private static let staticBarHeightFractions: [CGFloat] = [0.36, 0.72, 0.52, 0.96, 0.66, 0.42]

    private static let disabledLayerActions: [String: CAAction] = [
        "position": NSNull(),
        "bounds": NSNull(),
        "frame": NSNull(),
        "contents": NSNull(),
        "backgroundColor": NSNull(),
        "cornerRadius": NSNull(),
        "hidden": NSNull(),
        "mask": NSNull(),
    ]

    private let spectrumHost: CapsuleSpectrumHostView
    private let staticContainerLayer = CALayer()
    private let staticArtworkLayer = CALayer()
    private let staticBarsLayer = CALayer()
    private var staticBarLayers: [CALayer] = []

    private var isEnabledInMenuBar = false
    private var audioReactiveEnabled = true
    private var colorMode: AppSettings.MenuBarSpectrumColorMode = .monochrome
    private var artwork: MenuBarSpectrumArtwork?
    private var artworkIsDark: Bool?
    private var isPlaying = false
    private var playbackSource: PlaybackSource = .local
    private var externalCaptureEnabled = false

    public override init(frame frameRect: NSRect) {
        let config = CapsuleSpectrumConfiguration.centeredBars(
            capsuleCount: Self.bandCount,
            capsuleWidth: Self.barWidth,
            capsuleSpacing: Self.barSpacing,
            strokeWidth: 0,
            maxHeightRatio: 1,
            dynamics: .standard,
            pauseDynamics: .pauseFall,
            pausedBehavior: .collapseToDots,
            usesDetailedSampling: false
        )
        self.spectrumHost = CapsuleSpectrumHostView(configuration: config)
        super.init(frame: frameRect)

        wantsLayer = true
        spectrumHost.setPreferredMaxFrameRate(60)
        addSubview(spectrumHost)

        setupStaticLayers()
        applyMonochromeColor()
        reconcileState()
    }

    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func hitTest(_ point: NSPoint) -> NSView? { nil }

    public override func layout() {
        super.layout()
        spectrumHost.frame = centeredFrame(height: liveHeight)
        layoutStaticLayers(in: centeredFrame(height: Self.staticHeight))
    }

    /// Tallest live bar.
    public var liveHeight: CGFloat = 17 {
        didSet {
            if liveHeight != oldValue { needsLayout = true }
        }
    }

    private func centeredFrame(height: CGFloat) -> NSRect {
        let h = min(height, bounds.height)
        return NSRect(x: 0, y: (bounds.height - h) * 0.5, width: bounds.width, height: h)
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyMonochromeColor()
        if artwork != nil, artworkIsDark != isDarkMenuBarAppearance() {
            applyArtworkMaskState()
        }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyMonochromeColor()
        reconcileState()
    }

    public func update(
        enabled: Bool,
        audioReactiveEnabled: Bool,
        colorMode: AppSettings.MenuBarSpectrumColorMode,
        isPlaying: Bool,
        source: PlaybackSource,
        externalCaptureEnabled: Bool
    ) {
        let modeChanged = self.colorMode != colorMode
        self.isEnabledInMenuBar = enabled
        self.audioReactiveEnabled = audioReactiveEnabled
        self.colorMode = colorMode
        self.isPlaying = isPlaying
        self.playbackSource = source
        self.externalCaptureEnabled = externalCaptureEnabled
        if modeChanged {
            applyArtworkMaskState()
        }
        reconcileState()
    }

    public func setArtwork(_ artwork: MenuBarSpectrumArtwork?) {
        self.artwork = artwork
        applyArtworkMaskState()
    }

    public func stop() {
        isEnabledInMenuBar = false
        spectrumHost.setPlayback(isPlaying: false)
        spectrumHost.stop()
    }

    // MARK: - Static 6-Bar GPU Layers

    private func setupStaticLayers() {
        guard let root = layer else { return }
        staticContainerLayer.actions = Self.disabledLayerActions
        staticArtworkLayer.actions = Self.disabledLayerActions
        staticArtworkLayer.contentsGravity = .resizeAspectFill
        staticArtworkLayer.masksToBounds = true
        staticBarsLayer.actions = Self.disabledLayerActions

        staticBarLayers.reserveCapacity(Self.bandCount)
        for _ in 0..<Self.bandCount {
            let bar = CALayer()
            bar.actions = Self.disabledLayerActions
            bar.cornerCurve = .circular
            staticBarsLayer.addSublayer(bar)
            staticBarLayers.append(bar)
        }

        staticContainerLayer.addSublayer(staticBarsLayer)
        staticContainerLayer.isHidden = true
        root.addSublayer(staticContainerLayer)
    }

    private func layoutStaticLayers(in rect: CGRect) {
        guard rect.width > 1, rect.height > 1 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        staticContainerLayer.frame = rect
        staticArtworkLayer.frame = staticContainerLayer.bounds
        staticBarsLayer.frame = staticContainerLayer.bounds

        let count = Self.bandCount
        let totalWidth = CGFloat(count) * Self.barWidth + CGFloat(max(0, count - 1)) * Self.barSpacing
        let originX = (rect.width - totalWidth) * 0.5
        let maxBarHeight = rect.height * 0.96

        for (index, bar) in staticBarLayers.enumerated() {
            let fraction = index < Self.staticBarHeightFractions.count ? Self.staticBarHeightFractions[index] : 0.5
            let barHeight = max(Self.barWidth, maxBarHeight * fraction)
            let x = originX + CGFloat(index) * (Self.barWidth + Self.barSpacing)
            let y = (rect.height - barHeight) * 0.5
            bar.frame = CGRect(x: x, y: y, width: Self.barWidth, height: barHeight)
            bar.cornerRadius = Self.barWidth * 0.5
        }

        CATransaction.commit()
    }

    // MARK: - State & Artwork Mask Reconciliation

    private func reconcileState() {
        let canUseRealAudio: Bool = {
            switch playbackSource {
            case .local:
                return true
            case .appleMusic, .systemNowPlaying:
                return externalCaptureEnabled
            }
        }()

        let showLiveSpectrum = isEnabledInMenuBar && audioReactiveEnabled
        let shouldAttach = showLiveSpectrum && canUseRealAudio
        let shouldAnimate = shouldAttach && isPlaying

        spectrumHost.isHidden = !showLiveSpectrum
        staticContainerLayer.isHidden = showLiveSpectrum || !isEnabledInMenuBar

        spectrumHost.setActive(shouldAttach)
        spectrumHost.setPlayback(isPlaying: shouldAnimate)
    }

    private func applyArtworkMaskState() {
        let isDark = isDarkMenuBarAppearance()
        artworkIsDark = isDark
        let activeArtwork = colorMode == .artwork ? (isDark ? artwork?.onDark : artwork?.onLight) : nil
        spectrumHost.setArtworkFillImage(activeArtwork)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let activeArtwork {
            staticArtworkLayer.contents = activeArtwork
            staticArtworkLayer.frame = staticContainerLayer.bounds
            staticBarsLayer.removeFromSuperlayer()
            staticArtworkLayer.mask = staticBarsLayer
            if staticArtworkLayer.superlayer == nil {
                staticContainerLayer.addSublayer(staticArtworkLayer)
            }
            let maskWhite = CGColor(gray: 1, alpha: 1)
            for bar in staticBarLayers {
                bar.backgroundColor = maskWhite
            }
        } else {
            staticArtworkLayer.mask = nil
            staticArtworkLayer.removeFromSuperlayer()
            if staticBarsLayer.superlayer == nil {
                staticContainerLayer.addSublayer(staticBarsLayer)
            }
            let mono = resolvedMonochromeCGColor()
            for bar in staticBarLayers {
                bar.backgroundColor = mono
            }
        }
        CATransaction.commit()
    }

    private func isDarkMenuBarAppearance() -> Bool {
        let match = effectiveAppearance.bestMatch(from: [.darkAqua, .vibrantDark, .aqua, .vibrantLight])
        return match == .darkAqua || match == .vibrantDark
    }

    private func resolvedMonochromeCGColor() -> CGColor {
        isDarkMenuBarAppearance()
            ? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.95)
            : CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.88)
    }

    private func applyMonochromeColor() {
        let isDark = isDarkMenuBarAppearance()
        let cgColor = resolvedMonochromeCGColor()
        let signature = isDark ? 1 : 2

        spectrumHost.updateColors(signature: signature) {
            (Array(repeating: cgColor, count: Self.bandCount), nil)
        }

        // Artwork color mode is intentionally exempt from monochrome tinting.
        if colorMode != .artwork || artwork == nil {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for bar in staticBarLayers {
                bar.backgroundColor = cgColor
            }
            CATransaction.commit()
        }
    }
}

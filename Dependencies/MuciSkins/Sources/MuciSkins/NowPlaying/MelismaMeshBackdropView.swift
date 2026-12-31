//
//  MelismaMeshBackdropView.swift
//  myPlayer2
//
//  The AppleStyle mesh slot keeps its existing skin settings. MelismaBackground
//  owns the Metal render loop, transition clock and audio envelope.
//

import AppKit
import ImageIO
import MelismaBackground
import MetalKit
import MuciAudio
import MuciInterface
import MuciTheme
import SwiftUI

enum AppleMeshBackgroundSpeed: String, CaseIterable, Identifiable {
    case gentle
    case standard
    case active

    var id: String { rawValue }

    var title: String {
        switch self {
        case .gentle: return "柔和"
        case .standard: return "标准"
        case .active: return "活跃"
        }
    }

    // Scale the old relative speeds around the native renderer's standard 1×.
    var flowSpeed: Float {
        switch self {
        case .gentle: return 0.55
        case .standard: return 1
        case .active: return 1.55
        }
    }

    var fps: Int { self == .active ? 60 : 30 }
}

// Data snapshots can lead the fullscreen checksum during a track switch. Compare
// the bytes, not just the size / JPEG header and footer. File changes are keyed
// by the host revision until the file's actual content is read off the UI thread.
nonisolated enum AppleMeshArtworkSource: Equatable, Sendable {
    case data(Data)
    case file(URL, revision: UInt64)
}

// Only an immutable, eagerly decoded CGImage crosses the actor boundary.
nonisolated final class AppleMeshThumbnail: @unchecked Sendable {
    let image: CGImage
    init(_ image: CGImage) { self.image = image }
}

/// Serialize file reads and ImageIO work across window/fullscreen instances.
/// The renderer uploads 256×256 textures; never fall back to decoding an
/// unrestricted full-resolution image when thumbnailing fails.
actor AppleMeshArtworkCache {
    static let shared = AppleMeshArtworkCache()
    private let cache = NSCache<NSNumber, AppleMeshThumbnail>()

    init() {
        cache.countLimit = 8
        cache.totalCostLimit = 4 * 1024 * 1024
    }

    func thumbnail(for source: AppleMeshArtworkSource) -> AppleMeshThumbnail? {
        guard !Task.isCancelled else { return nil }
        return autoreleasepool {
            let bytes: Data
            switch source {
            case let .data(data):
                bytes = data
            case let .file(url, _):
                guard url.isFileURL, let data = try? Data(contentsOf: url) else { return nil }
                bytes = data
            }
            guard !bytes.isEmpty, !Task.isCancelled else { return nil }
            let key = NSNumber(value: ArtworkAssetStore.checksum(for: bytes))
            if let cached = cache.object(forKey: key) { return cached }
            guard !Task.isCancelled,
                  let imageSource = CGImageSourceCreateWithData(bytes as CFData, nil)
            else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: 256,
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, options as CFDictionary),
                  !Task.isCancelled
            else { return nil }

            let thumbnail = AppleMeshThumbnail(image)
            cache.setObject(thumbnail, forKey: key, cost: image.bytesPerRow * image.height)
            return thumbnail
        }
    }
}

@MainActor
final class AppleMeshArtworkLoader {
    private var applied: AppleMeshArtworkSource?
    private var requested: AppleMeshArtworkSource?
    private var pending: Task<Void, Never>?

    @discardableResult
    func update(
        _ source: AppleMeshArtworkSource?,
        apply: @escaping @MainActor (CGImage?) -> Void
    ) -> Task<Void, Never>? {
        guard requested != source else { return pending }
        // Cancel B even when A is already on screen (A → B → A).
        cancel()
        requested = source
        guard source != applied else { return nil }
        guard let source else {
            applied = nil
            apply(nil)
            return nil
        }
        pending = Task(priority: .utility) { [weak self] in
            let thumbnail = await AppleMeshArtworkCache.shared.thumbnail(for: source)
            // ImageIO cannot be interrupted mid-decode. The main actor has no
            // suspension point between this cancellation check and applying.
            guard !Task.isCancelled, let self else { return }
            self.pending = nil
            self.applied = source
            apply(thumbnail?.image)
        }
        return pending
    }

    func cancel() {
        pending?.cancel()
        pending = nil
        requested = applied
    }
}

struct MelismaMeshBackdropView: NSViewRepresentable {
    enum Activity { case suspended, still, animated }

    public struct Configuration: Equatable {
        let artworkData: Data?
        let artworkFileURL: URL?
        let artworkChecksum: UInt64
        let isPlaying: Bool
        let dynamicBackgroundEnabled: Bool
        let speed: AppleMeshBackgroundSpeed

        var artworkSource: AppleMeshArtworkSource? {
            if let artworkData, !artworkData.isEmpty { return .data(artworkData) }
            guard let url = artworkFileURL, url.isFileURL else { return nil }
            return .file(url, revision: artworkChecksum)
        }

        var backdrop: BackdropConfiguration {
            var value = BackdropConfiguration.standard
            value.preferredFramesPerSecond = speed.fps
            value.flowSpeed = dynamicBackgroundEnabled ? speed.flowSpeed : 0
            // 1.0 defaults lowMidMix to zero, which would discard band 2.
            value.audioResponse.lowMidMix = 0.12
            value.pauseWhenIdle = true
            if !dynamicBackgroundEnabled {
                value.audioReactivity = 0
                value.crossfadeDuration = 0
            }
            return value
        }

        func activity(visible: Bool, focused: Bool, sceneIsActive: Bool = true) -> Activity {
            guard visible, sceneIsActive else { return .suspended }
            return focused && isPlaying && dynamicBackgroundEnabled ? .animated : .still
        }
    }

    let configuration: Configuration

    func makeNSView(context: Context) -> NSView {
        let host = AppleMeshHostView()
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        context.coordinator.attach(to: host)
        context.coordinator.update(configuration, sceneIsActive: context.environment.skinSceneIsActive)
        return host
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.update(configuration, sceneIsActive: context.environment.skinSceneIsActive)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.dispose()
    }

    // AudioVisualizationService publishes six normalized bands. Melisma 1.0
    // carries presence in its uniforms but the saturation shader reads only z,
    // so blend some presence into midHigh as well as passing its own channel.
    static func audioEnergy(from wave: [Float]) -> BackdropAudioEnergy {
        func band(_ index: Int, fallback: Float = 0) -> Float {
            guard wave.indices.contains(index) else { return fallback }
            return wave[index].isFinite ? min(max(wave[index], 0), 1) : 0
        }
        let sub = band(0)
        let bass = band(1, fallback: sub)
        let lowMid = band(2, fallback: bass)
        let mid = band(3, fallback: lowMid)
        let high = band(4, fallback: mid)
        let presence = band(5, fallback: (mid + high) * 0.5)
        return BackdropAudioEnergy(
            bass: min(1, sub * 0.72 + bass * 0.28),
            lowMid: lowMid,
            midHigh: (mid + high) * 0.4 + presence * 0.2,
            presence: presence
        )
    }

    @MainActor
    public final class Coordinator {
        private weak var host: AppleMeshHostView?
        private var backdrop: FluidBackdropView?
        private var configuration: Configuration?
        private var sceneIsActive = false
        private let artwork = AppleMeshArtworkLoader()
        private var consumer: UUID?
        private var energy = BackdropAudioEnergy.zero

        /// Share of the backing resolution the backdrop is drawn at. It is a blurred
        /// gradient composed at a quarter of the resolution, so half the pixels per
        /// side, scaled up in half-float, look the same (within 2/255 of a
        /// full-resolution frame) and take a quarter of the memory and fill.
        private static let drawableShare = 0.5

        fileprivate func attach(to host: AppleMeshHostView) {
            self.host = host
            host.onVisibilityChanged = { [weak self] in self?.reconcile() }
        }

        func update(_ configuration: Configuration, sceneIsActive: Bool) {
            self.configuration = configuration
            self.sceneIsActive = sceneIsActive
            reconcile()
        }

        func dispose() {
            host?.onVisibilityChanged = nil
            suspend()
            backdrop?.audioEnergyProvider = nil
            backdrop = nil
            configuration = nil
            host = nil
        }

        private func reconcile() {
            guard let host, let configuration else { return }
            // A v2 scene under fullscreen motion artwork remains mounted even
            // though the host window can still be fully visible and focused.
            let activity = configuration.activity(
                visible: host.isDisplayable, focused: host.isFocused, sceneIsActive: sceneIsActive
            )
            guard activity != .suspended else {
                suspend()
                return
            }

            let view: FluidBackdropView
            if let backdrop {
                view = backdrop
            } else {
                view = FluidBackdropView(frame: host.bounds)
                view.autoresizingMask = [.width, .height]
                view.audioEnergyProvider = { [weak self] in self?.energy ?? .zero }
                backdrop = view
            }

            let settings = configuration.backdrop
            if view.configuration != settings { view.configuration = settings }
            let animated = activity == .animated
            if view.isPlaying != animated { view.isPlaying = animated }
            if view.superview !== host {
                view.frame = host.bounds
                host.addSubview(view)
            }
            sizeDrawable(of: view, in: host)

            if animated {
                startSampling()
            } else {
                stopSampling()
            }
            artwork.update(configuration.artworkSource) { [weak view, weak host] image in
                guard let view, view.artwork !== image else { return }
                let animate = view.artwork != nil && host?.isFocused == true && view.configuration.crossfadeDuration > 0
                view.setArtwork(image, animated: animate)
            }
        }

        private func suspend() {
            artwork.cancel()
            stopSampling()
            guard let backdrop, backdrop.superview != nil else { return }
            // isPlaying = false alone still schedules MTKView frames until its
            // envelope settles. With no drawable (occlusion/minimize) the Kit
            // cannot advance that envelope. Detach first to stop the loop, then
            // release textures; reattaching restores the last artwork and phase.
            backdrop.removeFromSuperview()
            backdrop.isPlaying = false
            backdrop.releaseRenderingResources()
            (Self.metalView(of: backdrop)?.layer as? CAMetalLayer)?.releaseDrawables()
        }

        /// The Kit's Metal view, which follows the backing resolution on its own.
        private static func metalView(of backdrop: FluidBackdropView) -> MTKView? {
            backdrop.subviews.lazy.compactMap { $0 as? MTKView }.first
        }

        private func sizeDrawable(of backdrop: FluidBackdropView, in host: NSView) {
            guard let metal = Self.metalView(of: backdrop) else { return }
            metal.autoResizeDrawable = false
            let size = Self.drawableSize(for: host.convertToBacking(host.bounds).size)
            if metal.drawableSize != size { metal.drawableSize = size }
        }

        static func drawableSize(for backing: CGSize) -> CGSize {
            CGSize(width: max(1, (backing.width * drawableShare).rounded()),
                   height: max(1, (backing.height * drawableShare).rounded()))
        }

        private func startSampling() {
            guard consumer == nil else { return }
            let service = AudioVisualizationService.shared
            consumer = service.addConsumer { [weak self] wave in
                guard let self, self.consumer != nil else { return }
                self.energy = MelismaMeshBackdropView.audioEnergy(from: wave)
            }
            // This state belongs to the whole player. A hidden or static skin
            // must never broadcast "paused" to other windows, LED or FFT users.
            service.updatePlaybackState(isPlaying: true)
        }

        private func stopSampling() {
            guard let consumer else { return }
            self.consumer = nil
            AudioVisualizationService.shared.removeConsumer(consumer)
            energy = .zero
        }
    }
}

@MainActor
private final class AppleMeshHostView: NSView {
    var onVisibilityChanged: (() -> Void)?
    private weak var observedWindow: NSWindow?
    private var lastLayoutSize: CGSize = .zero

    var isDisplayable: Bool {
        guard let window else { return false }
        return !NSApp.isHidden && window.isVisible && !window.isMiniaturized
            && window.occlusionState.contains(.visible)
            && !isHiddenOrHasHiddenAncestor && bounds.width > 0 && bounds.height > 0
    }

    var isFocused: Bool { NSApp.isActive && window?.isKeyWindow == true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if observedWindow !== window {
            observeVisibility(install: false)
            observedWindow = window
            observeVisibility(install: true)
        }
        onVisibilityChanged?()
    }

    override func viewDidHide() {
        super.viewDidHide()
        onVisibilityChanged?()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        onVisibilityChanged?()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        onVisibilityChanged?()
    }

    override func layout() {
        super.layout()
        guard lastLayoutSize != bounds.size else { return }
        lastLayoutSize = bounds.size
        onVisibilityChanged?()
    }

    @objc private func visibilityDidChange(_ notification: Notification) {
        onVisibilityChanged?()
    }

    private func observeVisibility(install: Bool) {
        guard let observedWindow else { return }
        let center = NotificationCenter.default
        func observe(_ name: Notification.Name, object: AnyObject) {
            if install {
                center.addObserver(self, selector: #selector(visibilityDidChange(_:)), name: name, object: object)
            } else {
                center.removeObserver(self, name: name, object: object)
            }
        }
        for name in [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
            NSWindow.didChangeOcclusionStateNotification,
        ] {
            observe(name, object: observedWindow)
        }
        for name in [
            NSApplication.didBecomeActiveNotification,
            NSApplication.didResignActiveNotification,
            NSApplication.didHideNotification,
            NSApplication.didUnhideNotification,
        ] {
            observe(name, object: NSApp)
        }
    }
}

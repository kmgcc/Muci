//
//  DetailHeaderAppearance.swift
//  kmgccc_player
//
//  The look of the detail page on screen, taken from its cover: the cover
//  fading in, the halo the window draws behind the page, and the header's
//  own colours. Timings and colours are v1's.
//

import AppKit
import MotionKit
import MuciColor
import MuciInterface
import SwiftUI

@MainActor
@Observable
public final class DetailHeaderAppearance {
    private enum Timing {
        static let coverFade = 0.26
        static let haloDelay = Duration.milliseconds(70)
        static let haloFade = 0.54
        static let haloPixelSide = 128
    }

    public private(set) var cover: NSImage?
    public private(set) var incomingCover: NSImage?
    public private(set) var incomingOpacity: Double = 0
    public private(set) var haloImage: NSImage?
    public private(set) var haloOpacity: Double = 0
    public private(set) var accent: Color?
    public private(set) var palette: SemanticPalette?
    public private(set) var foreground: AppForegroundPalette?
    public let halo = HeaderHaloState()

    @ObservationIgnored private var page: BrowseSelection?
    @ObservationIgnored private var coverFade: Task<Void, Never>?
    @ObservationIgnored private var haloFade: Task<Void, Never>?

    /// What a header takes its cover and colours from.
    public struct Source: Equatable {
        public let file: ArtworkSourceFile?
        /// Artists without a cover: the name drawn instead.
        public let drawnName: String?

        public nonisolated init(file: ArtworkSourceFile?, drawnName: String?) {
            self.file = file
            self.drawnName = drawnName
        }

        public struct ArtworkSourceFile: Equatable {
            public let hash: String
            public let url: URL

            public nonisolated init(hash: String, url: URL) {
                self.hash = hash
                self.url = url
            }
        }

        /// Names the colours in their cache.
        public var identity: String? {
            if let drawnName { return "drawn|\(drawnName)|\(file?.hash ?? "")" }
            return file?.hash
        }
    }

    // MARK: Page

    /// A page comes on screen; the one before leaves nothing behind.
    public func begin(_ page: BrowseSelection) {
        guard page != self.page else { return }
        reset()
        self.page = page
        halo.beginSession(selectionIdentity: page.queueIdentity)
    }

    /// Pages hand over in either order: only the shown one clears.
    public func end(_ page: BrowseSelection) {
        guard page == self.page else { return }
        reset()
        self.page = nil
        halo.clear()
    }

    private func reset() {
        coverFade?.cancel()
        haloFade?.cancel()
        (cover, incomingCover, incomingOpacity) = (nil, nil, 0)
        (haloImage, haloOpacity) = (nil, 0)
        (accent, palette, foreground) = (nil, nil, nil)
    }

    // MARK: Cover and halo

    public func loadCover(_ source: Source, pixelSide: Int, derivatives: ArtworkDerivativeCacheStore, motion: Animations) async {
        var loaded: NSImage?
        var seed: NSImage?
        if source.drawnName != nil {
            loaded = await Self.drawn(source, pixelSide: pixelSide)
            seed = loaded
        } else if let file = source.file {
            seed = await Self.image(file.url, side: Timing.haloPixelSide, derivatives)
            guard !Task.isCancelled else { return }
            showHalo(seed, motion)
            loaded = await Self.image(file.url, side: pixelSide, derivatives)
        }
        guard !Task.isCancelled else { return }
        if source.drawnName != nil || seed == nil { showHalo(seed ?? loaded, motion) }
        showCover(loaded, motion)
    }

    private static func image(_ url: URL, side: Int, _ derivatives: ArtworkDerivativeCacheStore) async -> NSImage? {
        let size = CGSize(width: side, height: side)
        return await ArtworkLoader.loadImage(
            fileURL: url, cacheKey: ArtworkLoader.fileCacheKey(fileURL: url, targetPixelSize: size),
            targetPixelSize: size, derivativeStore: derivatives)
    }

    private static func drawn(_ source: Source, pixelSide: Int) async -> NSImage? {
        guard let name = source.drawnName else { return nil }
        let tracks = source.file.map { [ArtistArtworkTrackSource(orderKey: $0.hash, artworkData: nil, artworkURL: $0.url)] } ?? []
        return await ArtistArtworkGenerator.shared.generateArtwork(artistName: name, trackSources: tracks, pixelSide: pixelSide)
    }

    private func showCover(_ image: NSImage?, _ motion: Animations) {
        coverFade?.cancel()
        if let incomingCover { cover = incomingCover }
        (incomingCover, incomingOpacity) = (image, 0)
        guard let image else { cover = nil; return }
        coverFade = Task {
            await Task.yield()
            guard !Task.isCancelled else { return }
            withAnimation(motion.cover(Timing.coverFade)) { incomingOpacity = 1 }
            try? await Task.sleep(for: .seconds(Timing.coverFade))
            guard !Task.isCancelled else { return }
            (cover, incomingCover, incomingOpacity) = (image, nil, 0)
        }
    }

    private func showHalo(_ image: NSImage?, _ motion: Animations) {
        haloFade?.cancel()
        (haloImage, haloOpacity) = (image, 0)
        guard image != nil else { return }
        haloFade = Task {
            try? await Task.sleep(for: Timing.haloDelay)
            guard !Task.isCancelled else { return }
            withAnimation(motion.halo(Timing.haloFade)) { haloOpacity = 1 }
        }
    }

    /// The window's motion settings, read by the view that shows the header.
    public struct Animations {
        public let tokens: MotionTokens
        public let policy: MotionPolicy

        public nonisolated init(tokens: MotionTokens, policy: MotionPolicy) {
            self.tokens = tokens
            self.policy = policy
        }

        func cover(_ duration: Double) -> Animation? {
            policy.animation(for: tokens.phaseSpec(for: .contentReplacement, duration: duration))
        }

        func halo(_ duration: Double) -> Animation? {
            policy.animation(for: tokens.phaseSpec(for: .backgroundTransition, duration: duration))
        }
    }

    // MARK: Colours

    public func loadColors(_ source: Source, isDark: Bool, extractor: HeaderColorExtractor) async {
        guard let identity = source.identity else {
            (accent, palette, foreground) = (nil, nil, nil)
            return
        }
        if let cached = extractor.cachedResult(artworkIdentity: identity, isDark: isDark) {
            (accent, palette, foreground) = (cached.accent, cached.palette, cached.foreground)
            // The disk keeps the accent and text colours only.
            if cached.palette != nil { return }
        }
        let data: Data?
        if source.drawnName != nil {
            let image = await Self.drawn(source, pixelSide: Timing.haloPixelSide)
            data = await Task.detached(priority: .utility) { image?.pngData() }.value
        } else {
            let url = source.file?.url
            data = await Task.detached(priority: .utility) { url.flatMap { try? Data(contentsOf: $0) } }.value
        }
        guard !Task.isCancelled else { return }
        guard let data, let result = await extractor.extract(from: data, artworkIdentity: identity, isDark: isDark) else { return }
        guard !Task.isCancelled else { return }
        (accent, palette, foreground) = (result.accent, result.palette, result.palette.appForeground)
    }
}

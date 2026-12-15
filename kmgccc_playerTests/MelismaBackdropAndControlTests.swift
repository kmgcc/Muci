import AppKit
import MelismaBackground
import MelismaControls
import MotionKit
import SwiftUI
import XCTest

@testable import kmgccc_player

@MainActor
final class MelismaBackdropAndControlTests: XCTestCase {
    typealias Background = AMLLMeshGradientBackgroundView

    private func background(
        speed: AppleMeshBackgroundSpeed = .standard,
        enabled: Bool = true,
        playing: Bool = true
    ) -> Background.Configuration {
        .init(artworkData: nil, artworkFileURL: nil, artworkChecksum: 0,
              isPlaying: playing, dynamicBackgroundEnabled: enabled, speed: speed)
    }

    func testOnlyFocusedPlayingDynamicSurfaceAnimates() {
        let active = background()
        XCTAssertEqual(active.activity(visible: true, focused: true), .animated)
        XCTAssertEqual(active.activity(visible: false, focused: true), .suspended)
        XCTAssertEqual(active.activity(visible: true, focused: false), .still)
        XCTAssertEqual(active.activity(visible: true, focused: true, sceneIsActive: false), .suspended)
        XCTAssertEqual(background(playing: false).activity(visible: true, focused: true), .still)
        let disabled = background(enabled: false)
        XCTAssertEqual(disabled.activity(visible: true, focused: true), .still)
        XCTAssertEqual(disabled.backdrop.flowSpeed, 0)
        XCTAssertEqual(disabled.backdrop.audioReactivity, 0)
        XCTAssertEqual(disabled.backdrop.crossfadeDuration, 0)
        XCTAssertTrue(disabled.backdrop.pauseWhenIdle)
    }

    func testFlowPresetsAndAllSixSpectrumBandsReachNativeGradingOrMotion() {
        let presets = AppleMeshBackgroundSpeed.allCases.map { background(speed: $0).backdrop }
        XCTAssertEqual(presets.map(\.flowSpeed), [0.55, 1, 1.55])
        XCTAssertEqual(presets.map(\.preferredFramesPerSecond), [30, 30, 60])
        XCTAssertGreaterThan(background().backdrop.audioResponse.lowMidMix, 0)
        XCTAssertEqual(Background.audioEnergy(from: []), .zero)
        let energy = Background.audioEnergy(from: [1, 0, 0.5, .nan, -.infinity, 3])
        XCTAssertEqual(energy.bass, 0.72, accuracy: 0.0001)
        XCTAssertEqual(energy.lowMid, 0.5)
        XCTAssertEqual(energy.midHigh, 0.2, accuracy: 0.0001)
        XCTAssertEqual(energy.presence, 1)
        for index in 0..<6 {
            var wave = [Float](repeating: 0, count: 6)
            wave[index] = 1
            let sample = Background.audioEnergy(from: wave)
            XCTAssertGreaterThan(sample.bass + sample.lowMid + sample.midHigh, 0)
        }
    }

    func testDifferentArtworkWithIdenticalSampledHeadersIsNotDeduplicated() {
        let first = Data(repeating: 0x11, count: 128)
        var second = first
        second[64] = 0x22
        XCTAssertEqual(ArtworkDataFingerprint.sampledHash(for: first), ArtworkDataFingerprint.sampledHash(for: second))
        @MainActor func source(_ data: Data) -> AppleMeshArtworkSource? {
            Background.Configuration(
                artworkData: data, artworkFileURL: nil, artworkChecksum: 42,
                isPlaying: true, dynamicBackgroundEnabled: true, speed: .standard
            ).artworkSource
        }
        XCTAssertNotEqual(source(first), source(second))
        XCTAssertNotEqual(ArtworkAssetStore.checksum(for: first), ArtworkAssetStore.checksum(for: second))
    }

    func testRapidReturnToPreviousCoverCancelsPendingDecodeAndClearRemovesArtwork() async throws {
        let loader = AppleMeshArtworkLoader()
        let first = AppleMeshArtworkSource.data(try artworkData())
        var applied: [Bool] = []
        let initial = loader.update(first) { image in applied.append(image != nil) }
        await initial?.value
        XCTAssertEqual(applied, [true])

        let stale = loader.update(.data(Data([1, 2, 3]))) { _ in XCTFail("B arrived after returning to A") }
        let redundant = loader.update(first) { _ in XCTFail("A should not re-animate") }
        XCTAssertNil(redundant)
        XCTAssertTrue(stale?.isCancelled == true)
        await stale?.value
        loader.update(nil) { image in applied.append(image != nil) }
        XCTAssertEqual(applied, [true, false])

        let cancelled = loader.update(first) { _ in XCTFail("Delivered after teardown") }
        loader.cancel()
        await cancelled?.value
    }

    func testFileAndMemorySourcesShareBoundedThumbnailAndRejectRemoteFiles() async throws {
        let bytes = try artworkData()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try bytes.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let cache = AppleMeshArtworkCache()
        let decoded = await cache.thumbnail(for: .data(bytes))
        let memory = try XCTUnwrap(decoded)
        XCTAssertLessThanOrEqual(max(memory.image.width, memory.image.height), 256)
        let disk = await cache.thumbnail(for: .file(file, revision: 11))
        XCTAssertTrue(memory === disk)
        let remote = try XCTUnwrap(URL(string: "https://example.invalid/cover.png"))
        let rejected = await cache.thumbnail(for: .file(remote, revision: 12))
        XCTAssertNil(rejected)
    }

    func testControlGeometrySkinSpeedAndAccessibilityPolicy() {
        let metrics = AnimatedMediaControlMetrics.windowMiniPlayer
        var tokens = MotionTokens.standard
        tokens.emphasis = MotionSpec(duration: 0.2, bounce: 0.18)
        let config = metrics.configuration(
            color: .white, disabledColor: .gray, blendMode: .plusLighter, tokens: tokens, policy: .full
        )
        XCTAssertEqual(config.metrics, .compact)
        XCTAssertEqual(config.accessibilityLabels.play, NSLocalizedString("menu.play", value: "Play", comment: "Play"))
        XCTAssertEqual(config.accessibilityLabels.next, NSLocalizedString("menu.next_track", value: "Next Track", comment: "Next track"))
        XCTAssertEqual(config.style.blendMode, .plusLighter)
        XCTAssertEqual(config.style.disabledColor, ControlColor(Color.gray))
        XCTAssertEqual(config.motion.playPausePressScale, 0.48)
        XCTAssertEqual(config.motion.skipPressScale, 0.62)
        XCTAssertEqual(config.motion.symbolEnter.duration, 0.20, accuracy: 0.0001)
        XCTAssertEqual(config.motion.skipRelease.duration, 0.20, accuracy: 0.0001)
        XCTAssertEqual(config.motion.skipRelay.duration, 0.29, accuracy: 0.0001)
        XCTAssertEqual(config.motion.reduceMotionBehavior, .system)

        tokens.microInteraction = MotionSpec(physical: .init(mass: 1, stiffness: 400, damping: 32))
        let full = AnimatedMediaControlMetrics.fullscreenMiniPlayer(scale: 2).configuration(
            color: .white, disabledColor: .gray, blendMode: .normal, tokens: tokens, policy: .reduced
        )
        XCTAssertEqual(full.metrics.hitSize, 72)
        XCTAssertEqual(full.metrics.playSymbolSize, 40)
        XCTAssertEqual(full.metrics.skipSymbolSize, 70)
        XCTAssertEqual(full.motion.press.duration, .pi / 10, accuracy: 0.0001)
        XCTAssertEqual(full.motion.press.bounce, 0.2, accuracy: 0.0001)
        XCTAssertEqual(full.motion.reduceMotionBehavior, .forceReduced)
    }

    func testSymbolButtonMetricsKeepTheLegacyFontSizeAndSkipRatio() {
        let actionButton = AnimatedMediaControlMetrics.symbolButton(fontSize: 20)
        XCTAssertEqual(actionButton.hitSize, 32)
        XCTAssertEqual(actionButton.playSymbolSize, 20)
        XCTAssertEqual(actionButton.navSymbolSize, 35)

        let glassButton = AnimatedMediaControlMetrics.symbolButton(fontSize: 16, hitSize: 36)
        XCTAssertEqual(glassButton.hitSize, 36)
        XCTAssertEqual(glassButton.playSymbolSize, 16)
        XCTAssertEqual(glassButton.navSymbolSize, 28)

        XCTAssertEqual(AnimatedMediaControlMetrics.symbolButton(fontSize: 40).hitSize, 40)
    }

    func testTransportHostRetainsSkinSpacingAndHitTargets() {
        let view = PlaybackTransportControls(
            isPlaying: true, isEnabled: true, hasTrack: true, metrics: .windowMiniPlayer,
            color: .white, disabledColor: .gray, spacing: 9, previous: {}, playPause: {}, next: {}
        )
        let host = NSHostingView(rootView: view)
        host.frame = CGRect(x: 0, y: 0, width: 96, height: 26)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.fittingSize.width, 3 * 26 + 2 * 9, accuracy: 0.5)
        XCTAssertEqual(host.fittingSize.height, 26, accuracy: 0.5)
    }

    private func artworkData() throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 640, height: 320, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(gray: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 640, height: 320))
        let image = try XCTUnwrap(context.makeImage())
        return try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
    }
}

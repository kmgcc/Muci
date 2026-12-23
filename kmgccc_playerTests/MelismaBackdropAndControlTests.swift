import AppKit
import MelismaBackground
import MelismaControls
import MotionKit
import SwiftUI
import XCTest

@testable import kmgccc_player

@MainActor
final class MelismaBackdropAndControlTests: XCTestCase {
    typealias Background = MelismaMeshBackdropView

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

    func testControlConfigurationUsesMelismaControlsDefaults() {
        let config = AnimatedMediaControlButton.configuration(
            metrics: .compact,
            color: .white,
            disabledColor: .gray,
            blendMode: .plusLighter
        )
        XCTAssertEqual(config.metrics, .compact)
        XCTAssertEqual(config.accessibilityLabels.play, NSLocalizedString("menu.play", value: "Play", comment: "Play"))
        XCTAssertEqual(config.accessibilityLabels.next, NSLocalizedString("menu.next_track", value: "Next Track", comment: "Next track"))
        XCTAssertEqual(config.style.tintColor, ControlColor(Color.white))
        XCTAssertEqual(config.style.disabledColor, ControlColor(Color.gray))
        XCTAssertEqual(config.style.blendMode, .plusLighter)
        XCTAssertFalse(config.style.showsPressHighlight)
        XCTAssertEqual(config.motion, .standard)

        let highlighted = AnimatedMediaControlButton.configuration(
            metrics: .compact, color: .white, disabledColor: .gray,
            blendMode: .normal, showsPressHighlight: true
        )
        XCTAssertTrue(highlighted.style.showsPressHighlight)

        let fullMetrics = ControlMetrics.regular.scaled(by: 2)
        XCTAssertEqual(fullMetrics.hitSize, 72)
        XCTAssertEqual(fullMetrics.playSymbolSize, 40)
        XCTAssertEqual(fullMetrics.skipSymbolSize, 70)
        let full = AnimatedMediaControlButton.configuration(
            metrics: fullMetrics, color: .white, disabledColor: .gray, blendMode: .normal
        )
        XCTAssertEqual(full.motion, .standard)
    }

    func testSymbolButtonMetricsKeepTheLegacyFontSizeAndSkipRatio() {
        let actionButton = ControlMetrics.symbolButton(fontSize: 20)
        XCTAssertEqual(actionButton.hitSize, 32)
        XCTAssertEqual(actionButton.playSymbolSize, 20)
        XCTAssertEqual(actionButton.skipSymbolSize, 35)

        let glassButton = ControlMetrics.symbolButton(fontSize: 16, hitSize: 36)
        XCTAssertEqual(glassButton.hitSize, 36)
        XCTAssertEqual(glassButton.playSymbolSize, 16)
        XCTAssertEqual(glassButton.skipSymbolSize, 28)

        XCTAssertEqual(ControlMetrics.symbolButton(fontSize: 40).hitSize, 40)
    }

    func testTransportHostRetainsSkinSpacingAndHitTargets() {
        let view = PlaybackTransportControls(
            isPlaying: true, isEnabled: true, hasTrack: true, metrics: .compact,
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

final class MetalLayerDrawablesTests: XCTestCase {
    @MainActor
    func testReleasedLayerStartsOverAtTheNextSize() throws {
        let layer = CAMetalLayer()
        layer.device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        layer.pixelFormat = .rgba16Float
        layer.drawableSize = CGSize(width: 1024, height: 1024)
        weak var first: MTLTexture?
        autoreleasepool {
            let drawable = layer.nextDrawable()
            first = drawable?.texture
            drawable?.present()
        }
        XCTAssertNotNil(first, "The layer should still hold the drawable it presented")

        layer.releaseDrawables()
        XCTAssertEqual(layer.drawableSize, CGSize(width: 1, height: 1))
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertNil(first)

        layer.drawableSize = CGSize(width: 640, height: 360)
        XCTAssertEqual(layer.nextDrawable()?.texture.width, 640)
    }

    @MainActor
    func testBackdropDrawsHalfTheBackingResolution() {
        let size = MelismaMeshBackdropView.Coordinator.drawableSize(for: CGSize(width: 3372, height: 1921))
        XCTAssertEqual(size, CGSize(width: 1686, height: 961))
        XCTAssertEqual(MelismaMeshBackdropView.Coordinator.drawableSize(for: .zero), CGSize(width: 1, height: 1))
    }
}

final class SurfaceBackedImageTests: XCTestCase {
    private func image(side: Int, space: CGColorSpace) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        for index in 0..<64 {
            context.setFillColor(red: CGFloat(index % 8) / 7, green: CGFloat(index / 8) / 7, blue: 0.35, alpha: index % 5 == 0 ? 0.5 : 1)
            context.fill(CGRect(x: index % 8 * side / 8, y: index / 8 * side / 8, width: side / 8, height: side / 8))
        }
        return try XCTUnwrap(context.makeImage())
    }

    private func pixels(_ image: CGImage) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = try XCTUnwrap(CGContext(
            data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return bytes
    }

    func testLargeImageKeepsItsPixelsAndColorSpace() throws {
        for name in [CGColorSpace.sRGB, CGColorSpace.displayP3] {
            let source = try image(side: 1024, space: try XCTUnwrap(CGColorSpace(name: name)))
            let result = SurfaceBackedImage.make(from: source)
            XCTAssertFalse(result === source)
            XCTAssertEqual(result.colorSpace?.name, name)
            let difference = zip(try pixels(source), try pixels(result)).map { abs(Int($0) - Int($1)) }.max()
            XCTAssertLessThanOrEqual(try XCTUnwrap(difference), 1)
        }
    }

    func testSmallImageStaysAsItIs() throws {
        let source = try image(side: 256, space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)))
        XCTAssertTrue(SurfaceBackedImage.make(from: source) === source)
    }
}

final class TintedBackgroundListTests: XCTestCase {
    private typealias Background = TintedBackground

    func testListHoldsWhatIsShownAndStaysWithinTheBudget() {
        let list = TintedBackground.wanted(
            sources: [4, 7, 9], phase: 2, visibleVariants: [1], variantCount: 4, capacity: 3)
        XCTAssertEqual(list, [Background(source: 9, variant: 1), Background(source: 4, variant: 1), Background(source: 9, variant: 0)])
    }

    func testShownBackgroundsAreKeptEvenAboveTheBudget() {
        let list = TintedBackground.wanted(
            sources: [0, 1], phase: 0, visibleVariants: [2, 0, 2], variantCount: 3, capacity: 1)
        XCTAssertEqual(Set(list), [
            Background(source: 0, variant: 0), Background(source: 0, variant: 2),
            Background(source: 1, variant: 0), Background(source: 1, variant: 2),
        ])
        XCTAssertEqual(list.count, 4)
    }

    func testListWithoutContainersOrSources() {
        XCTAssertEqual(TintedBackground.wanted(
            sources: [], phase: 3, visibleVariants: [0], variantCount: 2, capacity: 3), [])
        XCTAssertEqual(TintedBackground.wanted(
            sources: [5], phase: 3, visibleVariants: [9], variantCount: 2, capacity: 0), [Background(source: 5, variant: 1)])
    }
}

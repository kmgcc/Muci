import AppKit
import CoreImage
import CoreVideo
import QuartzCore
import XCTest
@testable import kmgccc_player
@testable import MuciInterface
@testable import MuciModels
@testable import MuciSkins

@MainActor
final class MotionArtworkFrameRenderingTests: XCTestCase {
    func testFrameFlightGateAllowsOnlyOneActiveRenderUntilMatchingCompletion() throws {
        var gate = MotionArtworkFrameFlightGate()
        let firstRequest = try XCTUnwrap(gate.begin())

        XCTAssertTrue(gate.isInFlight)
        XCTAssertNil(gate.begin())
        XCTAssertFalse(gate.finish(UUID()))
        XCTAssertTrue(gate.isInFlight)

        XCTAssertTrue(gate.finish(firstRequest))
        XCTAssertFalse(gate.isInFlight)
        XCTAssertNotNil(gate.begin())
    }

    func testCoverVideoPausesOnlyTheSkinItCovers() async throws {
        let coordinator = MotionArtworkFullscreenCoordinator()
        let resource = MotionArtworkResource(
            url: URL(fileURLWithPath: "/motion-artwork-test/clip.mp4"), startTime: 0, duration: 8
        )
        coordinator.updateSourceGeometry(MotionArtworkCoverSourceGeometry(
            frame: CGRect(x: 40, y: 40, width: 240, height: 240),
            cornerRadius: 12,
            handoffStyle: .directLiftOff
        ))
        coordinator.enter(resource: resource, fallbackPoster: nil, motionPolicy: .full, motionTokens: .standard)

        XCTAssertEqual(coordinator.phase, .entering)
        XCTAssertFalse(coordinator.coversSkin, "The skin stays on screen while the video grows over it")

        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(coordinator.phase, .active)
        XCTAssertTrue(coordinator.coversSkin)
        XCTAssertFalse(coordinator.keepsSkinVisible)

        coordinator.updateSourceGeometry(MotionArtworkCoverSourceGeometry(
            frame: CGRect(x: 40, y: 0, width: 320, height: 320),
            cornerRadius: 0,
            handoffStyle: .maskedCrossfade,
            backdrop: .skin
        ))
        XCTAssertTrue(coordinator.keepsSkinVisible)
        XCTAssertFalse(coordinator.coversSkin, "A panorama skin keeps drawing around the video")

        coordinator.exit(motionPolicy: .full, motionTokens: .standard)
        XCTAssertEqual(coordinator.phase, .exiting)
        XCTAssertFalse(coordinator.coversSkin)
    }

    func testSourceGeometryRemovalRespectsOwner() {
        let coordinator = MotionArtworkFullscreenCoordinator()
        let firstOwner = UUID()
        let secondOwner = UUID()
        let frame = CGRect(x: 40, y: 600, width: 72, height: 72)

        coordinator.updateSourceGeometry(MotionArtworkCoverSourceGeometry(
            frame: frame,
            cornerRadius: 7,
            handoffStyle: .directLiftOff,
            owner: firstOwner
        ))
        coordinator.updateSourceGeometry(MotionArtworkCoverSourceGeometry(
            frame: frame,
            cornerRadius: 7,
            handoffStyle: .directLiftOff,
            owner: secondOwner
        ))
        // A measurement reaches the page only while the motion artwork is on screen.
        XCTAssertNil(coordinator.sourceGeometry)

        let resource = MotionArtworkResource(
            url: URL(fileURLWithPath: "/motion-artwork-test/clip.mp4"), startTime: 0, duration: 8
        )
        coordinator.enter(resource: resource, fallbackPoster: nil, motionPolicy: .full, motionTokens: .standard)
        XCTAssertEqual(coordinator.sourceGeometry?.owner, secondOwner)

        coordinator.removeSourceGeometry(owner: firstOwner)
        XCTAssertEqual(coordinator.sourceGeometry?.owner, secondOwner)

        coordinator.removeSourceGeometry(owner: secondOwner)
        XCTAssertNil(coordinator.sourceGeometry)
        coordinator.resetImmediately()
    }

    func testMeasureViewportFrameAccountsForAncestorLayerScaleAndOffset() throws {
        let viewportLayer = CALayer()
        viewportLayer.bounds = CGRect(x: 0, y: 0, width: 1400, height: 900)
        viewportLayer.position = CGPoint(x: 700, y: 450)

        let scaledLayer = CALayer()
        scaledLayer.bounds = CGRect(x: 0, y: 0, width: 1400, height: 900)
        scaledLayer.position = CGPoint(x: 700, y: 450)
        scaledLayer.transform = CATransform3DMakeScale(0.5, 0.5, 1)
        viewportLayer.addSublayer(scaledLayer)

        let offsetLayer = CALayer()
        offsetLayer.bounds = CGRect(x: 0, y: 0, width: 400, height: 400)
        offsetLayer.position = CGPoint(x: 500, y: 650)
        scaledLayer.addSublayer(offsetLayer)

        let sourceLayer = CALayer()
        sourceLayer.bounds = CGRect(x: 0, y: 0, width: 400, height: 400)
        sourceLayer.position = CGPoint(x: 200, y: 200)
        offsetLayer.addSublayer(sourceLayer)

        let measured = try XCTUnwrap(
            MotionArtworkFullscreenCoordinator.measureViewportFrame(of: sourceLayer, in: viewportLayer)
        )
        XCTAssertEqual(measured.origin.x, 500, accuracy: 0.1)
        XCTAssertEqual(measured.origin.y, 250, accuracy: 0.1)
        XCTAssertEqual(measured.size.width, 200, accuracy: 0.1)
        XCTAssertEqual(measured.size.height, 200, accuracy: 0.1)

        let owner = UUID()
        let resolved = try XCTUnwrap(
            MotionArtworkFullscreenCoordinator.resolvedGeometry(
                viewportFrame: measured,
                localSize: CGSize(width: 400, height: 400),
                cornerRadius: 200,
                insetScale: 0.90,
                handoffStyle: .maskedCrossfade,
                backdrop: .solid,
                owner: owner
            )
        )
        XCTAssertEqual(resolved.frame.origin.x, 510, accuracy: 0.1)
        XCTAssertEqual(resolved.frame.origin.y, 260, accuracy: 0.1)
        XCTAssertEqual(resolved.frame.size.width, 180, accuracy: 0.1)
        XCTAssertEqual(resolved.frame.size.height, 180, accuracy: 0.1)
        XCTAssertEqual(resolved.cornerRadius, 90, accuracy: 0.1)
        XCTAssertEqual(resolved.owner, owner)
    }

    func testExitFadesImmediatelyWithoutCoverAndDelaysDissolveWithCover() {
        let withCoverTiming = MotionArtworkFullscreenExitTiming.resolve(
            hasSource: true, policy: .full, tokens: .standard
        )
        let withoutCoverTiming = MotionArtworkFullscreenExitTiming.resolve(
            hasSource: false, policy: .full, tokens: .standard
        )
        XCTAssertGreaterThan(withCoverTiming.fadeStart, 0)
        XCTAssertGreaterThanOrEqual(withCoverTiming.total, withCoverTiming.fadeStart)
        XCTAssertEqual(withoutCoverTiming.fadeStart, 0)
        XCTAssertGreaterThan(withoutCoverTiming.total, 0)

        let resource = MotionArtworkResource(
            url: URL(fileURLWithPath: "/motion-artwork-test/clip.mp4"), startTime: 0, duration: 8
        )

        let withCover = MotionArtworkFullscreenCoordinator()
        withCover.updateSourceGeometry(MotionArtworkCoverSourceGeometry(
            frame: CGRect(x: 40, y: 40, width: 240, height: 240),
            cornerRadius: 12,
            handoffStyle: .directLiftOff,
            owner: UUID()
        ))
        withCover.enter(resource: resource, fallbackPoster: nil, motionPolicy: .full, motionTokens: .standard)
        withCover.exit(motionPolicy: .full, motionTokens: .standard)
        XCTAssertEqual(withCover.phase, .exiting)
        XCTAssertFalse(withCover.isExitFading)

        let withoutCover = MotionArtworkFullscreenCoordinator()
        withoutCover.enter(resource: resource, fallbackPoster: nil, motionPolicy: .full, motionTokens: .standard)
        withoutCover.exit(motionPolicy: .full, motionTokens: .standard)
        XCTAssertEqual(withoutCover.phase, .exiting)
        XCTAssertTrue(withoutCover.isExitFading)
    }

    func testTrackTransformsMatchDisplayOrientationAndNormalizeOrigin() throws {
        let raw = CIImage(cgImage: try coordinateFrame(width: 8, height: 4))
        let context = CIContext(options: nil)
        let cases: [(CGAffineTransform, CGImagePropertyOrientation)] = [
            (.identity, .up),
            (CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 4, ty: 0), .right),
            (CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 8), .left),
            (CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: 8, ty: 4), .down)
        ]
        for (transform, orientation) in cases {
            let actual = MotionArtworkFrameOrientation.apply(raw, preferredTransform: transform)
            let expected = raw.oriented(orientation)
            XCTAssertEqual(actual.extent, expected.extent, "\(orientation)")
            let actualImage = try XCTUnwrap(context.createCGImage(actual, from: actual.extent))
            let expectedImage = try XCTUnwrap(context.createCGImage(expected, from: expected.extent))
            XCTAssertEqual(try rgbaBytes(from: actualImage), try rgbaBytes(from: expectedImage), "\(orientation)")
        }
    }

    func testOrientationIdentityCheckDistinguishesUprightFromRotatedTransforms() {
        XCTAssertTrue(MotionArtworkFrameOrientation.isIdentity(.identity))
        XCTAssertTrue(MotionArtworkFrameOrientation.isIdentity(CGAffineTransform(translationX: 16, y: 8)))
        XCTAssertFalse(MotionArtworkFrameOrientation.isIdentity(CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 4, ty: 0)))
        XCTAssertFalse(MotionArtworkFrameOrientation.isIdentity(CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 8)))
        XCTAssertFalse(MotionArtworkFrameOrientation.isIdentity(CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: 8, ty: 4)))
    }

    func testPixelBufferDecoderZeroCopyUprightAndRotatedFallback() throws {
        var pixelBuffer: CVPixelBuffer?
        let attributes: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            8,
            4,
            kCVPixelFormatType_32BGRA,
            attributes as CFDictionary,
            &pixelBuffer
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        let buffer = try XCTUnwrap(pixelBuffer)

        CVPixelBufferLockBaseAddress(buffer, [])
        if let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) {
            let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
            for y in 0..<4 {
                for x in 0..<8 {
                    let offset = y * bytesPerRow + x * 4
                    base[offset + 0] = 0                          // B
                    base[offset + 1] = UInt8(y * 80)              // G
                    base[offset + 2] = UInt8(x * 32)              // R
                    base[offset + 3] = 255                        // A
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])

        let fallbackSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.itur_709))
        let context = CIContext(options: nil)

        let upright = try XCTUnwrap(MotionArtworkPixelBufferDecoder.decode(
            buffer,
            preferredTransform: .identity,
            colorSpace: fallbackSpace,
            imageContext: context
        ))
        XCTAssertEqual(upright.width, 8)
        XCTAssertEqual(upright.height, 4)
        XCTAssertEqual(upright.colorSpace?.name, fallbackSpace.name)

        let rotated = try XCTUnwrap(MotionArtworkPixelBufferDecoder.decode(
            buffer,
            preferredTransform: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 4, ty: 0),
            colorSpace: fallbackSpace,
            imageContext: context
        ))
        XCTAssertEqual(rotated.width, 4)
        XCTAssertEqual(rotated.height, 8)
    }

    func testCenterSquareCropKeepsTheMiddleOfWideAndTallFrames() throws {
        for source in [try bandedFrame(width: 8, height: 4), try bandedFrame(width: 4, height: 8)] {
            let cropped = MotionArtworkFrameGeometry.centerSquareCrop(source)
            XCTAssertEqual(cropped.width, 4)
            XCTAssertEqual(cropped.height, 4)
            let side = min(source.width, source.height)
            let expectedRect = CGRect(
                x: (source.width - side) / 2,
                y: (source.height - side) / 2,
                width: side,
                height: side
            )
            let expected = try XCTUnwrap(source.cropping(to: expectedRect))
            XCTAssertEqual(try rgbaBytes(from: cropped), try rgbaBytes(from: expected))
        }
    }

    func testCroppingBeforeRasterizationMatchesCenterCropOfRasterizedWideAndTallFrames() throws {
        let context = CIContext(options: nil)
        for size in [(8, 4), (4, 8), (9, 4), (4, 9)] {
            let source = try coordinateFrame(width: size.0, height: size.1)
            let expected = MotionArtworkFrameGeometry.centerSquareCrop(source)
            let ciImage = MotionArtworkFrameGeometry.centerSquareCrop(CIImage(cgImage: source))
            let actual = try XCTUnwrap(context.createCGImage(ciImage, from: ciImage.extent))
            XCTAssertEqual(actual.width, expected.width)
            XCTAssertEqual(actual.height, expected.height)
            let expectedBytes = try rgbaBytes(from: expected)
            let actualBytes = try rgbaBytes(from: actual)
            XCTAssertEqual(actualBytes.count, expectedBytes.count)
            for (actualByte, expectedByte) in zip(actualBytes, expectedBytes) {
                XCTAssertLessThanOrEqual(abs(Int(actualByte) - Int(expectedByte)), 1)
            }
        }
    }

    func testPanoramaUpdatesClearArtworkAndFarBlurFromSameFrame() throws {
        var config = CoverGradientBlurConfig.fullscreen
        config.colorOverlayOpacity = 0
        config.extensionFloorStrength = 0.16
        for placement in [CoverGradientBlurArtworkPlacement.leading, .centeredSymmetric] {
            config.artworkPlacement = placement
            let red = try XCTUnwrap(CoverGradientBlurRenderer.render(
                artworkCGImage: solidFrame(red: 1, blue: 0), targetSize: CGSize(width: 480, height: 240),
                dominantColor: nil, config: config, displayScale: 2))
            let blue = try XCTUnwrap(CoverGradientBlurRenderer.render(
                artworkCGImage: solidFrame(red: 0, blue: 1), targetSize: CGSize(width: 480, height: 240),
                dominantColor: nil, config: config, displayScale: 2))
            XCTAssertEqual(red.width, blue.width)
            XCTAssertEqual(red.height, blue.height)
            // Sample the clear cover and the opposite end of its blur extension.
            for fraction in [0.25, 0.95] {
                let first = try pixel(red, fraction: fraction)
                let second = try pixel(blue, fraction: fraction)
                XCTAssertGreaterThan(first.red, first.blue)
                XCTAssertGreaterThan(second.blue, second.red)
            }
        }
    }

    func testArtisticFrameProcessesEachDecodedImageThroughSameMaskAndScale() throws {
        let mask = try solidFrame(red: 1, blue: 1)
        let red = try XCTUnwrap(ClassicArtworkFrameExtendedArtworkRenderer.render(
            sourceImage: solidFrame(red: 1, blue: 0), mask: mask, outputPixel: 256,
            artworkScale: 0.82, edgeBlurEnabled: true))
        let blue = try XCTUnwrap(ClassicArtworkFrameExtendedArtworkRenderer.render(
            sourceImage: solidFrame(red: 0, blue: 1), mask: mask, outputPixel: 256,
            artworkScale: 0.82, edgeBlurEnabled: true))
        XCTAssertEqual(red.width, 256)
        XCTAssertEqual(blue.height, 256)
        let first = try pixel(red, fraction: 0.5)
        let second = try pixel(blue, fraction: 0.5)
        XCTAssertGreaterThan(first.red, first.blue)
        XCTAssertGreaterThan(second.blue, second.red)
    }

    func testFittedVideoRectAspectCalculations() {
        let viewport = CGSize(width: 1920, height: 1080)
        let fitted16_9 = FullscreenMotionArtworkVideoOverlay.fittedVideoRect(
            in: viewport,
            mediaSize: CGSize(width: 1920, height: 1080)
        )
        XCTAssertEqual(fitted16_9.origin.x, 0, accuracy: 0.1)
        XCTAssertEqual(fitted16_9.origin.y, 0, accuracy: 0.1)
        XCTAssertEqual(fitted16_9.size.width, 1920, accuracy: 0.1)
        XCTAssertEqual(fitted16_9.size.height, 1080, accuracy: 0.1)

        let fitted1_1 = FullscreenMotionArtworkVideoOverlay.fittedVideoRect(
            in: viewport,
            mediaSize: CGSize(width: 1000, height: 1000)
        )
        XCTAssertEqual(fitted1_1.size.height, 1080, accuracy: 0.1)
        XCTAssertEqual(fitted1_1.size.width, 1080, accuracy: 0.1)
        XCTAssertEqual(fitted1_1.origin.x, (1920 - 1080) / 2, accuracy: 0.1)
        XCTAssertEqual(fitted1_1.origin.y, 0, accuracy: 0.1)

        let fitted21_9 = FullscreenMotionArtworkVideoOverlay.fittedVideoRect(
            in: viewport,
            mediaSize: CGSize(width: 21, height: 9)
        )
        XCTAssertEqual(fitted21_9.size.width, 1920, accuracy: 0.1)
        XCTAssertEqual(fitted21_9.size.height, 1920 * (9.0 / 21.0), accuracy: 0.1)
        XCTAssertEqual(fitted21_9.origin.x, 0, accuracy: 0.1)
        XCTAssertEqual(fitted21_9.origin.y, (1080 - (1920 * 9.0 / 21.0)) / 2, accuracy: 0.1)
    }

    private func solidFrame(red: CGFloat, blue: CGFloat) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: 512, height: 512,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: red, green: 0, blue: blue, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 512, height: 512))
        return try XCTUnwrap(context.makeImage())
    }

    private func bandedFrame(width: Int, height: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let firstBand: CGRect
        let middleBand: CGRect
        let lastBand: CGRect
        if width > height {
            firstBand = CGRect(x: 0, y: 0, width: 2, height: height)
            middleBand = CGRect(x: 2, y: 0, width: 4, height: height)
            lastBand = CGRect(x: 6, y: 0, width: 2, height: height)
        } else {
            firstBand = CGRect(x: 0, y: 0, width: width, height: 2)
            middleBand = CGRect(x: 0, y: 2, width: width, height: 4)
            lastBand = CGRect(x: 0, y: 6, width: width, height: 2)
        }
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(firstBand)
        context.setFillColor(CGColor(red: 0, green: 1, blue: 0, alpha: 1))
        context.fill(middleBand)
        context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        context.fill(lastBand)
        return try XCTUnwrap(context.makeImage())
    }

    private func coordinateFrame(width: Int, height: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        for y in 0..<height {
            for x in 0..<width {
                context.setFillColor(CGColor(
                    red: CGFloat(x) / CGFloat(max(1, width - 1)),
                    green: CGFloat(y) / CGFloat(max(1, height - 1)),
                    blue: 0, alpha: 1
                ))
                context.fill(CGRect(x: x, y: y, width: 1, height: 1))
            }
        }
        return try XCTUnwrap(context.makeImage())
    }

    private func rgbaBytes(from image: CGImage) throws -> [UInt8] {
        let bytesPerRow = image.width * 4
        let context = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: bytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let data = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        return Array(UnsafeBufferPointer(start: data, count: bytesPerRow * image.height))
    }

    private func pixel(_ image: CGImage, fraction: Double) throws -> (red: UInt8, green: UInt8, blue: UInt8) {
        var bytes = [UInt8](repeating: 0, count: 4)
        let value = bytes.withUnsafeMutableBytes { buffer -> (UInt8, UInt8, UInt8)? in
            guard let context = CGContext(data: buffer.baseAddress, width: 1, height: 1,
                bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            context.translateBy(x: -CGFloat(image.width) * fraction, y: -CGFloat(image.height) * 0.5)
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return (buffer[0], buffer[1], buffer[2])
        }
        let result = try XCTUnwrap(value)
        return (result.0, result.1, result.2)
    }
}

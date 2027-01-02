import AppKit
import XCTest
@testable import kmgccc_player
@testable import MuciMetadata
@testable import MuciPlayer

final class AutomaticCoverLookupTests: XCTestCase {
    private func candidate(_ id: String, source: CoverSource = .appleMusic, confidence: Double = 0.9,
                           width: Int = 1200, height: Int = 1200) -> CoverCandidate {
        CoverCandidate(imageData: Data(id.utf8), source: source, sourceItemId: id,
                       width: width, height: height, confidence: confidence)
    }

    func testMatchThenSquareResolutionThenApplePriority() {
        let exactSmall = candidate("exact", source: .qqmusic, confidence: 0.99, width: 600, height: 600)
        let lessMatchedLarge = candidate("large", confidence: 0.80, width: 3000, height: 3000)
        XCTAssertEqual(CoverCandidateSorter.sorted([lessMatchedLarge, exactSmall]).first, exactSmall)
        let apple = candidate("apple")
        let other = candidate("other", source: .netease)
        XCTAssertEqual(CoverCandidateSorter.sorted([other, apple]).first, apple)
        let larger = candidate("larger", source: .qqmusic, width: 1600, height: 1600)
        XCTAssertEqual(CoverCandidateSorter.sorted([apple, larger]).first, larger)
        XCTAssertEqual(CoverSource.netease.defaultConfidence, CoverSource.qqmusic.defaultConfidence)
        XCTAssertEqual(CoverSource.sacad.priority, CoverSource.netease.priority)
    }

    func testNetEaseRetainsOriginalURLAndOtherQueryParameters() {
        XCTAssertEqual(NetEaseCoverService.makeLargeCoverURLString(from: "https://example.test/cover.jpg"), "https://example.test/cover.jpg")
        XCTAssertEqual(NetEaseCoverService.makeLargeCoverURLString(from: "https://example.test/cover.jpg?param=1200y1200&v=2"), "https://example.test/cover.jpg?v=2")
    }

    func testSmallCoverWaitsForOtherProvidersAndBannerDoesNotEndSearch() async throws {
        let low = candidate("low", confidence: 0.99, width: 600, height: 600)
        let banner = candidate("banner", confidence: 0.99, width: 2000, height: 400)
        let high = candidate("high", source: .qqmusic, confidence: 0.92)
        let selected = try await AutomaticCoverLookup.select(providers: [
            .init(source: .appleMusic, timeout: 2, search: { [low, banner] in [low, banner] }),
            .init(source: .qqmusic, timeout: 2, search: { [high] in [high] })
        ], fallbackDelay: .milliseconds(10))
        XCTAssertEqual(selected, high)
    }

    func testHighResolutionResultCancelsDelayedFallback() async throws {
        let high = candidate("high")
        let calls = CoverLookupCallCounter()
        let selected = try await AutomaticCoverLookup.select(providers: [
            .init(source: .appleMusic, timeout: 2, search: { [high] in [high] }),
            .init(source: .qqmusic, timeout: 2, search: { await calls.increment(); return [] })
        ], fallbackDelay: .seconds(30))
        XCTAssertEqual(selected, high)
        let count = await calls.count
        XCTAssertEqual(count, 0)
    }

    func testLowResolutionFallbackStillUsesMatchBeforePixels() async throws {
        let matched = candidate("matched", source: .qqmusic, confidence: 0.99, width: 600, height: 600)
        let larger = candidate("larger", confidence: 0.8, width: 1000, height: 1000)
        let selected = try await AutomaticCoverLookup.select(providers: [
            .init(source: .appleMusic, timeout: 2, search: { [larger] in [larger] }),
            .init(source: .qqmusic, timeout: 2, search: { [matched] in [matched] })
        ], fallbackDelay: .zero)
        XCTAssertEqual(selected, matched)
    }

    /// A square of `side` pixels, its left `part` in `left` and the rest in `right`.
    private func picture(_ side: Int, _ left: NSColor, _ right: NSColor, part: Double = 0.5) throws -> Data {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
                                                    hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        right.setFill()
        NSRect(x: 0, y: 0, width: side, height: side).fill()
        left.setFill()
        NSRect(x: 0, y: 0, width: Double(side) * part, height: Double(side)).fill()
        return try XCTUnwrap(bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.7]))
    }

    func testOnlyTheSamePictureTakesThePlaceOfACover() async throws {
        let small = try XCTUnwrap(CoverLikeness(picture(300, .red, .white)))
        let same = try CoverCandidate(imageData: picture(1200, .red, .white), source: .qqmusic, sourceItemId: "same", width: 1200, height: 1200, confidence: 0.8)
        let other = try CoverCandidate(imageData: picture(1200, .blue, .yellow), source: .appleMusic, sourceItemId: "other", width: 1200, height: 1200, confidence: 0.99)
        func selected(_ current: CoverLikeness?, _ found: [CoverCandidate]) async throws -> CoverCandidate? {
            try await AutomaticCoverLookup.select(providers: [.init(source: .appleMusic, timeout: 2, search: { found })], current: current)
        }
        let withCover = try await selected(small, [other, same]), nothing = try await selected(small, [other]), without = try await selected(nil, [other, same])
        XCTAssertEqual(withCover, same)
        XCTAssertNil(nothing)
        XCTAssertEqual(without, other)
    }

    func testDarkCoversAreToldApartByTheirDrawing() throws {
        let dark = NSColor(white: 0.02, alpha: 1), less = NSColor(white: 0.08, alpha: 1)
        let one = try XCTUnwrap(CoverLikeness(picture(400, dark, less, part: 0.3))), other = try XCTUnwrap(CoverLikeness(picture(400, less, dark, part: 0.7)))
        XCTAssertTrue(one.isSamePicture(as: one))
        XCTAssertFalse(one.isSamePicture(as: other))
        XCTAssertNil(CoverLikeness(Data("no picture".utf8)))
    }

    func testFailureIsNotRecordedAsAnEmptySuccessfulSearch() async {
        do {
            _ = try await AutomaticCoverLookup.select(providers: [
                .init(source: .appleMusic, timeout: 2, search: { throw URLError(.notConnectedToInternet) })
            ])
            XCTFail("A transient failure must remain retryable")
        } catch { XCTAssertFalse(error is CancellationError) }
    }
}

private actor CoverLookupCallCounter {
    var count = 0
    func increment() { count += 1 }
}

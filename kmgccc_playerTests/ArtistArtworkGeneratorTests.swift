import AppKit
import XCTest
@testable import kmgccc_player

final class ArtistArtworkGeneratorTests: XCTestCase {
    /// The cache bills four bytes per requested pixel, so the image must not be
    /// larger or deeper than that, whatever display the test runs on.
    func testPlaceholderHasTheRequestedPixels() throws {
        let image = try XCTUnwrap(ArtistArtworkGenerator.placeholderArtwork(
            artistName: "Artist \(UUID().uuidString)", trackSources: [], pixelSide: 224
        ))
        let cgImage = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        XCTAssertEqual(cgImage.width, 224)
        XCTAssertEqual(cgImage.height, 224)
        XCTAssertEqual(cgImage.bitsPerComponent, 8)

        // Drawn, not blank: the gradient fills the corners and the name the middle.
        let bitmap = NSBitmapImageRep(cgImage: cgImage)
        XCTAssertEqual(try XCTUnwrap(bitmap.colorAt(x: 2, y: 2)).alphaComponent, 1, accuracy: 0.01)
        let middle = stride(from: 72, to: 152, by: 2).flatMap { y in
            stride(from: 30, to: 194, by: 2).compactMap { bitmap.colorAt(x: $0, y: y)?.brightnessComponent }
        }
        XCTAssertGreaterThan(try XCTUnwrap(middle.max()) - XCTUnwrap(middle.min()), 0.3)
    }

    func testRepeatedArtistCreditsSplitTheSameWay() {
        for _ in 0..<2 {
            XCTAssertEqual(LibraryNormalization.artistCanonicalNames("Alpha feat. Beta").count, 2)
            XCTAssertEqual(LibraryNormalization.artistCanonicalNames(nil), LibraryNormalization.artistCanonicalNames(""))
            XCTAssertEqual(LibraryNormalization.artistCanonicalNames("Gamma").count, 1)
        }
    }
}

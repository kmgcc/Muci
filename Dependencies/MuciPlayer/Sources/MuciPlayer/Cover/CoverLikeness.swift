//
//  CoverLikeness.swift
//  kmgccc_player
//
//  Whether two covers are the same picture in different sizes. A larger
//  cover found online takes the place of a small one only then: catalogs
//  often answer with another release of the same artist.
//

import CoreGraphics
import Foundation
import ImageIO

nonisolated struct CoverLikeness: Sendable {
    private static let side = 32

    /// Red, green and blue of `side` × `side` points, 0...255.
    private let points: [Double]
    private let light: [Double]

    init?(_ data: Data) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 256,
              ] as CFDictionary),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let side = Self.side
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        let isDrawn = bytes.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                          space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard isDrawn else { return nil }
        points = bytes.indices.filter { $0 % 4 != 3 }.map { Double(bytes[$0]) }
        light = stride(from: 0, to: bytes.count, by: 4).map {
            0.299 * Double(bytes[$0]) + 0.587 * Double(bytes[$0 + 1]) + 0.114 * Double(bytes[$0 + 2])
        }
    }

    /// Both the colours and the drawing have to agree: two dark covers are
    /// close in colour alone.
    func isSamePicture(as other: CoverLikeness) -> Bool {
        let difference = zip(points, other.points).reduce(0) { $0 + abs($1.0 - $1.1) } / Double(points.count)
        return difference < 16 && Self.correlation(light, other.light) > 0.9
    }

    private static func correlation(_ a: [Double], _ b: [Double]) -> Double {
        let count = Double(a.count), meanA = a.reduce(0, +) / count, meanB = b.reduce(0, +) / count
        var product = 0.0, squaresA = 0.0, squaresB = 0.0
        for (x, y) in zip(a, b) {
            product += (x - meanA) * (y - meanB)
            squaresA += (x - meanA) * (x - meanA)
            squaresB += (y - meanB) * (y - meanB)
        }
        // Plain areas have no drawing to compare.
        if squaresA < count, squaresB < count { return 1 }
        return squaresA > 0 && squaresB > 0 ? product / (squaresA * squaresB).squareRoot() : 0
    }
}

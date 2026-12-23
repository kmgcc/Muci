//
//  SurfaceBackedImage.swift
//  myPlayer2
//
//  kmgccc_player - Large covers that are shown without a second copy
//

import CoreGraphics
import CoreVideo
import VideoToolbox

nonisolated enum SurfaceBackedImage {
    /// Smaller covers keep their ordinary bitmap: the copy costs little there.
    static let minimumPixels = 1_000_000

    /// The same picture in an IOSurface. Core Animation shows such an image
    /// directly; it copies any other bitmap, which holds a 2048 px cover twice
    /// (2 × 16 MB) and needs a third buffer of that size while it converts.
    /// Returns the image itself if it is small, not 8-bit RGB, or on failure.
    static func make(from image: CGImage) -> CGImage {
        guard image.width * image.height >= minimumPixels, image.bitsPerComponent == 8,
              let colorSpace = image.colorSpace, colorSpace.model == .rgb else { return image }
        let attributes = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferCGImageCompatibilityKey: true,
        ] as CFDictionary
        var created: CVPixelBuffer?
        CVPixelBufferCreate(nil, image.width, image.height, kCVPixelFormatType_32BGRA, attributes, &created)
        guard let buffer = created else { return image }
        CVPixelBufferLockBaseAddress(buffer, [])
        let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer), width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        context?.setBlendMode(.copy)
        context?.interpolationQuality = .none
        context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        guard context != nil else { return image }
        CVBufferSetAttachment(buffer, kCVImageBufferCGColorSpaceKey, colorSpace, .shouldPropagate)
        var result: CGImage?
        VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &result)
        return result ?? image
    }
}

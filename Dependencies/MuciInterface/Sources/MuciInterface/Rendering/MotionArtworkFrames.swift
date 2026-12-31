//
//  MotionArtworkFrames.swift
//  kmgccc_player
//
//  The part of a cover video that is shown: its loop and its square.
//

import AVFoundation
import CoreGraphics
import CoreImage

/// AVFoundation applies MP4 edit lists, so its native timeline can differ
/// from the raw fragment timestamps recorded by the download helper.
public nonisolated enum MotionArtworkLoopRange {
    public static func load(asset: AVURLAsset, fallback: CMTimeRange) async -> CMTimeRange? {
        let tracks = try? await asset.loadTracks(withMediaType: .video)
        let trackRange: CMTimeRange?
        if let track = tracks?.first { trackRange = try? await track.load(.timeRange) }
        else { trackRange = nil }
        let duration = try? await asset.load(.duration)
        let assetRange = duration.flatMap { value -> CMTimeRange? in
            let range = CMTimeRange(start: .zero, duration: value)
            return valid(range) ? range : nil
        }
        if let trackRange, valid(trackRange) {
            let playable = assetRange.map { CMTimeRangeGetIntersection(trackRange, otherRange: $0) } ?? trackRange
            if valid(playable) { return playable }
        }
        if let assetRange { return assetRange }
        return valid(fallback) ? fallback : nil
    }

    private static func valid(_ range: CMTimeRange) -> Bool {
        range.isValid && range.start.seconds.isFinite && range.start.seconds >= 0
            && range.duration.seconds.isFinite && range.duration.seconds > 0
    }
}

public nonisolated enum MotionArtworkFrameGeometry {
    /// Crop in CI coordinates before creating a full-size CGImage. The source
    /// crop uses top-origin pixel rows; Core Image extents use a bottom origin.
    static func centerSquareCrop(_ image: CIImage) -> CIImage {
        let extent = image.extent
        guard extent.width.isFinite, extent.height.isFinite,
              extent.width > 0, extent.height > 0 else { return image }
        let width = Int(extent.width.rounded(.down))
        let height = Int(extent.height.rounded(.down))
        let side = min(width, height)
        guard side > 0 else { return image }
        let leftOffset = (width - side) / 2
        let topOffset = (height - side) / 2
        let bottomOffset = height - side - topOffset
        let crop = CGRect(
            x: extent.minX + CGFloat(leftOffset),
            y: extent.minY + CGFloat(bottomOffset),
            width: CGFloat(side),
            height: CGFloat(side)
        )
        return image.cropped(to: crop)
    }

    public static func centerSquareCrop(_ image: CGImage) -> CGImage {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0, width != height else { return image }
        let side = min(width, height)
        let rect = CGRect(
            x: (width - side) / 2,
            y: (height - side) / 2,
            width: side,
            height: side
        )
        return image.cropping(to: rect) ?? image
    }
}

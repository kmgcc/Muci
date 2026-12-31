//
//  MetalLayerDrawables.swift
//  kmgccc_player
//

import QuartzCore

extension CAMetalLayer {
    /// Frees the layer's full-size drawables while nothing is drawing into it.
    ///
    /// A layer keeps its drawables until new ones replace them: setting a new
    /// `drawableSize`, clearing `contents` or detaching the layer frees nothing.
    /// Asking for a drawable of the new size drops the spare ones, and the one on
    /// screen goes once two tiny frames were presented after it. The next frame
    /// has to set `drawableSize` again.
    @MainActor
    public func releaseDrawables() {
        guard device != nil, drawableSize.width > 1 || drawableSize.height > 1 else { return }
        drawableSize = CGSize(width: 1, height: 1)
        for _ in 0..<2 {
            autoreleasepool { nextDrawable()?.present() }
        }
    }
}

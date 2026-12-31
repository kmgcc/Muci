import AppKit
import SwiftUI

/// Authors can mark arbitrary SwiftUI controls with .skinControlRegion(). The native
/// lyric mount yields the hit to the hosting view only in these measured rectangles.
public struct SkinControlRegionKey: PreferenceKey {
    public static var defaultValue: [Anchor<CGRect>] = []
    public static func reduce(value: inout [Anchor<CGRect>], nextValue: () -> [Anchor<CGRect>]) {
        value.append(contentsOf: nextValue())
    }
}

extension View {
    public func skinControlRegion() -> some View {
        anchorPreference(key: SkinControlRegionKey.self, value: .bounds) { [$0] }
    }
}

@MainActor
public final class SkinSceneHitRegions {
    var windowRects: [CGRect] = []

    public init() {}
    func contains(_ point: CGPoint) -> Bool { windowRects.contains { $0.contains(point) } }
}

extension EnvironmentValues {
    @Entry public var skinSceneHitRegions: SkinSceneHitRegions?
}

public struct SkinSceneHitRegionBridge: NSViewRepresentable {
    public let regions: SkinSceneHitRegions
    public let rectangles: [CGRect]

    public init(regions: SkinSceneHitRegions, rectangles: [CGRect]) {
        self.regions = regions
        self.rectangles = rectangles
    }
    public func makeNSView(context: Context) -> RegionView { RegionView() }
    public func updateNSView(_ view: RegionView, context: Context) {
        view.regions = regions
        view.rectangles = rectangles
        view.publish()
    }
    public final class RegionView: NSView {
        public override var isFlipped: Bool { true }
        var regions: SkinSceneHitRegions?
        var rectangles: [CGRect] = []
        public override func hitTest(_ point: NSPoint) -> NSView? { nil }
        public override func layout() { super.layout(); publish() }
        public override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); publish() }
        func publish() {
            guard window != nil else { return }
            regions?.windowRects = rectangles.map { convert($0, to: nil) }
        }
    }
}

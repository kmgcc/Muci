import SwiftUI

/// Room for a vertical scroller beside the content instead of on top of it.
///
/// A scroller is 17pt wide in both system styles, but only the always-visible
/// style takes that width away from the content; the overlay style draws over
/// it. The two modifiers below are used as a pair so the content keeps the same
/// width in both styles, including when the user switches while a view is open.
public enum ScrollbarGutter {
    public static let width: CGFloat = 18

    fileprivate static let viewportName = "PopupKit.ScrollbarGutter.viewport"
}

extension View {
    /// Apply to the content inside a vertical `ScrollView`. The content ends
    /// `gutter` points before the scroll view's trailing edge in either scroller
    /// style. Pass 0 when the rows already keep their own text clear of the
    /// scroller and only the style difference has to go.
    public func scrollbarContentInset(_ gutter: CGFloat = ScrollbarGutter.width) -> some View {
        modifier(ScrollbarContentInset(gutter: gutter))
    }

    /// Apply to the `ScrollView` itself, after any mask. `outset` moves the
    /// scroller into the margin the surrounding surface already has, so the
    /// content stays aligned with the title and buttons around it.
    public func scrollbarViewport(outset: CGFloat = 0) -> some View {
        coordinateSpace(.named(ScrollbarGutter.viewportName))
            .padding(.trailing, -outset)
    }

    /// For a `TextEditor` on a tinted box: text keeps clear of the scroller,
    /// which sits near the box's trailing edge.
    public func textEditorScrollbarInset(_ inset: CGFloat) -> some View {
        contentMargins(.trailing, inset + 6, for: .scrollContent)
            .padding([.leading, .vertical], inset)
            .padding(.trailing, 2)
    }
}

private struct ScrollbarContentInset: ViewModifier {
    let gutter: CGFloat

    /// Width the scroller currently takes away from the content.
    @State private var reservedWidth: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .padding(.trailing, gutter - reservedWidth)
            // Exactly the width the scroll view offers, whatever the content
            // asks for, so the measurement below does not depend on the padding.
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { proxy in
                guard let viewport = proxy.bounds(of: .named(ScrollbarGutter.viewportName)) else {
                    return 0
                }
                return max(0, (viewport.width - proxy.size.width).rounded())
            } action: { newValue in
                reservedWidth = newValue
            }
    }
}

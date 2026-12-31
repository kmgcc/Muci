import AppKit
import MotionKit
import SwiftUI
import XCTest
@testable import kmgccc_player
@testable import MuciInterface

@MainActor
final class NativePagePresentationTests: XCTestCase {
    /// The reveal's completion is dropped when the page leaves its window
    /// midway; the page must still take clicks once it is back.
    func testPageTakesClicksAfterLeavingItsWindowDuringTheReveal() async throws {
        let bounds = NSRect(x: 0, y: 0, width: 400, height: 300)
        let window = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = try XCTUnwrap(window.contentView)
        let surface = NativePagePresentation.PageSurface(frame: bounds)
        content.addSubview(surface)

        surface.update(NativePagePresentation(
            revision: "library-all", colorScheme: .light, isPresented: true,
            spec: MotionTokens.standard.pageSwitch, usesSpatialMotion: true,
            content: AnyView(Color.red.contentShape(Rectangle()).onTapGesture {}),
            placeholder: AnyView(EmptyView())
        ))
        let center = NSPoint(x: bounds.midX, y: bounds.midY)
        XCTAssertNil(surface.hitTest(center), "A page still being prepared takes no clicks")

        // Masks exist only while the reveal is running.
        let deadline = Date().addingTimeInterval(5)
        while !isRevealing(surface), Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(isRevealing(surface))
        XCTAssertNotNil(surface.hitTest(center))

        surface.removeFromSuperview()
        XCTAssertFalse(isRevealing(surface))
        content.addSubview(surface)
        XCTAssertNotNil(surface.hitTest(center))
    }

    private func isRevealing(_ surface: NSView) -> Bool {
        surface.subviews.contains { $0.layer?.mask != nil }
    }
}

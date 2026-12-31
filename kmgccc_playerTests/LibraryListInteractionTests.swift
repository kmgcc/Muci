import AppKit
import XCTest
@testable import kmgccc_player
@testable import MuciLibraryPages
@testable import MuciModels

final class ListMultiselectStateTests: XCTestCase {
    func testRemovingLastSelectionEndsAutomaticModeAndKeepsManualMode() {
        var state = ListMultiselectState()
        state.updateModifiers(held: true, hasSelection: false, isAllowed: true)
        state.updateModifiers(held: false, hasSelection: true, isAllowed: true)
        state.reconcileSelection(hasSelection: false)
        XCTAssertFalse(state.isActive)
        state.beginPersistentSelection()
        state.reconcileSelection(hasSelection: false)
        XCTAssertTrue(state.isActive)
    }

    func testModifierModeExitsOnlyWhenEmptyAndUnpinned() {
        var state = ListMultiselectState()
        state.updateModifiers(held: true, hasSelection: false, isAllowed: true)
        XCTAssertTrue(state.isActive)
        state.updateModifiers(held: false, hasSelection: false, isAllowed: true)
        XCTAssertFalse(state.isActive)

        state.updateModifiers(held: true, hasSelection: false, isAllowed: true)
        state.updateModifiers(held: false, hasSelection: true, isAllowed: true)
        XCTAssertTrue(state.isActive)
        XCTAssertFalse(state.isManual)
    }

    func testToolbarPinsTemporaryModeUntilExplicitExit() {
        var state = ListMultiselectState()
        state.updateModifiers(held: true, hasSelection: false, isAllowed: true)
        XCTAssertTrue(state.toggleManually())
        XCTAssertTrue(state.isManual)
        state.updateModifiers(held: false, hasSelection: false, isAllowed: true)
        XCTAssertTrue(state.isActive)
        XCTAssertFalse(state.toggleManually())
        XCTAssertFalse(state.isManual)
    }

    func testClearResetsKeyboardAndManualOrigins() {
        var state = ListMultiselectState()
        state.beginPersistentSelection()
        state.updateModifiers(held: true, hasSelection: true, isAllowed: true)
        state.clear()
        XCTAssertFalse(state.isActive)
        XCTAssertFalse(state.isManual)
        XCTAssertFalse(state.modifiersHeld)
        state.updateModifiers(held: true, hasSelection: false, isAllowed: false)
        XCTAssertFalse(state.isActive)
    }

    func testShiftRangeUsesVisibleOrderInBothDirections() {
        let ids = (0..<5).map { _ in UUID() }
        XCTAssertEqual(ListMultiselectState.range(from: ids[3], to: ids[1], in: ids), Set(ids[1...3]))
        XCTAssertEqual(ListMultiselectState.range(from: ids[1], to: ids[4], in: ids), Set(ids[1...4]))
        XCTAssertNil(ListMultiselectState.range(from: UUID(), to: ids[1], in: ids))
    }
}

@MainActor
final class LibraryTrackDragTests: XCTestCase {
    func testDropHitIsLimitedToTargetBoundsWhenVisibleRectExtendsAcrossPane() {
        let bounds = CGRect(x: 0, y: 0, width: 500, height: 64)
        let pane = CGRect(x: -100, y: -600, width: 800, height: 800)
        XCTAssertFalse(LibraryTrackDragGeometry.containsDropPoint(
            CGPoint(x: 250, y: -200), bounds: bounds, visibleRect: pane, cornerRadius: 32
        ))
        XCTAssertFalse(LibraryTrackDragGeometry.containsDropPoint(
            CGPoint(x: 550, y: 32), bounds: bounds, visibleRect: pane, cornerRadius: 32
        ))
        XCTAssertTrue(LibraryTrackDragGeometry.containsDropPoint(
            CGPoint(x: 250, y: 32), bounds: bounds, visibleRect: pane, cornerRadius: 32
        ))
    }

    func testMiniPlayerRoundedCornersAndClippedRowsRejectDrops() {
        let bounds = CGRect(x: 0, y: 0, width: 500, height: 64)
        XCTAssertFalse(LibraryTrackDragGeometry.containsDropPoint(
            CGPoint(x: 1, y: 1), bounds: bounds, visibleRect: bounds, cornerRadius: 32
        ))
        XCTAssertFalse(LibraryTrackDragGeometry.containsDropPoint(
            CGPoint(x: 250, y: 50), bounds: bounds,
            visibleRect: CGRect(x: 0, y: 0, width: 500, height: 30), cornerRadius: 0
        ))
    }

    func testFlippedAndUnflippedHostsMapCardAndPointerToSameTopLeftSpace() {
        let bounds = CGRect(x: 10, y: 20, width: 800, height: 600)
        let topLeftCard = CGRect(x: 40, y: 80, width: 500, height: 60)
        for isFlipped in [true, false] {
            let rect = CGRect(
                x: 50, y: isFlipped ? 100 : 480, width: 500, height: 60
            )
            let point = CGPoint(x: 300, y: rect.midY)
            let mappedRect = LibraryTrackDragGeometry.topLeftRect(rect, in: bounds, isFlipped: isFlipped)
            let mappedPoint = LibraryTrackDragGeometry.topLeftPoint(point, in: bounds, isFlipped: isFlipped)
            XCTAssertEqual(mappedRect, topLeftCard)
            XCTAssertEqual(mappedPoint.y, mappedRect.midY)
        }
    }

    func testSinkPivotRemainsAtDestinationOutsideTheCard() {
        let card = CGRect(x: 300, y: 120, width: 600, height: 100)
        for target in [CGPoint(x: 40, y: 360), CGPoint(x: 500, y: 700)] {
            let pivot = LibraryTrackDragGeometry.sinkAnchor(at: target, in: card)
            XCTAssertEqual(card.minX + pivot.x * card.width, target.x, accuracy: 0.001)
            XCTAssertEqual(card.minY + pivot.y * card.height, target.y, accuracy: 0.001)
        }
    }

    func testDragUsesVisibleSelectionOrderAndUnselectedRowIsIndependent() {
        let ids = (0..<6).map { _ in UUID() }
        let selected = Set([ids[4], ids[1], ids[3]])
        XCTAssertEqual(
            LibraryTrackDragPayload.draggedIDs(startingAt: ids[3], selectedIDs: selected, orderedIDs: ids),
            [ids[1], ids[3], ids[4]]
        )
        XCTAssertEqual(
            LibraryTrackDragPayload.draggedIDs(startingAt: ids[0], selectedIDs: selected, orderedIDs: ids),
            [ids[0]]
        )
    }

    func testDragPayloadPreservesSourceAndDeduplicatesWithoutLosingOrder() {
        let ids = (0..<3).map { _ in UUID() }
        let payload = LibraryTrackDragPayload(
            sessionID: UUID(), sourceSelectionIdentity: "album/example", trackIDs: ids + [ids[0]]
        )
        XCTAssertEqual(payload.trackIDs, ids)
        XCTAssertEqual(payload.sourceSelectionIdentity, "album/example")
    }

    func testDropRoutingPrefersPlaylistRowAndExcludesHiddenOrDetachedTargets() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        window.contentView = container
        let group = LibraryTrackDropAnchorView(frame: NSRect(x: 0, y: 0, width: 220, height: 400))
        group.performDrop = { _ in false }
        container.addSubview(group)
        let playlist = LibraryTrackDropAnchorView(frame: NSRect(x: 8, y: 100, width: 200, height: 38))
        playlist.target = .playlist(UUID().uuidString)
        playlist.performDrop = { _ in true }
        container.addSubview(playlist)
        let session = window.libraryTrackDragSession
        session.register(group)
        session.register(playlist)
        let point = container.convert(NSPoint(x: 50, y: 118), to: nil)
        XCTAssertTrue(session.destination(atWindowPoint: point) === playlist)
        playlist.isHidden = true
        XCTAssertTrue(session.destination(atWindowPoint: point) === group)
        playlist.isHidden = false
        playlist.removeFromSuperview()
        XCTAssertTrue(session.destination(atWindowPoint: point) === group)
        let miniPlayer = LibraryTrackDropAnchorView(frame: NSRect(x: 240, y: 10, width: 340, height: 64))
        miniPlayer.target = .playNow
        miniPlayer.cornerRadius = 32
        miniPlayer.performDrop = { _ in true }
        container.addSubview(miniPlayer)
        session.register(miniPlayer)
        XCTAssertNil(session.destination(atWindowPoint: container.convert(NSPoint(x: 400, y: 118), to: nil)))
        XCTAssertTrue(session.destination(atWindowPoint: container.convert(NSPoint(x: 400, y: 42), to: nil)) === miniPlayer)
    }

    func testDropRoutingUsesVisiblePartOfClippedPlaylistRow() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let clip = NSClipView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        window.contentView?.addSubview(clip)
        let document = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 400))
        clip.documentView = document
        let playlist = LibraryTrackDropAnchorView(frame: NSRect(x: 0, y: 80, width: 200, height: 40))
        playlist.target = .playlist(UUID().uuidString)
        playlist.performDrop = { _ in true }
        document.addSubview(playlist)
        let session = window.libraryTrackDragSession
        session.register(playlist)
        XCTAssertTrue(session.destination(atWindowPoint: document.convert(NSPoint(x: 20, y: 90), to: nil)) === playlist)
        XCTAssertNil(session.destination(atWindowPoint: document.convert(NSPoint(x: 20, y: 110), to: nil)))
    }

    func testPlayDropKeepsUpcomingQueueAndMakesSelectionSequential() {
        let tracks = (0..<6).map { Track(title: "Song \($0)") }
        let plan = LibraryTrackPlaybackDropPlan(
            tracks: [tracks[4], tracks[2], tracks[4], tracks[5]],
            currentTrackID: tracks[1].id,
            existingQueue: Array(tracks.prefix(5))
        )
        XCTAssertEqual(plan.initialQueue.map(\.id), [tracks[4].id, tracks[3].id])
        XCTAssertEqual(plan.playNext.map(\.id), [tracks[2].id, tracks[5].id])
    }

    func testPlayDropSkipsMissingTracksAndExternalPlaybackStartsFresh() {
        let missing = Track(title: "Missing", availability: .missing)
        let first = Track(title: "First")
        let second = Track(title: "Second")
        let plan = LibraryTrackPlaybackDropPlan(
            tracks: [missing, first, second], currentTrackID: nil,
            existingQueue: [Track(title: "Old local song")]
        )
        XCTAssertEqual(plan.initialQueue.map(\.id), [first.id])
        XCTAssertEqual(plan.playNext.map(\.id), [second.id])
        XCTAssertTrue(LibraryTrackPlaybackDropPlan(tracks: [missing], currentTrackID: nil, existingQueue: []).initialQueue.isEmpty)
    }
}

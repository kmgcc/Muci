//
//  MenuBarSlotMotion.swift
//  myPlayer2
//
//  Width motion of the menu bar item, mirrored from how macOS moves it.
//
//  Since macOS 26 the menu bar is laid out by a separate system process. Setting
//  `NSStatusItem.length` resizes the slot at once from its LEFT edge and then slides
//  the slot, together with every item left of it, to its final place on a system
//  spring. The slot's on-screen position during that slide is never reported back.
//
//  This model commits each length change once and replays the same spring locally, so
//  the capsule can keep its right edge fixed while its left edge travels with the
//  neighbouring items.
//

import CoreGraphics
import Foundation

public nonisolated struct MenuBarSlotMotion {

    /// Spring the system uses to slide menu bar items, fitted from 60 fps captures on
    /// macOS 27 (duration 0.5, bounce 0.15, residual about 0.5 %).
    private enum SystemSlide {
        static let angularFrequency = 2 * Double.pi / 0.5
        static let dampingRatio = 0.85
        /// Time between setting the length and the slide becoming visible.
        static let latency: TimeInterval = 0.05
    }

    /// Every length change makes AppKit re-snapshot the item for all Spaces and displays,
    /// which blocks the main thread. A transition therefore commits its final length once;
    /// this spacing only matters while a setting is being dragged.
    private static let commitInterval: TimeInterval = 0.1
    private static let integrationStep: TimeInterval = 0.002

    private struct Commit {
        let time: TimeInterval
        let length: Double
    }

    /// Last length handed to `NSStatusItem`.
    public private(set) var committedLength: Double
    /// Length the slot is heading for.
    public private(set) var targetLength: Double
    /// Distance between the slot's visible left edge and its fixed right edge.
    public private(set) var extent: Double

    private var extentVelocity = 0.0
    private var slideTarget: Double
    private var pendingCommits: [Commit] = []
    private var lastCommitTime: TimeInterval = -.infinity
    private var lastTime: TimeInterval?

    public init(length: Double) {
        committedLength = length
        targetLength = length
        extent = length
        slideTarget = length
    }

    public var isMoving: Bool { lastTime != nil }

    public mutating func snap(to length: Double) {
        self = MenuBarSlotMotion(length: length)
    }

    /// Continues from the current value and velocity, so an interrupted change never restarts.
    public mutating func retarget(to length: Double, at time: TimeInterval) {
        targetLength = length
        if lastTime == nil { lastTime = time }
    }

    /// Advances to `time` and returns a new slot length when one should be committed.
    public mutating func advance(to time: TimeInterval) -> Double? {
        guard let previous = lastTime else { return nil }

        var commit: Double?
        if targetLength != committedLength, time - lastCommitTime >= Self.commitInterval {
            committedLength = targetLength
            lastCommitTime = time
            pendingCommits.append(Commit(time: time + SystemSlide.latency, length: targetLength))
            commit = targetLength
        }

        integrate(from: previous, to: max(previous, time))
        lastTime = max(previous, time)

        if targetLength == committedLength, pendingCommits.isEmpty,
           abs(extent - slideTarget) < 0.2, abs(extentVelocity) < 2 {
            extent = slideTarget
            extentVelocity = 0
            lastTime = nil
        }
        return commit
    }

    private mutating func integrate(from start: TimeInterval, to end: TimeInterval) {
        // After a long pause (display asleep) the slide has finished off screen.
        guard end - start < 1 else {
            pendingCommits.removeAll()
            slideTarget = committedLength
            extent = committedLength
            extentVelocity = 0
            return
        }
        let omega = SystemSlide.angularFrequency
        var time = start
        while time < end {
            let step = min(Self.integrationStep, end - time)
            time += step
            while let next = pendingCommits.first, next.time <= time {
                slideTarget = next.length
                pendingCommits.removeFirst()
            }
            let acceleration = omega * omega * (slideTarget - extent)
                - 2 * SystemSlide.dampingRatio * omega * extentVelocity
            extentVelocity += acceleration * step
            extent += extentVelocity * step
        }
    }
}

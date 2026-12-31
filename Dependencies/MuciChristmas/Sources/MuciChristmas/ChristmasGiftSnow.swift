//
//  ChristmasGiftSnow.swift
//  kmgccc_player
//

import Foundation

/// The mini player's top edge is flat, so parcels stand upright on it:
/// azimuth is a horizontal offset in scene radii instead of a rim angle.
public nonisolated enum ChristmasGround {
    public static let isFlat = true
}

/// No height from the moving snowbank is used to place a present. Its foot is a
/// short chord of the bare disc, and its local x axis follows the tangent.
/// Gifts can be dragged along the rim, rocking and plowing through the snow.
nonisolated struct ChristmasGift: Sendable, Equatable {
    typealias Point = SIMD2<Double>
    enum Kind: Sendable { case companion, left, right }

    let kind: Kind
    let variant: UInt64
    let size: Double
    private(set) var azimuth: Double
    private(set) var tilt: Double = 0
    private(set) var lift: Double = 0
    private(set) var angle: Double
    private(set) var anchor: Point
    let scale: Point
    private var tangent, up: Point
    private var loads = SIMD4<Double>.zero

    init(kind: Kind, variant: UInt64, size: Double, azimuth: Double) {
        self.kind = kind
        self.variant = variant
        self.size = size
        self.azimuth = azimuth
        angle = ChristmasGround.isFlat ? 0 : -azimuth
        let stretch = 0.74 + Double((variant >> 5) & 15) * 0.033
        let width = size * stretch
        scale = Point(variant & 2 == 0 ? -width : width, size * (1.19 - 0.16 * stretch))
        let halfFoot = 0.51 * width
        if ChristmasGround.isFlat {
            up = Point(0, 1)
            tangent = Point(1, 0)
            anchor = Point(azimuth, 1 - 0.0015)
        } else {
            up = Point(sin(azimuth), cos(azimuth))
            tangent = Point(up.y, -up.x)
            anchor = up * (sqrt(1 - halfFoot * halfFoot) - 0.0015)
        }

        // Like the crown and boughs, the first frame has seen a little snow.
        // This is part of the initial mass budget, not a per-tick refill.
        let start = variant & 16 == 0 ? 0 : 2
        let dust = capacity * (0.08 + 0.06 * Double((variant >> 24) & 15) / 15)
        loads[start] = dust * 0.63
        loads[start + 1] = dust * 0.37
    }

    var halfAngularWidth: Double { 0.51 * abs(scale.x) }

    fileprivate mutating func setPose(azimuth: Double, tilt: Double, lift: Double) {
        self.azimuth = azimuth
        self.tilt = tilt
        self.lift = lift
        let flat = ChristmasGround.isFlat
        self.angle = (flat ? 0 : -azimuth) + tilt
        let radialUp = flat ? Point(0, 1) : Point(sin(azimuth), cos(azimuth))
        let halfFoot = 0.51 * abs(scale.x)
        anchor = flat
            ? Point(azimuth, 1 - 0.0015 + lift)
            : radialUp * (sqrt(max(0.01, 1 - halfFoot * halfFoot)) - 0.0015 + lift)
        if abs(tilt) < 1e-12 {
            up = radialUp
            tangent = Point(up.y, -up.x)
        } else {
            let c = cos(angle), s = sin(angle)
            tangent = Point(c, s)
            up = Point(-s, c)
        }
    }

    func world(_ p: Point) -> Point {
        anchor + tangent * (p.x * scale.x) + up * (p.y * scale.y)
    }

    func local(_ p: Point) -> Point {
        let d = p - anchor
        return Point(d.x * tangent.x + d.y * tangent.y, d.x * up.x + d.y * up.y) / scale
    }

    func contains(discPoint p: Point, padding: Double = 0.025) -> Bool {
        let q = local(p)
        let padX = padding / max(0.02, abs(scale.x))
        let padY = padding / max(0.02, scale.y)
        return abs(q.x) <= 0.56 + padX && q.y >= -0.08 - padY && q.y <= 1.04 + padY
    }

    // Four equal-width strips hold area in disc radii squared. At a shared
    // edge use the average of its neighbours: integrating the interpolated
    // profile as trapezoids gives back the exact amount that landed.
    static let lid: [Point] = [
        Point(-0.48, 0.632), Point(-0.24, 0.791), Point(0, 0.772),
        Point(0.24, 0.748), Point(0.48, 0.715)
    ]
    private var stripWidth: Double { 0.24 * abs(scale.x) }
    var capacity: Double { 4 * stripWidth * min(0.028, 0.23 * scale.y) }
    var mass: Double { loads.sum() }

    func roof(_ i: Int) -> Point {
        let area = 0.5 * (loads[max(0, i - 1)] + loads[min(3, i)])
        return Self.lid[i] + Point(0, area / (stripWidth * scale.y))
    }

    /// Sweep the whole segment in painted box space. This handles a sloping,
    /// mirrored lid, lateral drift and a long step that crosses several strips.
    fileprivate func hit(from: Point, to: Point) -> (time: Double, strip: Int, localPoint: Point)? {
        let a = local(from), b = local(to)
        guard min(a.y, b.y) <= 1.03, max(a.y, b.y) >= 0.63,
              min(a.x, b.x) <= 0.48, max(a.x, b.x) >= -0.48 else { return nil }
        var first: (time: Double, strip: Int, localPoint: Point)?
        var p = roof(0)
        for i in 0..<4 {
            let q = roof(i + 1)
            let slope = (q.y - p.y) / (q.x - p.x)
            let start = a.y - p.y - (a.x - p.x) * slope
            let end = b.y - p.y - (b.x - p.x) * slope
            if start >= 0 && end < 0 {
                let t = start / (start - end)
                let u = a.x + (b.x - a.x) * t
                if u >= p.x - 1e-12, u <= q.x + 1e-12, t < (first?.time ?? .infinity) {
                    let y = p.y + (u - p.x) * slope
                    first = (t, i, Point(u, y))
                }
            }
            p = q
        }
        return first
    }

    fileprivate mutating func settle(_ amount: Double, in strip: Int) {
        let limit = capacity / 4
        var remaining = amount
        for distance in 0..<4 {
            for i in 0..<4 where abs(i - strip) == distance {
                let added = min(remaining, max(0, limit - loads[i]))
                loads[i] += added
                remaining -= added
                if remaining <= 0 { return }
            }
        }
    }

    /// Shed loose snow from the gift lid during vigorous dragging or bumps.
    fileprivate mutating func shed(fraction: Double) -> (position: Point, area: Double)? {
        let f = min(0.85, max(0, fraction))
        guard f > 0.01, mass > 1e-6 else { return nil }
        var shedArea = 0.0
        var weightedU = 0.0
        for i in 0..<4 where loads[i] > 1e-7 {
            let take = loads[i] * f
            loads[i] -= take
            shedArea += take
            let u = 0.5 * (Self.lid[i].x + Self.lid[i + 1].x)
            weightedU += u * take
        }
        guard shedArea > 1e-7 else { return nil }
        let u = weightedU / shedArea
        return (world(Point(u, 0.80)), shedArea)
    }
}

public nonisolated struct ChristmasGiftSnowFrame: Sendable, Equatable {
    let daySeed: UInt64
    fileprivate(set) var gifts: [ChristmasGift]
    var mass: Double { gifts.reduce(0) { $0 + $1.mass } }
}

nonisolated struct ChristmasGiftStepResult: Sendable {
    struct Plow: Sendable {
        let fromAngle, toAngle, halfWidth, speed: Double
    }
    struct Shed: Sendable {
        let position, velocity: SIMD2<Double>
        let area: Double
    }
    var plows: [Plow] = []
    var shed: [Shed] = []
    var treeNudge: Double = 0
}

/// Stable, independently seeded parcels. Restoring a window, changing the
/// lighting or shaking off the surrounding bank never rerolls their layout.
/// Parcels can be grabbed and slid along the disc rim, colliding with each
/// other and plowing the snowbank ahead of them.
nonisolated struct ChristmasGiftSnowSimulation {
    private struct BodyState {
        var azimuthVelocity = 0.0
        var tiltVelocity = 0.0
        var liftVelocity = 0.0
    }

    private(set) var frame: ChristmasGiftSnowFrame
    private var states: [BodyState]
    private var draggedIndex: Int?
    private var dragTargetAzimuth = 0.0
    private var dragTargetLift = 0.0
    private var dragGrabOffset = 0.0
    private var windowVelocity = SIMD2<Double>.zero
    private var leftBound: Double = -0.58
    private var rightBound: Double = 0.58

    init(daySeed: UInt64 = 25) {
        let salt = Self.mix(daySeed)
        let left = Self.mix(salt &+ 19), right = Self.mix(salt &+ 121)
        let small = Self.mix(salt &+ 55)
        var gifts = [ChristmasGift]()
        if left >> 56 >= 76 {
            let stagger = Double(left & 15) / 15
            let paired = small >> 56 >= 138
            if paired {
                gifts.append(ChristmasGift(kind: .companion, variant: small, size: 0.080,
                                           azimuth: -0.217 - 0.008 * stagger))
            }
            let angle = paired ? -0.344 - 0.022 * stagger : -0.275 - 0.077 * stagger
            gifts.append(ChristmasGift(kind: .left, variant: left, size: 0.107 + 0.026 * stagger,
                                       azimuth: angle))
        }
        if right >> 56 >= 84 {
            let size = 0.105 + 0.057 * Double((right >> 9) & 15) / 15
            gifts.append(ChristmasGift(kind: .right, variant: right, size: size,
                                       azimuth: 0.218 + 0.102 * Double(right & 15) / 15))
        }
        // 保证每天地上至少有 1 个随机颜色与位置的礼盒。
        if gifts.isEmpty {
            let fallback = Self.mix(salt &+ 307)
            let onRight = (fallback & 1) == 0
            let stagger = Double((fallback >> 4) & 15) / 15
            let size = 0.108 + 0.042 * Double((fallback >> 9) & 15) / 15
            if onRight {
                gifts.append(ChristmasGift(kind: .right, variant: fallback, size: size,
                                           azimuth: 0.218 + 0.095 * stagger))
            } else {
                gifts.append(ChristmasGift(kind: .left, variant: fallback, size: size,
                                           azimuth: -0.265 - 0.085 * stagger))
            }
        }
        frame = ChristmasGiftSnowFrame(daySeed: daySeed, gifts: gifts)
        states = Array(repeating: BodyState(), count: gifts.count)
    }

    mutating func setDay(_ daySeed: UInt64) {
        if daySeed != frame.daySeed {
            let l = leftBound, r = rightBound
            self = Self(daySeed: daySeed)
            leftBound = l
            rightBound = r
        }
    }

    mutating func setBarBounds(leftEdge: Double, rightEdge: Double) {
        guard leftEdge.isFinite, rightEdge.isFinite else { return }
        leftBound = min(-0.55, leftEdge)
        rightBound = max(0.40, rightEdge)
        for i in frame.gifts.indices {
            let g = frame.gifts[i]
            let lo = leftBound + g.halfAngularWidth * 0.45
            let hi = rightBound - g.halfAngularWidth * 0.45
            let clamped = min(hi, max(lo, g.azimuth))
            if abs(clamped - g.azimuth) > 1e-6 {
                frame.gifts[i].setPose(azimuth: clamped, tilt: g.tilt, lift: g.lift)
            }
        }
    }

    var activeDraggedGift: Int? { draggedIndex }

    /// Front-most gift containing `discPoint`.
    func hitTest(discPoint: SIMD2<Double>) -> Int? {
        // Right parcel is drawn in front, then left, then companion.
        let order = frame.gifts.indices.sorted { a, b in
            let rankA = frame.gifts[a].kind == .right ? 2 : frame.gifts[a].kind == .left ? 1 : 0
            let rankB = frame.gifts[b].kind == .right ? 2 : frame.gifts[b].kind == .left ? 1 : 0
            return rankA > rankB
        }
        for i in order where frame.gifts[i].contains(discPoint: discPoint) {
            return i
        }
        return nil
    }

    mutating func beginDrag(giftIndex: Int, at discPoint: SIMD2<Double>) {
        guard frame.gifts.indices.contains(giftIndex) else { return }
        draggedIndex = giftIndex
        let cursorAngle = ChristmasGround.isFlat ? discPoint.x : atan2(discPoint.x, max(0.05, discPoint.y))
        dragGrabOffset = frame.gifts[giftIndex].azimuth - cursorAngle
        dragTargetAzimuth = frame.gifts[giftIndex].azimuth
        dragTargetLift = ChristmasGround.isFlat ? 0.022 : 0.008
    }

    mutating func updateDrag(to discPoint: SIMD2<Double>) {
        guard let idx = draggedIndex, frame.gifts.indices.contains(idx) else { return }
        let cursorAngle = ChristmasGround.isFlat ? discPoint.x : atan2(discPoint.x, max(0.05, discPoint.y))
        let halfW = frame.gifts[idx].halfAngularWidth * 0.45
        let lo = ChristmasGround.isFlat ? (leftBound + halfW) : -0.58
        let hi = ChristmasGround.isFlat ? (rightBound - halfW) : 0.58
        dragTargetAzimuth = min(hi, max(lo, cursorAngle + dragGrabOffset))
        let radial = ChristmasGround.isFlat ? discPoint.y : hypot(discPoint.x, discPoint.y)
        if ChristmasGround.isFlat {
            dragTargetLift = min(0.62, max(0, (radial - 1.04) * 0.88))
        } else {
            dragTargetLift = min(0.048, max(0, (radial - 1.07) * 0.24))
        }
    }

    mutating func endDrag() {
        draggedIndex = nil
        dragTargetLift = 0
    }

    /// Advance movable gift physics: spring grab, rim sliding, snow drag, tilt/rock,
    /// gift-to-gift collisions, and lid snow shedding.
    mutating func advance(dt: Double, windowDeltaX: Double = 0, windowDeltaY: Double = 0,
                          snowDepthAt: (Double) -> Double) -> ChristmasGiftStepResult {
        var result = ChristmasGiftStepResult()
        guard dt.isFinite, dt > 0, !frame.gifts.isEmpty else { return result }
        let duration = min(0.1, dt)
        let steps = max(1, Int(ceil(duration * 120)))
        let h = duration / Double(steps)
        func velocity(_ delta: Double) -> Double {
            guard delta.isFinite, dt <= 0.25 else { return 0 }
            return min(10, max(-10, delta / max(dt, 1 / 240)))
        }
        let targetWinVel = SIMD2(velocity(windowDeltaX), velocity(windowDeltaY))
        let smoothing = 1 - exp(-h / 0.055)

        let hasMotion = draggedIndex != nil
            || abs(windowDeltaX) > 1e-6 || abs(windowDeltaY) > 1e-6
            || states.contains { abs($0.azimuthVelocity) > 1e-5 || abs($0.tiltVelocity) > 1e-5 || abs($0.liftVelocity) > 1e-5 }
            || frame.gifts.contains { abs($0.tilt) > 1e-5 || $0.lift > 1e-5 }
        guard hasMotion else { return result }

        let initialAzimuths = frame.gifts.map(\.azimuth)
        var maxSpeeds = Array(repeating: 0.0, count: frame.gifts.count)

        for _ in 0..<steps {
            let winImpulse = (targetWinVel - windowVelocity) * smoothing
            windowVelocity += winImpulse
            let winAccelX = winImpulse.x / h

            for i in frame.gifts.indices {
                var g = frame.gifts[i]
                var st = states[i]
                let oldAz = g.azimuth
                let leadAngle = g.azimuth + (st.azimuthVelocity >= 0 ? 1 : -1) * (g.halfAngularWidth + 0.02)
                let groundContact = g.lift < 0.06
                let snowAhead = groundContact ? snowDepthAt(leadAngle) : 0
                let snowDrag = groundContact ? (3.6 + snowAhead * 110.0) : 0.9

                if draggedIndex == i {
                    let error = dragTargetAzimuth - g.azimuth
                    let accel = error * 230 - st.azimuthVelocity * (22 + snowAhead * 55)
                    st.azimuthVelocity += accel * h
                    let liftError = dragTargetLift - g.lift
                    st.liftVelocity += (liftError * 190 - st.liftVelocity * 20) * h
                    // Tilt leans subtly with drag acceleration and snow resistance.
                    let targetTilt = min(0.24, max(-0.24, -st.azimuthVelocity * 0.14 - (st.azimuthVelocity > 0 ? 1 : -1) * snowAhead * 1.4 * min(1, abs(st.azimuthVelocity))))
                    st.tiltVelocity += ((targetTilt - g.tilt) * 160 - st.tiltVelocity * 16) * h
                } else {
                    // Free sliding under Coulomb friction + snow plow resistance.
                    if abs(st.azimuthVelocity) > 1e-4 {
                        let friction = snowDrag * (st.azimuthVelocity > 0 ? 1 : -1)
                        let nextV = st.azimuthVelocity - friction * h
                        if nextV * st.azimuthVelocity <= 0 {
                            st.azimuthVelocity = 0
                        } else {
                            st.azimuthVelocity = nextV
                        }
                    } else {
                        st.azimuthVelocity = 0
                    }
                    // Gravity returns lifted gift smoothly to the disc with a soft settle.
                    if g.lift > 0 || st.liftVelocity != 0 {
                        st.liftVelocity -= 5.3 * h
                        var newLift = g.lift + st.liftVelocity * h
                        if newLift <= 0 {
                            newLift = 0
                            if st.liftVelocity < -0.12 {
                                st.tiltVelocity += (g.variant & 1 == 0 ? 1 : -1) * min(2.2, abs(st.liftVelocity) * 0.95)
                                st.liftVelocity = -st.liftVelocity * 0.22
                            } else {
                                st.liftVelocity = 0
                            }
                        }
                        g.setPose(azimuth: g.azimuth, tilt: g.tilt, lift: newLift)
                    }
                    // Window shake induces subtle inertial rock on resting gifts without drifting them.
                    let shakeTorque = abs(winAccelX) > 6.5 ? -winAccelX * 0.032 : 0
                    st.tiltVelocity += (-g.tilt * 145 - st.tiltVelocity * 14 + shakeTorque) * h
                }

                let halfW = g.halfAngularWidth * 0.45
                let lo = ChristmasGround.isFlat ? (leftBound + halfW) : -0.60
                let hi = ChristmasGround.isFlat ? (rightBound - halfW) : 0.60
                let rawAz = g.azimuth + st.azimuthVelocity * h
                let newAz = min(hi, max(lo, rawAz))
                if (rawAz <= lo && st.azimuthVelocity < 0) || (rawAz >= hi && st.azimuthVelocity > 0) {
                    st.azimuthVelocity *= -0.25
                }
                let newTilt = min(0.32, max(-0.32, g.tilt + st.tiltVelocity * h))
                let maxLift = ChristmasGround.isFlat ? 0.72 : 0.065
                let newLift = draggedIndex == i ? max(0, min(maxLift, g.lift + st.liftVelocity * h)) : g.lift

                g.setPose(azimuth: newAz, tilt: abs(newTilt) < 1e-6 && abs(st.tiltVelocity) < 1e-5 ? 0 : newTilt,
                          lift: newLift < 1e-6 && abs(st.liftVelocity) < 1e-5 ? 0 : newLift)

                // Brushing past the tree trunk nudges the tree!
                let trunkAngle = -0.055
                if abs(st.azimuthVelocity) > 0.12,
                   (oldAz - trunkAngle) * (newAz - trunkAngle) <= 0 || abs(newAz - trunkAngle) < g.halfAngularWidth * 0.7 {
                    result.treeNudge += st.azimuthVelocity * h * 1.8
                }

                // Vigorous motion sheds a bit of lid snow as real falling clumps.
                if abs(st.azimuthVelocity) > 1.35, g.mass > 1e-5,
                   let dropped = g.shed(fraction: min(0.35, (abs(st.azimuthVelocity) - 1.25) * h * 2.2)) {
                    let tangent = ChristmasGround.isFlat ? SIMD2(1, 0) : SIMD2(cos(g.azimuth), -sin(g.azimuth))
                    let vel = tangent * (st.azimuthVelocity * 0.55) + SIMD2(0, 0.22)
                    result.shed.append(.init(position: dropped.position, velocity: vel, area: dropped.area))
                }

                maxSpeeds[i] = max(maxSpeeds[i], abs(st.azimuthVelocity))
                frame.gifts[i] = g
                states[i] = st
            }

            // Pairwise gift-to-gift elastic-damped collision along the rim arc!
            if frame.gifts.count > 1 {
                for i in 0..<frame.gifts.count {
                    for j in (i + 1)..<frame.gifts.count {
                        let a = frame.gifts[i], b = frame.gifts[j]
                        // Lifted gift can be carried cleanly over another parcel on the bar.
                        guard abs(a.lift - b.lift) <= 0.11 else { continue }
                        let minSep = a.halfAngularWidth + b.halfAngularWidth + 0.014
                        let diff = b.azimuth - a.azimuth
                        let absDiff = abs(diff)
                        guard absDiff < minSep else { continue }
                        let sign: Double = diff >= 0 ? 1 : -1
                        let overlap = minSep - absDiff
                        let massA = a.size * a.size, massB = b.size * b.size
                        let invA = draggedIndex == i ? 0.12 : 1.0 / max(0.004, massA)
                        let invB = draggedIndex == j ? 0.12 : 1.0 / max(0.004, massB)
                        let invSum = invA + invB
                        let loA = ChristmasGround.isFlat ? (leftBound + a.halfAngularWidth * 0.45) : -0.60
                        let hiA = ChristmasGround.isFlat ? (rightBound - a.halfAngularWidth * 0.45) : 0.60
                        let loB = ChristmasGround.isFlat ? (leftBound + b.halfAngularWidth * 0.45) : -0.60
                        let hiB = ChristmasGround.isFlat ? (rightBound - b.halfAngularWidth * 0.45) : 0.60
                        let azA = min(hiA, max(loA, a.azimuth - sign * overlap * (invA / invSum)))
                        let azB = min(hiB, max(loB, b.azimuth + sign * overlap * (invB / invSum)))
                        frame.gifts[i].setPose(azimuth: azA, tilt: a.tilt, lift: a.lift)
                        frame.gifts[j].setPose(azimuth: azB, tilt: b.tilt, lift: b.lift)

                        let relV = (states[j].azimuthVelocity - states[i].azimuthVelocity) * sign
                        if relV < 0 {
                            let restitution = 0.28
                            let impulse = -(1 + restitution) * relV / invSum
                            states[i].azimuthVelocity -= impulse * invA * sign
                            states[j].azimuthVelocity += impulse * invB * sign
                            // Cute physical knock tilt on impact.
                            let knock = min(1.8, abs(relV) * 1.1)
                            states[i].tiltVelocity += sign * knock
                            states[j].tiltVelocity -= sign * knock
                        }
                    }
                }
            }
        }

        for i in frame.gifts.indices {
            let moved = frame.gifts[i].azimuth - initialAzimuths[i]
            if abs(moved) > 1e-4 && frame.gifts[i].lift < 0.06 {
                result.plows.append(.init(
                    fromAngle: initialAzimuths[i],
                    toAngle: frame.gifts[i].azimuth,
                    halfWidth: frame.gifts[i].halfAngularWidth,
                    speed: (moved >= 0 ? 1 : -1) * max(maxSpeeds[i], abs(moved) / duration)
                ))
            }
        }
        return result
    }

    /// Called only for flakes that passed the tree. Leave a whole flake with
    /// the atmospheric solver if the first roof cannot hold all of its mass.
    mutating func interceptFlake(from: SIMD2<Double>, to: SIMD2<Double>, mass: Double) -> Bool {
        interceptFlakeContact(from: from, to: to, mass: mass)?.accumulated == true
    }

    struct FlakeContact: Sendable, Equatable {
        let giftIndex: Int
        let localPoint: SIMD2<Double>
        let accumulated: Bool
    }

    mutating func interceptFlakeContact(from: SIMD2<Double>, to: SIMD2<Double>, mass: Double) -> FlakeContact? {
        guard mass.isFinite, mass > 0, from.y > to.y, to.y <= 1.24, from.y >= 0.85,
              from.x.isFinite, to.x.isFinite, from.y.isFinite, to.y.isFinite else { return nil }
        var first: (time: Double, gift: Int, strip: Int, localPoint: SIMD2<Double>)?
        for i in frame.gifts.indices {
            if let hit = frame.gifts[i].hit(from: from, to: to), hit.time < (first?.time ?? .infinity) {
                first = (hit.time, i, hit.strip, hit.localPoint)
            }
        }
        guard let first else { return nil }
        guard mass <= frame.gifts[first.gift].capacity - frame.gifts[first.gift].mass else {
            return FlakeContact(giftIndex: first.gift, localPoint: first.localPoint, accumulated: false)
        }
        frame.gifts[first.gift].settle(mass, in: first.strip)
        return FlakeContact(giftIndex: first.gift, localPoint: first.localPoint, accumulated: true)
    }

    private static func mix(_ key: UInt64) -> UInt64 {
        var x = key &+ 0x9E37_79B9_7F4A_7C15
        x = (x ^ (x >> 30)) &* 0xBF58_476D_1CE4_E5B9
        x = (x ^ (x >> 27)) &* 0x94D0_49BB_1331_11EB
        return x ^ (x >> 31)
    }
}

/// A daily paper assortment, independent of snow, clock animation and lighting.
/// Only the raw sRGB pigments change at dusk; the design never rerolls.
nonisolated struct ChristmasGiftWrapping: Equatable, Sendable {
    enum Pigment: Int, CaseIterable, Sendable {
        case scarlet, spruce, blue, honey, ivory, cranberry, pine

        var tones: (UInt32, UInt32) {
            switch self {
            case .scarlet:   (0xD42431, 0x8F2335)
            case .spruce:    (0x13634A, 0x10473C)
            case .blue:      (0x365E93, 0x274267)
            case .honey:     (0xF9CA60, 0xC99B52)
            case .ivory:     (0xFFF0CC, 0xD4BF98)
            case .cranberry: (0x8E1633, 0x590F29)
            case .pine:      (0x114633, 0x0D332D)
            }
        }
    }

    enum Motif: Int, CaseIterable, Sendable { case dots, stars, stripes, tartan }
    let paper, ribbon: Pigment
    let motif: Motif

    init(_ gift: ChristmasGift, in frame: ChristmasGiftSnowFrame) {
        // There is one scarlet parcel whenever gifts are visible. Swap sides
        // on alternate dates and keep the companion pale to break up the group.
        let preferred: ChristmasGift.Kind = frame.daySeed.isMultiple(of: 2) ? .right : .left
        let primary = gift.kind == preferred || !frame.gifts.contains { $0.kind == preferred }
        let warm = gift.variant & (1 << 20) != 0
        let silk = gift.variant & (1 << 30) != 0
        if gift.kind == .companion {
            paper = warm ? .honey : .ivory
            ribbon = silk ? .pine : .cranberry
        } else {
            paper = primary ? .scarlet : (warm ? .spruce : .blue)
            ribbon = silk ? .ivory : .honey
        }
        motif = Motif.allCases[Int((gift.variant >> 42) & 3)]
    }
}

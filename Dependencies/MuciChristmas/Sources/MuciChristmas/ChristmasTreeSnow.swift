//
//  ChristmasTreeSnow.swift
//  kmgccc_player
//

import Foundation

/// The paint and simulation share the very same branch tips in tree coordinates.
/// Distances are disc radii; +y is up; positive local angles turn counterclockwise.
nonisolated struct ChristmasTreeBough: Sendable {
    let index: Int
    let x, y, w, h: Double

    static let tiers = [
        ChristmasTreeBough(index: 0, x:  0.004, y: 0.140, w: 0.283, h: 0.229),
        ChristmasTreeBough(index: 1, x: -0.017, y: 0.267, w: 0.218, h: 0.229),
        ChristmasTreeBough(index: 2, x:  0.005, y: 0.389, w: 0.150, h: 0.229),
        ChristmasTreeBough(index: 3, x: -0.014, y: 0.509, w: 0.090, h: 0.171)
    ]

    func point(_ u: Double, _ v: Double) -> SIMD2<Double> {
        SIMD2(x + w * u, y + h * v)
    }

    func twig(side: Double, index j: Int) -> (end: Double, level: Double, stem: Double, tipRise: Double) {
        let key = index * 211 + j * 71 + (side < 0 ? 9 : 47)
        let rise = Self.sample(key + 15)
        let level = 0.06 + Double(j) * (index < 2 ? 0.045 : 0.075) + (rise - 0.50) * 0.095
        return (0.73 + 0.43 * Self.sample(key), level, 0.39 + Self.sample(key + 9) * 0.17, 0.04 + rise * 0.12)
    }

    // Preserve the original seeded brush layout, including across day/night changes.
    fileprivate static func sample(_ key: Int) -> Double {
        var v = UInt64(truncatingIfNeeded: key) &+ 0x9E37_79B9_7F4A_7C15
        v = (v ^ (v >> 30)) &* 0xBF58_476D_1CE4_E5B9
        v = (v ^ (v >> 27)) &* 0x94D0_49BB_1331_11EB
        return Double((v ^ (v >> 31)) & 0xffff) / 65535
    }
}

nonisolated struct ChristmasTreeTierPose: Sendable, Equatable {
    let pivot: SIMD2<Double>
    var offset = SIMD2<Double>.zero
    var rotation = 0.0
    var spread = 1.0

    func point(_ p: SIMD2<Double>) -> SIMD2<Double> {
        let d = (p - pivot) * SIMD2(spread, 1)
        let c = cos(rotation), s = sin(rotation)
        return pivot + offset + SIMD2(c * d.x - s * d.y, s * d.x + c * d.y)
    }
}

/// Five-point star shared by the Canvas and its three exposed snow ledges.
/// The centre follows the swaying crown, but the metal ornament is rigid:
/// it rotates with the joint without stretching when the needles fan out.
nonisolated enum ChristmasTreeStar {
    private static let anchor = SIMD2(-0.011, 0.686)
    private static let vertices: [SIMD2<Double>] = (0..<10).map { i in
        let a = Double(i) * .pi / 5
        let r = i.isMultiple(of: 2) ? 0.071 : 0.030
        return SIMD2(sin(a) * r, cos(a) * r)
    }

    static func center(in tier: ChristmasTreeTierPose) -> SIMD2<Double> {
        tier.point(anchor)
    }

    fileprivate static func point(_ offset: SIMD2<Double>, in tier: ChristmasTreeTierPose) -> SIMD2<Double> {
        let c = cos(tier.rotation), s = sin(tier.rotation)
        return center(in: tier) + SIMD2(c * offset.x - s * offset.y, s * offset.x + c * offset.y)
    }

    static func outline(in tier: ChristmasTreeTierPose) -> [SIMD2<Double>] {
        vertices.map { point($0, in: tier) }
    }

    // Match the renderer's rounded path: each vertex is a control point
    // between consecutive midpoints, NOT the visible tip of the ornament.
    fileprivate struct Ledge: Sendable {
        let offset, radii: SIMD2<Double>
        let angle: Double
    }

    fileprivate static let ledges: [Ledge] = {
        func ledge(_ i: Int, _ t: Double, _ radii: SIMD2<Double>) -> Ledge {
            let p = vertices[i]
            let a = (vertices[(i + 9) % 10] + p) * 0.5
            let b = (p + vertices[(i + 1) % 10]) * 0.5
            let left = a + (p - a) * t
            let right = p + (b - p) * t
            let d = right - left
            return Ledge(offset: left + d * t, radii: radii, angle: atan2(d.y, d.x))
        }
        return [
            ledge(0, 0.50, SIMD2(0.0105, 0.0065)),
            ledge(9, 0.16, SIMD2(0.0150, 0.0075)),
            ledge(1, 0.84, SIMD2(0.0130, 0.0060))
        ]
    }()
}

nonisolated struct ChristmasTreeSnowPatch: Sendable, Equatable {
    let id, tier: Int
    let seed: UInt64
    var center, radii: SIMD2<Double>
    var rotation, mass: Double
    var isStar = false
}

nonisolated struct ChristmasTreeSnowDeposit: Sendable, Equatable {
    let x, mass: Double
}

nonisolated struct ChristmasTreeTwigFlex: Sendable, Equatable {
    var leftBend = 0.0
    var rightBend = 0.0
    var leftFlutter = 0.0
    var rightFlutter = 0.0
}

public nonisolated struct ChristmasTreeSnowFrame: Sendable, Equatable {
    let base: SIMD2<Double>
    let lean: Double
    let tiers: [ChristmasTreeTierPose]
    let twigs: [ChristmasTreeTwigFlex]
    // Both collections are in disc coordinates. Do not apply the tree transform twice.
    let attached, airborne: [ChristmasTreeSnowPatch]

    init(base: SIMD2<Double>, lean: Double, tiers: [ChristmasTreeTierPose],
         twigs: [ChristmasTreeTwigFlex] = [],
         attached: [ChristmasTreeSnowPatch], airborne: [ChristmasTreeSnowPatch]) {
        self.base = base
        self.lean = lean
        self.tiers = tiers
        self.twigs = twigs.isEmpty
            ? Array(repeating: ChristmasTreeTwigFlex(), count: tiers.count)
            : twigs
        self.attached = attached
        self.airborne = airborne
    }

    static func rest(base: SIMD2<Double>, lean: Double) -> Self {
        var tree = ChristmasTreeSnowSimulation()
        _ = tree.advance(dt: 0, base: base, lean: lean, surfaceHeight: { _ in -.infinity })
        return tree.frame
    }
}

/// One finite reservoir per painted shelf. Breaking a bond changes only its
/// state and velocity. The very same patch, with its ink seed and area intact,
/// then falls; an empty shelf can refill only by intercepting real flakes.
nonisolated struct ChristmasTreeSnowSimulation {
    private static let segmentLengths = [0.145, 0.127, 0.122, 0.108]

    private struct Spring {
        var bend = 0.0
        var bendSpeed = 0.0
        var speed = 0.0
        var lift = 0.0
        var verticalSpeed = 0.0
        var leftTwig = 0.0
        var leftTwigSpeed = 0.0
        var rightTwig = 0.0
        var rightTwigSpeed = 0.0
        var leftFlutter = 0.0
        var leftFlutterSpeed = 0.0
        var rightFlutter = 0.0
        var rightFlutterSpeed = 0.0
    }

    private struct Flight {
        var velocity: SIMD2<Double>
        var spin: Double
        var lastTier: Int
    }

    private struct Shelf {
        let anchor, radii: SIMD2<Double>
        let side, slope, launchMass, strength: Double
        var previousTip, tip: SIMD2<Double>
        var patch: ChristmasTreeSnowPatch
        var strain = 0.0
        var flight: Flight?

        // Keep new powder seated on its support. Additional thickness rises
        // above the old coat rather than growing equally into the needles.
        func center(radii size: SIMD2<Double>, rotation: Double) -> SIMD2<Double> {
            let rise = patch.isStar ? 0.48 * size.y : 0.72 * max(0, size.y - radii.y)
            guard rise > 0 else { return tip }
            return tip + SIMD2(-sin(rotation), cos(rotation)) * rise
        }
    }

    private var base = SIMD2(-0.055, 0.965)
    private var lean = 0.0
    private var windowVelocity = SIMD2<Double>.zero
    private var poses = ChristmasTreeBough.tiers.map { ChristmasTreeTierPose(pivot: $0.point(0, 0.20)) }
    private var springs = Array(repeating: Spring(), count: ChristmasTreeBough.tiers.count)
    private var shelves: [Shelf] = []
    private var nextID = 0
    private let seed: UInt64
    private(set) var escapedMass = 0.0

    init(seed: UInt64 = 25) {
        self.seed = seed
        shelves.reserveCapacity(28 + ChristmasTreeStar.ledges.count)
        for b in ChristmasTreeBough.tiers {
            for side in [-1.0, 1.0] {
                let tips = b.index < 2 ? [0, 4, 8] : [0, 4]
                for j in tips {
                    let twig = b.twig(side: side, index: j)
                    let anchor = b.point(side * (twig.end - 0.155), twig.level + 0.088)
                    let slope = side * (twig.tipRise - 0.10) * 3.6
                    addShelf(tier: b.index, at: anchor, side: side, slope: slope,
                             width: max(0.018, b.w * 0.139), inner: false)
                }
            }
            let side = b.index.isMultiple(of: 2) ? -1.0 : 1.0
            addShelf(tier: b.index, at: b.point(side * 0.34, 0.30), side: side,
                     slope: -side * 0.32, width: max(0.016, b.w * 0.105), inner: true)
        }
        // A second, exposed spray breaks up the blank centre of each tier.
        // Keep the original tips' IDs and pigment seeds stable.
        for b in ChristmasTreeBough.tiers {
            let side = b.index.isMultiple(of: 2) ? 1.0 : -1.0
            let rise = [0.43, 0.39, 0.45, 0.54][b.index]
            addShelf(tier: b.index, at: b.point(side * 0.29, rise), side: side,
                     slope: -side * 0.25, width: max(0.015, b.w * 0.098), inner: false)
        }
        // All three star ledges start empty, with no painted mark or ID
        // until a falling flake actually meets the rounded edge.
        for ledge in ChristmasTreeStar.ledges {
            let tip = base + ChristmasTreeStar.point(ledge.offset, in: poses[3])
            let p = ChristmasTreeSnowPatch(id: -1, tier: 3, seed: 0, center: tip, radii: .zero,
                                           rotation: ledge.angle, mass: 0, isStar: true)
            let area = 0.78 * Double.pi * ledge.radii.x * ledge.radii.y
            shelves.append(Shelf(anchor: ledge.offset, radii: ledge.radii, side: ledge.offset.x < 0 ? -1 : 1,
                                 slope: ledge.angle, launchMass: area, strength: 3.8 + 45 * abs(ledge.offset.x),
                                 previousTip: tip, tip: tip, patch: p))
        }
    }

    private mutating func addShelf(tier: Int, at anchor: SIMD2<Double>, side: Double, slope: Double,
                                   width: Double, inner: Bool) {
        let key = seed &+ UInt64(nextID) &* 103
        let variation = ChristmasTreeBough.sample(Int(truncatingIfNeeded: key))
        let radii = SIMD2(width * (0.92 + 0.24 * variation), 0.0095 + 0.0048 * variation)
        let mass = Double.pi * radii.x * radii.y * 0.78
        let patch = ChristmasTreeSnowPatch(id: nextID, tier: tier, seed: key,
                                           center: base + anchor, radii: radii, rotation: slope, mass: mass)
        let cohesion = ChristmasTreeBough.sample(Int(truncatingIfNeeded: key &+ 11))
        // Inner pockets sit out of the wind, close to the trunk.
        let bond = inner ? [17.0, 27.0, 29.0, 18.0][tier] + cohesion : 2.45 + 13 * cohesion
        shelves.append(Shelf(anchor: anchor, radii: radii, side: side, slope: slope,
                             launchMass: mass, strength: bond, previousTip: patch.center, tip: patch.center,
                             patch: patch))
        nextID += 1
    }

    var frame: ChristmasTreeSnowFrame {
        var attached: [ChristmasTreeSnowPatch] = [], airborne: [ChristmasTreeSnowPatch] = []
        attached.reserveCapacity(shelves.count)
        for shelf in shelves where shelf.patch.mass > 0 {
            if shelf.flight == nil { attached.append(shelf.patch) }
            else { airborne.append(shelf.patch) }
        }
        let twigs = springs.map {
            ChristmasTreeTwigFlex(
                leftBend: $0.leftTwig,
                rightBend: $0.rightTwig,
                leftFlutter: $0.leftFlutter,
                rightFlutter: $0.rightFlutter
            )
        }
        return ChristmasTreeSnowFrame(base: base, lean: lean, tiers: poses, twigs: twigs,
                                      attached: attached, airborne: airborne)
    }

    /// Called by the flake integrator. Return true only if the entire incoming
    /// mass has changed owner, so it cannot also land on the disc. Its paint
    /// radius determines contact, not the amount of snow left on the branch.
    mutating func interceptFlake(from: SIMD2<Double>, to: SIMD2<Double>, mass: Double,
                                 radius paintRadius: Double? = nil) -> Bool {
        interceptFlakeContact(from: from, to: to, mass: mass, radius: paintRadius) != nil
    }

    struct FlakeContact: Sendable, Equatable {
        let tier: Int
        let localPoint: SIMD2<Double>
        let isStar: Bool
        let accumulated: Bool
    }

    /// Detailed interception that also returns the tier-local contact point so
    /// landed snowflakes can visibly ride the swaying bough while melting or settling.
    mutating func interceptFlakeContact(from: SIMD2<Double>, to: SIMD2<Double>, mass: Double,
                                        radius paintRadius: Double? = nil) -> FlakeContact? {
        guard mass.isFinite, mass > 0, from.y > to.y, from.y > base.y + 0.05,
              to.y < base.y + 0.82, abs(windowVelocity.x) < 1.5 else { return nil }
        // Sweep the flake against the *inclined* shelves in their current
        // painted pose. The earliest crossing wins, not the last array element.
        // Dense test parcels may omit the radius. For atmospheric flakes the
        // integrator supplies the rendered size and the already reduced mass.
        let radius = paintRadius ?? sqrt(mass / (0.78 * .pi))
        guard radius.isFinite, radius > 0 else { return nil }
        // Fast bounding-box rejection before scanning all 31 shelves.
        guard from.y >= base.y + 0.06, to.y <= base.y + 0.88,
              max(from.x, to.x) >= base.x - 0.45, min(from.x, to.x) <= base.x + 0.45 else { return nil }
        var first = Double.infinity
        var winner: Int?
        var hitWorld = SIMD2<Double>.zero
        for i in shelves.indices {
            let shelf = shelves[i]
            let p = shelf.patch
            // Only the needles can trap a deep coat: the star must keep
            // its open centre and visible, unconnected tips.
            let capacity = (p.isStar ? 1.0 : 1.90) * shelf.launchMass
            guard shelf.flight == nil, p.mass + mass <= capacity else { continue }
            let halfWidth = max(p.radii.x, shelf.radii.x)
            let reach = halfWidth + radius
            guard from.y >= p.center.y - reach, to.y <= p.center.y + p.radii.y + reach,
                  min(from.x, to.x) <= p.center.x + reach, max(from.x, to.x) >= p.center.x - reach else { continue }
            let c = cos(p.rotation), s = sin(p.rotation)
            let a = from - p.center, b = to - p.center
            let top = p.radii.y + radius
            let above = c * a.y - s * a.x - top
            let below = c * b.y - s * b.x - top
            guard above >= 0, below < 0 else { continue }
            let t = above / (above - below)
            let hit = a + (b - a) * t
            guard t < first, abs(c * hit.x + s * hit.y) <= halfWidth + 0.55 * radius else { continue }
            winner = i
            first = t
            hitWorld = p.center + hit
        }
        guard let i = winner else { return nil }
        let shelf = shelves[i]
        let p = shelf.patch
        let area = p.mass + mass
        let id = p.mass > 0 ? p.id : nextID
        if p.mass == 0 { nextID &+= 1 }
        // New flakes widen and thicken a single persistent cap. Its footprint
        // grows more quickly at first, then the powder builds up vertically.
        let fill = area / shelf.launchMass
        let width = fill <= 1 ? pow(fill, 0.40) : 1 + 0.15 * (fill - 1)
        let radii = shelf.radii * SIMD2(width, fill / width)
        let center = shelf.center(radii: radii, rotation: p.rotation)
        shelves[i].patch = ChristmasTreeSnowPatch(
            id: id, tier: p.tier, seed: seed &+ UInt64(truncatingIfNeeded: id) &* 103,
            center: center, radii: radii, rotation: p.rotation, mass: area, isStar: p.isStar
        )
        let localPt = inverseTierPoint(hitWorld, tier: p.tier)
        return FlakeContact(tier: p.tier, localPoint: localPt, isStar: p.isStar, accumulated: true)
    }

    /// Test whether a falling flake touches any green bough silhouette (even where
    /// there is no snow shelf) so it can visibly settle and melt on the needles.
    func hitFoliage(from: SIMD2<Double>, to: SIMD2<Double>) -> (tier: Int, localPoint: SIMD2<Double>)? {
        guard from.y > to.y, from.y > base.y + 0.10, to.y < base.y + 0.64 else { return nil }
        let mid = (from + to) * 0.5
        for bough in ChristmasTreeBough.tiers.reversed() {
            let local = inverseTierPoint(mid, tier: bough.index)
            let u = (local.x - bough.x) / max(0.01, bough.w)
            let v = (local.y - bough.y) / max(0.01, bough.h)
            // Stay strictly inside the painted green conifer silhouette so no
            // settled snowflake ever hovers in empty air off the outer tips or peak.
            let maxV = bough.index == 3 ? 0.70 : 0.82
            guard v >= 0.06 && v <= maxV else { continue }
            let halfSpan = (1.0 - 0.74 * v) * (bough.index == 3 ? 0.58 : 0.72)
            if abs(u) <= halfSpan {
                return (bough.index, local)
            }
        }
        return nil
    }

    /// Map a tree-simulation disc point back into tier-local coordinates.
    func inverseTierPoint(_ world: SIMD2<Double>, tier: Int) -> SIMD2<Double> {
        guard poses.indices.contains(tier) else { return .zero }
        let c = cos(lean), s = sin(lean)
        let rel = world - base
        // Inverse of (c*q.x + s*q.y, -s*q.x + c*q.y)
        let q = SIMD2(c * rel.x - s * rel.y, s * rel.x + c * rel.y)
        let pose = poses[tier]
        let shifted = q - pose.pivot - pose.offset
        let pr = cos(pose.rotation), ps = sin(pose.rotation)
        let unrot = SIMD2(pr * shifted.x + ps * shifted.y, -ps * shifted.x + pr * shifted.y)
        return pose.pivot + SIMD2(unrot.x / max(0.2, pose.spread), unrot.y)
    }

    /// Direct interactive push/tug on a tree tier (e.g., from mouse drag or a gift bumping the trunk).
    mutating func applyExternalImpulse(tier: Int, horizontal: Double, vertical: Double = 0, shakeStrain: Double = 0) {
        guard horizontal.isFinite, vertical.isFinite else { return }
        let clampedTier = max(0, min(springs.count - 1, tier))
        for i in springs.indices {
            let dist = abs(i - clampedTier)
            let weight = dist == 0 ? 1.0 : dist == 1 ? 0.58 : 0.28
            springs[i].bendSpeed += horizontal * weight * (0.65 + 0.15 * Double(i))
            springs[i].verticalSpeed += vertical * weight * 0.35
            springs[i].leftTwigSpeed += horizontal * weight * 1.35
            springs[i].rightTwigSpeed += horizontal * weight * 1.35
            springs[i].leftFlutterSpeed += horizontal * weight * 2.1
            springs[i].rightFlutterSpeed -= horizontal * weight * 1.9
        }
        if shakeStrain > 0 {
            for i in shelves.indices where shelves[i].flight == nil && shelves[i].patch.mass > 0 {
                let dist = abs(shelves[i].patch.tier - clampedTier)
                let w = dist == 0 ? 1.0 : dist == 1 ? 0.45 : 0.15
                shelves[i].strain += shakeStrain * w
            }
        }
    }

    /// Window displacements and base are in disc radii, with +y up. A zero
    /// step places the initial frame without starting springs or shedding snow.
    mutating func advance(dt: Double, windowDeltaX: Double = 0, windowDeltaY: Double = 0,
                          base: SIMD2<Double>, lean: Double,
                          surfaceHeight: (Double) -> Double) -> [ChristmasTreeSnowDeposit] {
        guard dt.isFinite, dt >= 0, base.x.isFinite, base.y.isFinite, lean.isFinite else { return [] }
        let duration = min(dt, 0.1)
        func velocity(_ delta: Double) -> Double {
            guard delta.isFinite, dt <= 0.25 else { return 0 }
            return min(10, max(-10, delta / max(dt, 1 / 240)))
        }
        let target = SIMD2(velocity(windowDeltaX), velocity(windowDeltaY))
        var deposits: [ChristmasTreeSnowDeposit] = []
        let before = windowVelocity
        let inFlight = shelves.contains { $0.flight != nil }
        let isCalm = !inFlight
            && abs(target.x) < 0.01 && abs(target.y) < 0.01
            && abs(windowVelocity.x) < 0.01 && abs(windowVelocity.y) < 0.01
            && !springs.contains {
                abs($0.bend) > 0.004 || abs($0.bendSpeed) > 0.01 || abs($0.speed) > 0.01
                || abs($0.leftTwig) > 0.005 || abs($0.rightTwig) > 0.005
                || abs($0.leftFlutter) > 0.005 || abs($0.rightFlutter) > 0.005
            }
        let count = max(1, Int(ceil(duration * (isCalm ? 30.0 : 120.0))))
        let h = duration / Double(count)
        let smoothing = 1 - exp(-h / 0.055)
        for step in 1...count {
            let impulse = (target - windowVelocity) * smoothing
            windowVelocity += impulse
            moveBoughs(dt: h, impulse: impulse)
            if step == count {
                projectTips(base: base, lean: lean)
            } else if inFlight {
                let t = Double(step) / Double(count)
                projectTips(base: self.base + (base - self.base) * t, lean: self.lean + (lean - self.lean) * t)
            }
            if inFlight && h > 0 {
                for i in shelves.indices where shelves[i].flight != nil {
                    moveFlight(i, dt: h, impulse: impulse, height: surfaceHeight, deposits: &deposits)
                }
            }
        }
        self.base = base
        self.lean = lean
        // Break bonds at presentation boundaries. Even at a low drawing rate
        // the first airborne frame has no free-flight step or change of shape.
        for i in shelves.indices where shelves[i].flight == nil {
            var shelf = shelves[i]
            let pose = poses[shelf.patch.tier]
            let old = shelf.patch.center
            shelf.patch.rotation = shelf.slope + pose.rotation - lean
            shelf.patch.center = shelf.center(radii: shelf.patch.radii, rotation: shelf.patch.rotation)
            if duration > 0, shelf.patch.mass > 0, shelf.strain >= shelf.strength {
                // Inherit tip velocity, plus the inertial slip at bond failure.
                let interval = max(duration, 1.0 / 240.0)
                let tipVelocity = (shelf.patch.center - old) / interval
                let v = tipVelocity - (windowVelocity - before) * 0.07
                let velocity = SIMD2(min(0.80, max(-0.80, v.x)), min(0.35, max(-0.45, v.y)))
                shelf.flight = Flight(velocity: velocity,
                                      spin: springs[shelf.patch.tier].speed * 0.55 - 1.25 * shelf.side,
                                      lastTier: shelf.patch.isStar ? poses.count : shelf.patch.tier)
                // Shedding heavy snow makes the unloaded outer twig spring upward!
                if shelf.side < 0 {
                    springs[shelf.patch.tier].leftTwigSpeed -= 1.35
                    springs[shelf.patch.tier].leftFlutterSpeed -= 2.0
                } else {
                    springs[shelf.patch.tier].rightTwigSpeed += 1.35
                    springs[shelf.patch.tier].rightFlutterSpeed += 2.0
                }
                springs[shelf.patch.tier].verticalSpeed += 0.045
                shelf.strain = 0
            }
            shelves[i] = shelf
        }
        return deposits
    }

    private mutating func projectTips(base: SIMD2<Double>, lean: Double) {
        let c = cos(lean), s = sin(lean)
        for i in shelves.indices {
            let pose = poses[shelves[i].patch.tier]
            let q = shelves[i].patch.isStar ? ChristmasTreeStar.point(shelves[i].anchor, in: pose)
                                            : pose.point(shelves[i].anchor)
            shelves[i].previousTip = shelves[i].tip
            shelves[i].tip = base + SIMD2(c * q.x + s * q.y, -s * q.x + c * q.y)
        }
    }

    // Continuous articulated cantilever spine + weighty outer-twig oscillators.
    // Higher inertia and near-critical damping keep everyday drags composed and grounded,
    // while hard shakes still build natural S-curve lag and subtle needle-cluster flex.
    private mutating func moveBoughs(dt h: Double, impulse: SIMD2<Double>) {
        let freqs = [16.8, 14.0, 11.6, 9.6]
        let dampings = [0.92, 0.88, 0.85, 0.82]
        let gains = [0.16, 0.22, 0.26, 0.30]
        let maxBends = [0.068, 0.088, 0.100, 0.115]

        var cumulativeAngle = 0.0
        var cumulativeSpeed = 0.0
        var prevAngle = 0.0
        var parentAccel = 0.0
        var spine = SIMD2<Double>.zero

        for i in poses.indices {
            var spring = springs[i]
            var pose = poses[i]
            let w = freqs[i]
            // Coupled cantilever segment: local elasticity + whip lag from parent acceleration.
            let nextPull = i + 1 < springs.count ? 0.16 * springs[i + 1].bend : 0
            let accel = w * w * (nextPull - spring.bend)
                - dampings[i] * w * spring.bendSpeed
                - 0.22 * parentAccel
            spring.bendSpeed += accel * h + gains[i] * impulse.x
            spring.bend = min(maxBends[i], max(-maxBends[i], spring.bend + spring.bendSpeed * h))

            let prevCumulativeSpeed = spring.speed
            cumulativeAngle += spring.bend
            cumulativeSpeed += spring.bendSpeed
            let clampedAngle = min(0.22, max(-0.22, cumulativeAngle))
            let tierAccel = h > 1e-6 ? (cumulativeSpeed - prevCumulativeSpeed) / h : 0

            // Exact forward kinematics along the continuous curved trunk.
            let midAngle = 0.5 * (prevAngle + clampedAngle)
            let segLen = Self.segmentLengths[i]
            spine.x -= segLen * sin(midAngle)
            spine.y += segLen * (cos(midAngle) - 1)

            // Elastic vertical bounce & subtle needle fan-out (weighty, no rubbery bounce).
            let bending = abs(cumulativeSpeed) * 0.095 + abs(clampedAngle) * 2.1
            let lift = min(0.015, 0.019 * bending)
            spring.verticalSpeed += ((lift - spring.lift) * 195 - 17 * spring.verticalSpeed) * h
                - 0.075 * impulse.y
            spring.lift = min(0.020, max(-0.020, spring.lift + spring.verticalSpeed * h))

            pose.rotation = clampedAngle
            pose.offset = SIMD2(spine.x, spine.y + spring.lift)
            pose.spread = 1 + min(0.15, 0.145 * bending + max(0, spring.lift) * 1.9)
            spring.speed = cumulativeSpeed

            // Weighty outer-twig secondary flex & fine-needle shiver (well-damped, no buzzing).
            let twigW = 13.5 - 1.1 * Double(i)
            let twigDamp = 0.80
            let whipDrive = -0.008 * tierAccel + 0.18 * impulse.x
            let leftDrive = whipDrive * (impulse.x >= 0 ? 1.14 : 0.88) - 0.09 * impulse.y
            let rightDrive = whipDrive * (impulse.x <= 0 ? 1.14 : 0.88) + 0.09 * impulse.y
            spring.leftTwigSpeed += (twigW * twigW * (-spring.leftTwig) - twigDamp * twigW * spring.leftTwigSpeed) * h + leftDrive
            spring.leftTwig = min(0.15, max(-0.15, spring.leftTwig + spring.leftTwigSpeed * h))
            spring.rightTwigSpeed += (twigW * twigW * (-spring.rightTwig) - twigDamp * twigW * spring.rightTwigSpeed) * h + rightDrive
            spring.rightTwig = min(0.15, max(-0.15, spring.rightTwig + spring.rightTwigSpeed * h))

            let flutW = 18.0 - 1.4 * Double(i)
            let flutDamp = 0.74
            spring.leftFlutterSpeed += (flutW * flutW * (-spring.leftFlutter) - flutDamp * flutW * spring.leftFlutterSpeed) * h
                + 0.16 * (spring.leftTwigSpeed * h * 6 + impulse.x * 0.22)
            spring.leftFlutter = min(0.09, max(-0.09, spring.leftFlutter + spring.leftFlutterSpeed * h))
            spring.rightFlutterSpeed += (flutW * flutW * (-spring.rightFlutter) - flutDamp * flutW * spring.rightFlutterSpeed) * h
                + 0.16 * (spring.rightTwigSpeed * h * 6 + impulse.x * 0.22)
            spring.rightFlutter = min(0.09, max(-0.09, spring.rightFlutter + spring.rightFlutterSpeed * h))

            poses[i] = pose
            springs[i] = spring
            prevAngle = clampedAngle
            parentAccel = accel
        }
        // Accumulated super-threshold load cracks weak, outward-facing bonds
        // first. Smooth drags and one-pixel mouse chatter do not strip the tree.
        let shear = max(0, abs(impulse.x) - 14 * h)
        let vertical = max(0, abs(impulse.y) - 16 * h)
        let healing = exp(-h * 1.6)
        for i in shelves.indices where shelves[i].flight == nil && shelves[i].patch.mass > 0 {
            let bias = impulse.x * shelves[i].side < 0 ? 1.15 : 0.50
            let flapping = max(0, abs(springs[shelves[i].patch.tier].speed) - 1.3)
            shelves[i].strain = shelves[i].strain * healing + shear * bias + vertical * 0.8 + flapping * h
        }
    }

    private mutating func moveFlight(_ index: Int, dt h: Double, impulse: SIMD2<Double>,
                                     height: (Double) -> Double,
                                     deposits: inout [ChristmasTreeSnowDeposit]) {
        var shelf = shelves[index]
        guard var flight = shelf.flight else { return }
        var p = shelf.patch
        let old = p.center
        let oldSupport = hypot(p.radii.x * sin(p.rotation), p.radii.y * cos(p.rotation))
        flight.velocity -= impulse * 0.085
        flight.velocity.y -= 5.3 * h
        flight.velocity *= exp(-0.85 * h)
        p.center += flight.velocity * h
        p.rotation += flight.spin * h
        let support = hypot(p.radii.x * sin(p.rotation), p.radii.y * cos(p.rotation))
        // Glance off an actual lower twig only when crossing its contact patch.
        // One tap per tier; don't snap to a different shelf or duplicate its mass.
        if flight.lastTier > 0, p.center.y < old.y {
            for lower in shelves.reversed() where !lower.patch.isStar && lower.patch.tier < flight.lastTier {
                let other = lower.patch
                let rise = 0.72 * max(0, other.radii.y - lower.radii.y)
                let coating = lower.flight == nil ? other.radii.y + rise : 0
                let before = old.y - oldSupport - lower.previousTip.y - coating
                let after = p.center.y - support - lower.tip.y - coating
                guard before >= 0, after < 0 else { continue }
                let t = before / (before - after)
                let x = old.x + (p.center.x - old.x) * t
                let contact = lower.previousTip + (lower.tip - lower.previousTip) * t
                guard abs(x - contact.x) <= lower.radii.x else { continue }
                p.center.y -= after
                let vy = min(0.45, max(-0.45, (lower.tip.y - lower.previousTip.y) / h))
                flight.velocity.y = vy + 0.21 * max(0, vy - flight.velocity.y)
                flight.velocity.x = flight.velocity.x * 0.55 + lower.side * 0.24
                flight.spin -= lower.side * 1.4
                flight.lastTier = other.tier
                springs[other.tier].verticalSpeed -= 0.085
                break
            }
        }
        let ground = height(p.center.x)
        if ground.isFinite, p.center.y - support <= ground {
            deposits.append(ChristmasTreeSnowDeposit(x: p.center.x, mass: p.mass))
        } else if abs(p.center.x) > 1.30 || p.center.y < -1.22 {
            escapedMass += p.mass
        } else {
            shelf.patch = p
            shelf.flight = flight
            shelves[index] = shelf
            return
        }
        shelf.patch.mass = 0
        shelf.patch.radii = .zero
        shelf.flight = nil
        shelves[index] = shelf
    }
}

// MARK: - Hanging Ornament String-Pendulum Physics

nonisolated enum ChristmasOrnamentKind: Int, Sendable, Equatable {
    case globe, bell, miniGift, heroCane, heroDeer, heroCap
}

nonisolated struct ChristmasOrnamentSpec: Sendable, Equatable {
    let id: Int
    let tier: Int
    /// Top string attachment point in local tree-tier coordinates (pinned to bough).
    let anchor: SIMD2<Double>
    /// Visual radius (or 0.001 scale unit for hero charm) in tree coordinates.
    let radius: Double
    /// Visual distance from string knot down to ornament body center in tree units.
    let stringDrop: Double
    /// Effective physical pendulum length in disc radii (sets natural frequency).
    let pendulumLength: Double
    let damping: Double
    let kind: ChristmasOrnamentKind
    let toneIndex: Int
    let seed: UInt64
}

public nonisolated struct ChristmasOrnamentPose: Sendable, Equatable {
    let spec: ChristmasOrnamentSpec
    /// Gravity-referenced swing angle in radians (0 = straight down; + = swung right).
    let angle: Double
    /// Secondary relative swing angle of the bell clapper inside a bell.
    let clapperAngle: Double
    /// Current top-of-string pivot position in tree coordinates.
    let anchorTreePoint: SIMD2<Double>
}

/// Real compound-pendulum simulation for every hanging bauble, bell, mini-gift,
/// and hero charm on the tree. The top knot stays strictly pinned to its moving
/// bough while the weighted body swings freely under gravity and inertia.
nonisolated struct ChristmasOrnamentSimulation {
    private struct Body {
        let spec: ChristmasOrnamentSpec
        var angle = 0.0
        var angularVelocity = 0.0
        var clapperAngle = 0.0
        var clapperVelocity = 0.0
        var prevWorldAnchor: SIMD2<Double>?
        var prevAnchorVelocity = SIMD2<Double>.zero
        var anchorTreePoint: SIMD2<Double>
    }

    private(set) var daySeed: UInt64
    private var bodies: [Body] = []
    private var windowVelocity = SIMD2<Double>.zero
    private var breeze = 0.0

    init(daySeed: UInt64 = 25) {
        self.daySeed = daySeed
        rebuild(daySeed: daySeed)
    }

    mutating func setDay(_ newDaySeed: UInt64) {
        guard newDaySeed != daySeed else { return }
        daySeed = newDaySeed
        rebuild(daySeed: newDaySeed)
    }

    private mutating func rebuild(daySeed: UInt64) {
        let salt = Self.mix(daySeed)
        let sign = salt & 4 == 0 ? -1.0 : 1.0
        let charmCenter = SIMD2(
            sign * (0.104 + 0.009 * Double((salt >> 11) & 7)),
            0.29 + 0.013 * Double((salt >> 14) & 7)
        )
        var built: [Body] = []
        built.reserveCapacity(5)

        // Four hanging ornaments (globes, bells, and mini hanging gifts)
        // anchored at the top of their hanging thread on tiers 0..2.
        for i in 0..<4 {
            let n = Self.mix(salt &+ UInt64(i) &* 661)
            let side = i.isMultiple(of: 2) ? -1.0 : 1.0
            let x = side * (0.070 + 0.012 * Double(n & 7))
            let y = 0.19 + Double(i / 2) * 0.151 + 0.013 * Double((n >> 4) & 7)
            let r = 0.017 + 0.0033 * Double((n >> 10) & 7)
            var bodyCenter = SIMD2(x, i < 2 ? min(0.259, y) : y)
            if hypot(bodyCenter.x - charmCenter.x, bodyCenter.y - charmCenter.y) < r + 0.068 {
                let stagger = Double((n >> 4) & 7)
                bodyCenter = SIMD2(side * 0.042, i < 2 ? 0.162 + stagger * 0.003 : 0.490 - stagger * 0.002)
            }
            let tier = i < 2 ? 0 : bodyCenter.y > 0.398 ? 2 : 1
            // Ensure rich mix of bells, mini-gifts, and globes across the tree.
            let kind: ChristmasOrnamentKind = switch (i + Int((n >> 25) % 3)) % 3 {
            case 0: .bell
            case 1: .miniGift
            default: .globe
            }
            let stringDrop = r * (kind == .miniGift ? 1.72 : 1.68)
            let anchor = bodyCenter + SIMD2(0, stringDrop)
            // Weighty pendulum lengths & pine-needle friction damping so gentle
            // moves create calm, stately sway rather than frantic flailing.
            let pendLen = (kind == .bell ? 0.25 : kind == .miniGift ? 0.27 : 0.23) + 0.020 * Double((n >> 7) & 3)
            let damping = kind == .bell ? 2.75 : kind == .miniGift ? 3.25 : 2.95
            let spec = ChristmasOrnamentSpec(
                id: i, tier: tier, anchor: anchor, radius: r, stringDrop: stringDrop,
                pendulumLength: pendLen, damping: damping, kind: kind,
                toneIndex: Int((n >> 20) % 3), seed: n
            )
            built.append(Body(spec: spec, anchorTreePoint: anchor))
        }

        // Hero hanging charm (candy cane, reindeer, or Santa cap) on tier 1.
        // Mix daySeed so daily rotation varies per user while advancing every local midnight.
        let heroVariant = Int(((daySeed % 100) &+ (salt >> 32)) % 3)
        let heroKind: ChristmasOrnamentKind = heroVariant == 0 ? .heroCane : heroVariant == 1 ? .heroDeer : .heroCap
        let heroDrop = 0.068
        let heroAnchor = charmCenter + SIMD2(0, heroDrop)
        let heroSpec = ChristmasOrnamentSpec(
            id: 4, tier: 1, anchor: heroAnchor, radius: 0.001, stringDrop: heroDrop,
            pendulumLength: 0.31, damping: 2.65, kind: heroKind,
            toneIndex: 0, seed: salt &+ 997
        )
        built.append(Body(spec: heroSpec, anchorTreePoint: heroAnchor))
        bodies = built
    }

    var poses: [ChristmasOrnamentPose] {
        bodies.map {
            ChristmasOrnamentPose(
                spec: $0.spec,
                angle: $0.angle,
                clapperAngle: $0.clapperAngle,
                anchorTreePoint: $0.anchorTreePoint
            )
        }
    }

    /// World-space (disc coordinates) position of an ornament's hanging body center.
    func bodyWorldCenter(index: Int, tree: ChristmasTreeSnowFrame, treeScale: Double) -> SIMD2<Double> {
        guard bodies.indices.contains(index) else { return .zero }
        let b = bodies[index]
        let anchorWorld = worldAnchor(for: b.spec, tree: tree, treeScale: treeScale)
        let dropWorld = b.spec.stringDrop * treeScale
        return anchorWorld + SIMD2(sin(b.angle), -cos(b.angle)) * dropWorld
    }

    func worldAnchor(for spec: ChristmasOrnamentSpec, tree: ChristmasTreeSnowFrame, treeScale: Double) -> SIMD2<Double> {
        let posed = tree.tiers[spec.tier].point(spec.anchor)
        let c = cos(tree.lean), s = sin(tree.lean)
        let rotated = SIMD2(c * posed.x + s * posed.y, -s * posed.x + c * posed.y)
        return tree.base + rotated * treeScale
    }

    mutating func advance(dt: Double, windowDeltaX: Double = 0, windowDeltaY: Double = 0,
                          tree: ChristmasTreeSnowFrame, treeScale: Double) {
        guard dt.isFinite, dt > 0 else { return }
        let duration = min(0.1, dt)
        let steps = max(1, Int(ceil(duration * 120)))
        let h = duration / Double(steps)
        func velocity(_ delta: Double) -> Double {
            guard delta.isFinite, dt <= 0.25 else { return 0 }
            return min(10, max(-10, delta / max(dt, 1 / 240)))
        }
        let targetWinVel = SIMD2(velocity(windowDeltaX), velocity(windowDeltaY))
        let smoothing = 1 - exp(-h / 0.055)
        let g = 5.3

        // Precompute new world anchors for the current tree pose.
        var targetAnchors: [SIMD2<Double>] = []
        var treePoints: [SIMD2<Double>] = []
        targetAnchors.reserveCapacity(bodies.count)
        treePoints.reserveCapacity(bodies.count)
        for b in bodies {
            let tp = tree.tiers[b.spec.tier].point(b.spec.anchor)
            treePoints.append(tp)
            targetAnchors.append(worldAnchor(for: b.spec, tree: tree, treeScale: treeScale))
        }

        let invDuration = 1.0 / max(duration, 1.0 / 240.0)
        let anchorSmooth = 1 - exp(-h / 0.065)
        for step in 0..<steps {
            breeze += h
            let winImpulse = (targetWinVel - windowVelocity) * smoothing
            windowVelocity += winImpulse
            let winAccel = winImpulse / h

            for i in bodies.indices {
                var b = bodies[i]
                b.anchorTreePoint = treePoints[i]
                let newAnchor = targetAnchors[i]
                var anchorAccel = SIMD2<Double>.zero
                if let prev = b.prevWorldAnchor {
                    let rawVel = (newAnchor - prev) * invDuration
                    let clampedVel = SIMD2(min(5, max(-5, rawVel.x)), min(5, max(-5, rawVel.y)))
                    let dv = (clampedVel - b.prevAnchorVelocity) * anchorSmooth
                    b.prevAnchorVelocity += dv
                    anchorAccel = dv / h
                }
                if step == steps - 1 {
                    b.prevWorldAnchor = newAnchor
                }

                // Weighty, low-pass-filtered inertial coupling with gentle deadzone
                // so small mouse drags produce calm sway instead of wild flailing.
                let rawAx = winAccel.x + anchorAccel.x * 0.45
                let rawAy = winAccel.y + anchorAccel.y * 0.30
                let dead = max(0, abs(rawAx) - 0.65)
                let ax = (rawAx >= 0 ? 1.0 : -1.0) * min(16, dead)
                let ay = min(10, max(-10, rawAy))
                let gEff = max(2.0, g + ay * 0.35)
                let L = b.spec.pendulumLength
                let phase = Double(b.spec.id) * 1.37
                let gust = 0.022 * sin(1.3 * breeze + phase) + 0.011 * cos(2.2 * breeze - phase)

                let angAccel = -(gEff / L) * sin(b.angle)
                    - (0.42 * ax / L) * cos(b.angle)
                    - b.spec.damping * b.angularVelocity
                    + gust

                b.angularVelocity += angAccel * h
                b.angle += b.angularVelocity * h

                // Soft limit where ornament brushes surrounding spruce needles.
                let limit = 0.76
                if b.angle > limit {
                    b.angle = limit
                    b.angularVelocity = -abs(b.angularVelocity) * 0.22
                } else if b.angle < -limit {
                    b.angle = -limit
                    b.angularVelocity = abs(b.angularVelocity) * 0.22
                }

                // Calm secondary clapper pendulum inside bells.
                if b.spec.kind == .bell {
                    let clapperL = L * 0.55
                    let clapperAccel = -(gEff / clapperL) * sin(b.angle + b.clapperAngle)
                        - angAccel * 0.45
                        - 4.2 * b.clapperVelocity
                    b.clapperVelocity += clapperAccel * h
                    b.clapperAngle += b.clapperVelocity * h
                    let mouthLimit = 0.24
                    if b.clapperAngle > mouthLimit {
                        b.clapperAngle = mouthLimit
                        b.clapperVelocity = -abs(b.clapperVelocity) * 0.30
                    } else if b.clapperAngle < -mouthLimit {
                        b.clapperAngle = -mouthLimit
                        b.clapperVelocity = abs(b.clapperVelocity) * 0.30
                    }
                }
                bodies[i] = b
            }
        }
    }

    mutating func impulse(index: Int, angularVelocity: Double) {
        guard bodies.indices.contains(index), angularVelocity.isFinite else { return }
        bodies[index].angularVelocity = min(7, max(-7, bodies[index].angularVelocity + angularVelocity))
        if bodies[index].spec.kind == .bell {
            bodies[index].clapperVelocity -= angularVelocity * 0.35
        }
    }

    /// Pull a hanging ornament toward a cursor point in disc coordinates while keeping
    /// its string knot strictly pinned to the branch.
    mutating func pull(index: Int, toward target: SIMD2<Double>,
                       tree: ChristmasTreeSnowFrame, treeScale: Double, dt: Double) {
        guard bodies.indices.contains(index), dt > 0 else { return }
        let anchor = worldAnchor(for: bodies[index].spec, tree: tree, treeScale: treeScale)
        let d = target - anchor
        guard hypot(d.x, d.y) > 1e-4 else { return }
        let desired = min(0.74, max(-0.74, atan2(d.x, max(0.012, -d.y))))
        let diff = desired - bodies[index].angle
        bodies[index].angularVelocity += (diff * 48 - bodies[index].angularVelocity * 11) * min(0.05, dt)
        if bodies[index].spec.kind == .bell {
            bodies[index].clapperVelocity -= diff * 10 * min(0.05, dt)
        }
    }

    private static func mix(_ key: UInt64) -> UInt64 {
        var x = key &+ 0x9E37_79B9_7F4A_7C15
        x = (x ^ (x >> 30)) &* 0xBF58_476D_1CE4_E5B9
        x = (x ^ (x >> 27)) &* 0x94D0_49BB_1331_11EB
        return x ^ (x >> 31)
    }
}

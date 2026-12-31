import Foundation

/// Shared rig placement for simulation, painting and offline captures. In disc
/// coordinates +y points up; the tree rotates by -lean about its buried base.
nonisolated struct ChristmasTreePlacement {
    static let rootAngle = -0.055
    let base: SIMD2<Double>
    let lean: Double

    init(snow: ChristmasSnowFrame, time: Double) {
        let angle = Self.rootAngle
        // Keep the tree trunk rooted firmly to the disc at a fixed height;
        // drifting or plowed snow piles around the foot without lifting the tree.
        let root = ChristmasGround.isFlat ? SIMD2(angle, 1.015) : SIMD2(sin(angle), cos(angle)) * 1.021
        lean = min(0.17, max(-0.17, snow.sway * 0.76)) + 0.004 * sin(time * 1.2)
        base = root - SIMD2(sin(lean), cos(lean)) * 0.056
    }
}

public nonisolated struct ChristmasSettledFlake: Sendable, Equatable {
    enum Surface: Sendable, Equatable {
        case rim(angle: Double, radialOffset: Double)
        case tree(tier: Int, localPoint: SIMD2<Double>, isStar: Bool)
        case gift(giftIndex: Int, localPoint: SIMD2<Double>)
    }

    let id: UInt64
    let surface: Surface
    let z: Double
    let baseRadius: Double
    let rotation: Double
    var x: Double
    var y: Double
    var scaleX: Double
    var scaleY: Double
    var alpha: Double
    let accumulates: Bool
}

public nonisolated struct ChristmasSceneFrame {
    public let snow: ChristmasSnowFrame
    public let tree: ChristmasTreeSnowFrame?
    public let giftSnow: ChristmasGiftSnowFrame?
    public let ornaments: [ChristmasOrnamentPose]
    public let settled: [ChristmasSettledFlake]
    public let time: Double

    init(snow: ChristmasSnowFrame, tree: ChristmasTreeSnowFrame?,
         giftSnow: ChristmasGiftSnowFrame?,
         ornaments: [ChristmasOrnamentPose] = [],
         settled: [ChristmasSettledFlake] = [],
         time: Double) {
        self.snow = snow
        self.tree = tree
        self.giftSnow = giftSnow
        self.ornaments = ornaments
        self.settled = settled
        self.time = time
    }
}

/// Coupling is one-way within each stage of a display tick. First intersect
/// moving flakes with the previous tree pose or the roofs it did not hit,
/// then update the tree against the live rim and transfer actual tree impacts. Drawing
/// consumes just this final pair of snapshots, never spawns snow of its own.
public nonisolated struct ChristmasScenePhysics {
    public enum HitTarget: Sendable, Equatable {
        case gift(Int)
        case ornament(Int)
        case snow(angle: Double)
        case tree(tier: Int)
    }

    private struct SettledRecord {
        var flake: ChristmasSettledFlake
        var age: Double
        let meltDuration: Double
    }

    private var rim: ChristmasSnowSimulation
    private var tree: ChristmasTreeSnowSimulation
    private var gifts: ChristmasGiftSnowSimulation
    private var ornaments: ChristmasOrnamentSimulation
    private let treeScale: Double
    private var hasTreePose = false
    private var time: Double = 0
    private(set) var treeSnowTransferred = 0.0
    private var pendingAtRim: [ChristmasTreeSnowDeposit] = []
    private var settledRecords: [SettledRecord] = []
    private var nextSettledID: UInt64 = 1
    private var rng: UInt64

    private static let maxMeltingFlakes = 54
    private static let maxAccumulatedFlakes = 92

    public init(seed: UInt64 = 25,
         snowfallMassScale: Double = ChristmasSnowSimulation.productionSnowfallMassScale,
         treeScale: Double = 1.0,
         initialSnowfallIntensity: Double = 1.0) {
        self.treeScale = treeScale.isFinite && treeScale > 0.1 ? treeScale : 1.0
        self.rng = seed &+ 0xA51F_39E1
        rim = ChristmasSnowSimulation(seed: seed, snowfallMassScale: snowfallMassScale,
                                      initialSnowfallIntensity: initialSnowfallIntensity)
        tree = ChristmasTreeSnowSimulation(seed: seed &+ 0x65B3)
        gifts = ChristmasGiftSnowSimulation(daySeed: seed)
        ornaments = ChristmasOrnamentSimulation(daySeed: seed)
        setTreeVisible(true)
    }

    public mutating func setSnowfallIntensity(_ intensity: Double) {
        rim.snowfallIntensity = intensity
    }

    public mutating func setBarBounds(leftEdge: Double, rightEdge: Double, cornerRadius: Double) {
        rim.setBarBounds(leftEdge: leftEdge, rightEdge: rightEdge, cornerRadius: cornerRadius)
        gifts.setBarBounds(leftEdge: leftEdge, rightEdge: rightEdge)
    }

    public mutating func setDay(_ daySeed: UInt64) {
        let oldGifts = gifts.frame.daySeed
        gifts.setDay(daySeed)
        ornaments.setDay(daySeed)
        if oldGifts != daySeed {
            settledRecords.removeAll {
                if case .gift = $0.flake.surface { return true }
                return false
            }
        }
    }

    public mutating func setTreeVisible(_ visible: Bool) {
        guard visible else {
            hasTreePose = false
            return
        }
        guard !hasTreePose else { return }
        let placement = ChristmasTreePlacement(snow: rim.frame, time: time)
        _ = tree.advance(dt: 0, base: placement.base, lean: placement.lean,
                         surfaceHeight: { _ in -.infinity })
        ornaments.advance(dt: 1.0 / 120.0, tree: tree.frame, treeScale: treeScale)
        hasTreePose = true
    }

    /// True when the scene has active motion (dragging, swinging, falling clumps)
    /// that benefits from 60fps presentation instead of calm idle cadence.
    public var hasActiveMotion: Bool {
        if gifts.activeDraggedGift != nil { return true }
        let snowFrame = rim.frame
        if snowFrame.energy > 0.015 || abs(snowFrame.sway) > 0.02 { return true }
        if snowFrame.particles.contains(where: { $0.isClump && !$0.restingOnRim }) { return true }
        if hasTreePose {
            let tf = tree.frame
            if !tf.airborne.isEmpty { return true }
            if tf.tiers.contains(where: { abs($0.rotation) > 0.012 }) { return true }
            if tf.twigs.contains(where: { abs($0.leftBend) > 0.015 || abs($0.rightBend) > 0.015 }) { return true }
            if ornaments.poses.contains(where: { abs($0.angle) > 0.035 }) { return true }
        }
        return false
    }

    // MARK: - Direct Mouse Interaction

    /// Hit-test interactive elements in disc coordinates (+y up, disc radius = 1).
    /// Returns nil inside the main disc UI (`r < 0.965`) or inside the open traffic-light pod.
    public func hitTest(discPoint p: SIMD2<Double>, showsTree: Bool, podProgress: Double = 0) -> HitTarget? {
        let r = ChristmasGround.isFlat ? p.y : hypot(p.x, p.y)
        let minHitX = ChristmasGround.isFlat ? (rim.leftEdge - rim.cornerRadius - 0.15) : -1.35
        let maxHitX = ChristmasGround.isFlat ? (rim.rightEdge + rim.cornerRadius + 0.15) : 1.35
        guard p.x.isFinite, p.y.isFinite, r >= 0.965, r <= 2.15, p.x >= minHitX, p.x <= maxHitX else { return nil }
        let angle = ChristmasGround.isFlat ? p.x : atan2(p.x, p.y)
        // Exclude the top-left traffic-light pod when expanded.
        if !ChristmasGround.isFlat && podProgress > 0.05 && abs(angle + .pi / 4) < 0.34 && r < 1.32 {
            return nil
        }

        // 1. Gifts (highest priority — directly draggable!).
        if showsTree, let giftIndex = gifts.hitTest(discPoint: p) {
            return .gift(giftIndex)
        }

        // 2. Hanging ornaments & hero charm on the tree.
        if showsTree, hasTreePose {
            let tf = tree.frame
            for (index, pose) in ornaments.poses.enumerated().reversed() {
                let center = ornaments.bodyWorldCenter(index: index, tree: tf, treeScale: treeScale)
                let hitR = (pose.spec.kind == .heroCane || pose.spec.kind == .heroDeer || pose.spec.kind == .heroCap)
                    ? 0.085 * treeScale
                    : max(0.042, pose.spec.radius * 2.15 * treeScale)
                if hypot(p.x - center.x, p.y - center.y) <= hitR {
                    return .ornament(index)
                }
            }
        }

        // 3. Ground snowbank along the rim.
        let inSnowSpan = ChristmasGround.isFlat
            ? (angle >= rim.leftEdge - 0.06 && angle <= rim.rightEdge + 0.06)
            : (abs(angle) < 0.56)
        if inSnowSpan {
            let depth = rim.snowDepth(at: angle)
            if depth > 0.002 && r >= 0.965 && r <= 1.0 + depth + 0.055 {
                return .snow(angle: angle)
            }
        }

        // 4. Tree foliage tiers.
        if showsTree, hasTreePose {
            let tf = tree.frame
            let treePt = tf.base + (p - tf.base) / treeScale
            for bough in ChristmasTreeBough.tiers.reversed() {
                let local = tree.inverseTierPoint(treePt, tier: bough.index)
                let u = (local.x - bough.x) / max(0.01, bough.w)
                let v = (local.y - bough.y) / max(0.01, bough.h)
                if v >= -0.05 && v <= 1.02 && abs(u) <= (1.0 - 0.65 * max(0, v)) * 1.05 {
                    return .tree(tier: bough.index)
                }
            }
        }
        return nil
    }

    public mutating func beginGiftDrag(index: Int, at discPoint: SIMD2<Double>) {
        gifts.beginDrag(giftIndex: index, at: discPoint)
    }

    public mutating func updateGiftDrag(to discPoint: SIMD2<Double>) {
        gifts.updateDrag(to: discPoint)
    }

    public mutating func endGiftDrag() {
        gifts.endDrag()
    }

    public mutating func disturbSnow(fromAngle: Double, toAngle: Double, velocity: SIMD2<Double>) {
        rim.disturbSnow(fromAngle: fromAngle, toAngle: toAngle, velocity: velocity)
        // Clear settled flakes in the brushed strip.
        let lo = min(fromAngle, toAngle) - 0.075
        let hi = max(fromAngle, toAngle) + 0.075
        settledRecords.removeAll { rec in
            if case .rim(let angle, _) = rec.flake.surface {
                return angle >= lo && angle <= hi
            }
            return false
        }
    }

    public mutating func pullOrnament(index: Int, toward discPoint: SIMD2<Double>, dt: Double) {
        guard hasTreePose else { return }
        ornaments.pull(index: index, toward: discPoint, tree: tree.frame, treeScale: treeScale, dt: dt)
    }

    mutating func flickOrnament(index: Int, angularVelocity: Double) {
        ornaments.impulse(index: index, angularVelocity: angularVelocity)
    }

    public mutating func pullTree(tier: Int, horizontal: Double, vertical: Double = 0, shakeStrain: Double = 0) {
        guard hasTreePose else { return }
        tree.applyExternalImpulse(tier: tier, horizontal: horizontal, vertical: vertical, shakeStrain: shakeStrain)
        if abs(horizontal) > 1.2 {
            // Shake loose a few settled tree flakes on that tier.
            var localRNG = rng
            settledRecords.removeAll { rec in
                if case .tree(let t, _, _) = rec.flake.surface, abs(t - tier) <= 1 {
                    return Self.drawRandom(&localRNG) < 0.35
                }
                return false
            }
            rng = localRNG
        }
    }

    // MARK: - Simulation Step

    public mutating func advance(dt: Double, windowDeltaX: Double = 0, windowDeltaY: Double = 0,
                          showsTree: Bool) {
        guard dt.isFinite && dt > 0 else { return }
        setTreeVisible(showsTree)
        // An event after sleep must not become a shove across the old delta.
        let dx = dt <= 0.25 && windowDeltaX.isFinite ? windowDeltaX : 0
        let dy = dt <= 0.25 && windowDeltaY.isFinite ? windowDeltaY : 0
        let stepDt = min(0.1, dt)
        var newLandings: [SettledRecord] = []

        if !showsTree {
            rim.advanceWithLandings(
                dt: dt, windowDeltaX: dx, windowDeltaY: dy,
                onRimLanding: { landing in
                    Self.appendRimLanding(landing, nextID: &nextSettledID, rng: &rng, into: &newLandings)
                },
                interceptFlake: { _, _, _ in false }
            )
            retryRimContacts()
            time += stepDt
            updateSettledFlakes(dt: stepDt, windowDeltaX: dx, windowDeltaY: dy,
                                newRecords: newLandings, showsTree: false)
            return
        }

        var movingTree = tree
        var catchingGifts = gifts
        let snowfallMassScale = rim.snowfallMassScale
        let currentBase = movingTree.frame.base
        let currentTreeScale = treeScale
        var localID = nextSettledID
        var localRNG = rng

        rim.advanceWithLandings(
            dt: dt, windowDeltaX: dx, windowDeltaY: dy,
            onRimLanding: { landing in
                Self.appendRimLanding(landing, nextID: &localID, rng: &localRNG, into: &newLandings)
            },
            interceptFlake: { from, to, mass in
                let radius = ChristmasSnowSimulation.visibleFlakeRadius(forArea: mass, snowfallMassScale: snowfallMassScale)
                // Map falling flake into tree simulation space (accounts for visual treeScale).
                let fromTree = currentTreeScale == 1.0 ? from : currentBase + (from - currentBase) / currentTreeScale
                let toTree = currentTreeScale == 1.0 ? to : currentBase + (to - currentBase) / currentTreeScale
                let treeRadius = radius / currentTreeScale

                if let contact = movingTree.interceptFlakeContact(from: fromTree, to: toTree, mass: mass, radius: treeRadius) {
                    // The branch snow patch already absorbs this flake's mass visibly.
                    // Only spawn a brief melting glint tucked onto non-star puffs (never
                    // permanently floating beads hovering above the star or bough caps).
                    if !contact.isStar {
                        let tuckedLocal = SIMD2(contact.localPoint.x, contact.localPoint.y - 0.005)
                        let rec = Self.makeSettledRecord(
                            id: &localID, rng: &localRNG,
                            surface: .tree(tier: contact.tier, localPoint: tuckedLocal, isStar: false),
                            x: to.x, y: to.y - 0.005 * currentTreeScale, z: 0.15,
                            radius: radius * 0.85, accumulates: false
                        )
                        newLandings.append(rec)
                    }
                    return true
                }
                if let giftHit = catchingGifts.interceptFlakeContact(from: from, to: to, mass: mass) {
                    if giftHit.accumulated {
                        let rec = Self.makeSettledRecord(
                            id: &localID, rng: &localRNG,
                            surface: .gift(giftIndex: giftHit.giftIndex, localPoint: giftHit.localPoint),
                            x: to.x, y: to.y, z: 0.25, radius: radius, accumulates: true
                        )
                        newLandings.append(rec)
                        return true
                    } else if currentTreeScale > 1.01 {
                        // Gift roof is full: flake still lands briefly and melts on the lid.
                        let rec = Self.makeSettledRecord(
                            id: &localID, rng: &localRNG,
                            surface: .gift(giftIndex: giftHit.giftIndex, localPoint: giftHit.localPoint),
                            x: to.x, y: to.y, z: 0.25, radius: radius, accumulates: false
                        )
                        newLandings.append(rec)
                        return true
                    }
                }
                // In visual presentation mode (treeScale > 1), a portion of flakes
                // brushing the green pine needles settle and melt directly on the foliage.
                if currentTreeScale > 1.01,
                   let needleHit = movingTree.hitFoliage(from: fromTree, to: toTree),
                   Self.drawRandom(&localRNG) < 0.26 {
                    let rec = Self.makeSettledRecord(
                        id: &localID, rng: &localRNG,
                        surface: .tree(tier: needleHit.tier, localPoint: needleHit.localPoint, isStar: false),
                        x: to.x, y: to.y, z: 0.20, radius: radius, accumulates: false
                    )
                    newLandings.append(rec)
                    return true
                }
                return false
            }
        )
        nextSettledID = localID
        rng = localRNG
        gifts = catchingGifts
        retryRimContacts()
        time += stepDt

        // Advance movable gifts, snow plowing, lid shedding, and trunk brushing.
        let snowReader = rim
        let giftStep = gifts.advance(dt: dt, windowDeltaX: dx, windowDeltaY: dy,
                                     snowDepthAt: { snowReader.snowDepth(at: $0) })
        for plow in giftStep.plows {
            rim.plowSnow(fromAngle: plow.fromAngle, toAngle: plow.toAngle,
                         halfWidth: plow.halfWidth, speed: plow.speed)
            let lo = min(plow.fromAngle, plow.toAngle) - plow.halfWidth - 0.02
            let hi = max(plow.fromAngle, plow.toAngle) + plow.halfWidth + 0.02
            settledRecords.removeAll { rec in
                if case .rim(let angle, _) = rec.flake.surface {
                    return angle >= lo && angle <= hi
                }
                return false
            }
        }
        for shed in giftStep.shed {
            rim.spawnExternalClump(at: shed.position, velocity: shed.velocity, area: shed.area)
        }
        if abs(giftStep.treeNudge) > 1e-4 {
            movingTree.applyExternalImpulse(tier: 0, horizontal: -giftStep.treeNudge * 4.5, vertical: 0)
        }

        let placement = ChristmasTreePlacement(snow: rim.frame, time: time)
        let contactRim = rim
        let hits = movingTree.advance(dt: dt, windowDeltaX: dx, windowDeltaY: dy,
                                      base: placement.base, lean: placement.lean,
                                      surfaceHeight: { contactRim.surfaceHeight(atX: $0) })
        for hit in hits {
            let amount = rim.depositFallingTreeSnow(x: hit.x, mass: hit.mass)
            treeSnowTransferred += amount
            putOnHold(x: hit.x, mass: hit.mass - amount)
        }
        tree = movingTree
        hasTreePose = true

        // Advance hanging ornament string-pendulum physics against live tree pose.
        ornaments.advance(dt: dt, windowDeltaX: dx, windowDeltaY: dy,
                          tree: tree.frame, treeScale: treeScale)

        updateSettledFlakes(dt: stepDt, windowDeltaX: dx, windowDeltaY: dy,
                            newRecords: newLandings, showsTree: true)
    }

    // MARK: - Landed Flakes (Melting & Real Accumulation)

    private static func appendRimLanding(_ landing: ChristmasFlakeLanding,
                                         nextID: inout UInt64, rng: inout UInt64,
                                         into list: inout [SettledRecord]) {
        // Flakes outside the bank or foreground/background melt; on the bank,
        // ~65% stay and blend into the snowpack while ~35% delicately melt.
        let stays = landing.accumulated && drawRandom(&rng) < 0.65
        let rec = makeSettledRecord(
            id: &nextID, rng: &rng,
            surface: .rim(angle: landing.angle, radialOffset: 0),
            x: landing.x, y: landing.y, z: landing.z,
            radius: landing.radius, accumulates: stays
        )
        list.append(rec)
    }

    private static func makeSettledRecord(
        id: inout UInt64, rng: inout UInt64,
        surface: ChristmasSettledFlake.Surface,
        x: Double, y: Double, z: Double, radius: Double, accumulates: Bool
    ) -> SettledRecord {
        let rot = drawRandom(&rng) * 2 * .pi
        let meltDuration = accumulates ? (22.0 + 18.0 * drawRandom(&rng)) : (1.55 + 1.55 * drawRandom(&rng))
        let flake = ChristmasSettledFlake(
            id: id, surface: surface, z: z, baseRadius: radius, rotation: rot,
            x: x, y: y, scaleX: 1, scaleY: 1, alpha: 0.94, accumulates: accumulates
        )
        id &+= 1
        return SettledRecord(flake: flake, age: 0, meltDuration: meltDuration)
    }

    private mutating func updateSettledFlakes(dt: Double, windowDeltaX: Double, windowDeltaY: Double,
                                              newRecords: [SettledRecord], showsTree: Bool) {
        if !newRecords.isEmpty {
            settledRecords.append(contentsOf: newRecords)
        }
        let shakeStrength = hypot(windowDeltaX, windowDeltaY) / max(dt, 1.0 / 120.0)
        let tf = showsTree && hasTreePose ? tree.frame : nil
        let giftList = showsTree ? gifts.frame.gifts : []

        for i in settledRecords.indices.reversed() {
            var rec = settledRecords[i]
            rec.age += dt

            // Strong shake knocks loose settled flecks.
            if shakeStrength > 2.2 && nextRandom() < min(0.5, (shakeStrength - 2.0) * dt * 2.5) {
                settledRecords.remove(at: i)
                continue
            }

            // Recompute live world position attached to its surface!
            switch rec.flake.surface {
            case .rim(let angle, let offset):
                let r = 1.0 + rim.snowDepth(at: angle) + offset
                if ChristmasGround.isFlat {
                    rec.flake.x = angle
                    rec.flake.y = r
                } else {
                    rec.flake.x = sin(angle) * r
                    rec.flake.y = cos(angle) * r
                }
            case .tree(let tier, let localPt, _):
                guard let tf, tf.tiers.indices.contains(tier) else {
                    settledRecords.remove(at: i)
                    continue
                }
                let posed = tf.tiers[tier].point(localPt)
                let c = cos(tf.lean), s = sin(tf.lean)
                let rotated = SIMD2(c * posed.x + s * posed.y, -s * posed.x + c * posed.y)
                let world = tf.base + rotated * treeScale
                rec.flake.x = world.x
                rec.flake.y = world.y
            case .gift(let giftIndex, let localPt):
                guard giftList.indices.contains(giftIndex) else {
                    settledRecords.remove(at: i)
                    continue
                }
                let world = giftList[giftIndex].world(localPt)
                rec.flake.x = world.x
                rec.flake.y = world.y
            }

            if rec.flake.accumulates {
                // Settle and compact gently into a tiny snow grain, stay visible,
                // then gradually blend into the underlying snowpack after many seconds.
                let settleT = min(1, rec.age / 1.1)
                let smoothSettle = settleT * settleT * (3 - 2 * settleT)
                rec.flake.scaleX = 1.0 + 0.22 * smoothSettle
                rec.flake.scaleY = 1.0 - 0.36 * smoothSettle
                let fadeStart = rec.meltDuration * 0.72
                if rec.age >= rec.meltDuration {
                    settledRecords.remove(at: i)
                    continue
                } else if rec.age > fadeStart {
                    let u = (rec.age - fadeStart) / max(0.1, rec.meltDuration - fadeStart)
                    rec.flake.alpha = 0.86 * (1 - u * u)
                } else {
                    rec.flake.alpha = 0.94 - 0.08 * smoothSettle
                }
            } else {
                // Melting flake: pause briefly on contact, then steadily shrink and fade away.
                let hold = 0.22
                if rec.age >= rec.meltDuration {
                    settledRecords.remove(at: i)
                    continue
                }
                let meltT = max(0, (rec.age - hold) / max(0.1, rec.meltDuration - hold))
                let ease = meltT * meltT * (3 - 2 * meltT)
                rec.flake.scaleX = 1.0 - 0.76 * ease
                rec.flake.scaleY = 1.0 - 0.84 * ease
                rec.flake.alpha = 0.92 * (1 - ease)
            }
            settledRecords[i] = rec
        }

        // Enforce soft caps, dropping oldest first so performance stays O(1).
        var meltingCount = 0, accCount = 0
        for rec in settledRecords {
            if rec.flake.accumulates { accCount += 1 } else { meltingCount += 1 }
        }
        if meltingCount > Self.maxMeltingFlakes || accCount > Self.maxAccumulatedFlakes {
            var dropMelt = max(0, meltingCount - Self.maxMeltingFlakes)
            var dropAcc = max(0, accCount - Self.maxAccumulatedFlakes)
            settledRecords.removeAll { rec in
                if rec.flake.accumulates {
                    if dropAcc > 0 { dropAcc -= 1; return true }
                } else {
                    if dropMelt > 0 { dropMelt -= 1; return true }
                }
                return false
            }
        }
    }

    private mutating func nextRandom() -> Double {
        Self.drawRandom(&rng)
    }

    private static func drawRandom(_ state: inout UInt64) -> Double {
        state &+= 0x9E3779B97F4A7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58476D1CE4E5B9
        value = (value ^ (value >> 27)) &* 0x94D049BB133111EB
        value ^= value >> 31
        return Double(value >> 11) * 0x1p-53
    }

    /// If every sliding slot is occupied, keep the residual snow at its
    /// landing contact and retry. Do not respawn it at the tree or discard mass.
    private mutating func putOnHold(x: Double, mass: Double) {
        guard x.isFinite, abs(x) <= 1, mass.isFinite, mass > 1e-9 else { return }
        if let i = pendingAtRim.firstIndex(where: { abs($0.x - x) < 0.033 }) {
            let pending = pendingAtRim[i]
            pendingAtRim[i] = ChristmasTreeSnowDeposit(x: pending.x, mass: pending.mass + mass)
        } else {
            pendingAtRim.append(ChristmasTreeSnowDeposit(x: x, mass: mass))
        }
    }

    private mutating func retryRimContacts() {
        guard !pendingAtRim.isEmpty else { return }
        let waiting = pendingAtRim
        pendingAtRim.removeAll(keepingCapacity: true)
        for hit in waiting {
            let amount = rim.depositFallingTreeSnow(x: hit.x, mass: hit.mass)
            treeSnowTransferred += amount
            putOnHold(x: hit.x, mass: hit.mass - amount)
        }
    }

    public func frame(showsTree: Bool) -> ChristmasSceneFrame {
        let snow = rim.frame
        let settled = settledRecords.map(\.flake)
        guard showsTree else {
            return ChristmasSceneFrame(snow: snow, tree: nil, giftSnow: nil,
                                       ornaments: [], settled: settled, time: time)
        }
        if hasTreePose {
            return ChristmasSceneFrame(snow: snow, tree: tree.frame, giftSnow: gifts.frame,
                                       ornaments: ornaments.poses, settled: settled, time: time)
        }
        let placement = ChristmasTreePlacement(snow: snow, time: time)
        return ChristmasSceneFrame(snow: snow, tree: .rest(base: placement.base, lean: placement.lean),
                                   giftSnow: gifts.frame, ornaments: ornaments.poses,
                                   settled: settled, time: time)
    }
}

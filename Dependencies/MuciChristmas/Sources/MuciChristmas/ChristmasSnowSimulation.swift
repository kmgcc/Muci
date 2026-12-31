//
//  ChristmasSnowSimulation.swift
//  kmgccc_player
//

import Foundation

/// Angles increase clockwise from twelve o'clock. The painted snow straddles
/// the rim: outer radius = 1 + depth, inner radius = 1 - lip.
nonisolated struct ChristmasSnowSample: Sendable, Equatable {
    let angle, depth, lip: Double
}

public nonisolated struct ChristmasSnowParticle: Sendable, Equatable {
    let x, y, z, radius, alpha, rotation: Double
    let isClump: Bool
    // An equal-area ellipse: radius * stretch along the rim, radius / stretch
    // along the normal. Rotation describes the rolling pigment, not the tangent.
    var touchingRim = false
    var restingOnRim = false
    var stretch = 1.0
    var id: UInt64 = 0
    var carriedLip = 0.0
    var normalX = 0.0
    var normalY = 1.0
}

public nonisolated struct ChristmasSnowFrame: Sendable, Equatable {
    let cap: [ChristmasSnowSample]
    public let particles: [ChristmasSnowParticle]
    let sway, energy: Double
    let leftEdge: Double
    let rightEdge: Double
    let cornerRadius: Double

    init(cap: [ChristmasSnowSample], particles: [ChristmasSnowParticle],
         sway: Double, energy: Double,
         leftEdge: Double = -0.506, rightEdge: Double = 0.506, cornerRadius: Double = 0.184) {
        self.cap = cap
        self.particles = particles
        self.sway = sway
        self.energy = energy
        self.leftEdge = leftEdge
        self.rightEdge = rightEdge
        self.cornerRadius = cornerRadius
    }
}

nonisolated struct ChristmasFlakeLanding: Sendable, Equatable {
    let x, y, z, radius, rotation: Double
    let angle: Double
    let accumulated: Bool
}

/// Local simulation only; no display link, clock, AppKit or audio dependencies.
/// All distances are disc radii. The centre is (0, 0); +y is up, +z toward us.
/// Retained snow is a 1-D height field. Its moving front changes representation
/// from bed cells to cohesive packets; both use area in disc radii².
public nonisolated struct ChristmasSnowSimulation {
    /// A painted dot represents a small tuft, not a solid disc of packed
    /// snow. Apply this conversion exactly once, before any surface catches it.
    public static let productionSnowfallMassScale = 1.0 / 120
    let snowfallMassScale: Double

    static func visibleFlakeRadius(forArea area: Double,
                                   snowfallMassScale: Double = productionSnowfallMassScale) -> Double {
        sqrt(max(0, area) / (0.78 * .pi * snowfallMassScale))
    }

    private static let pitch = 0.022
    private static let shoulder = 0.28
    private static let support = 22           // initial snow support around tree (±0.484)
    private static let maxLeftSupport = 420   // up to ~9.24 * R (~1250 pt) to the left
    private static let originIndex = maxLeftSupport + 2
    private static let count = originIndex + support + 3
    private static let extent = Double(support + 1) * pitch
    private static let maxFlakes = 42
    private static let maxClumps = 32

    private struct Bank {
        let angle, baseCapacity, lipRatio: Double
        var capacity: Double
        let firstCoat, crest, bonded: Double
        var depth: Double
    }

    private struct Flake {
        var x, y, phase, age: Double
        let z, radius, speed: Double
    }

    private struct Clump {
        let side, z: Double
        var id: UInt64
        var area, progress, speed, stretch, strength: Double
        var x = 0.0, y = 0.0, rotation = 0.0, strain = 0.0
        var carriedLip = 0.0
        var canCatch = false
        var grip = 0.0
        var flight: SIMD2<Double>?

        var radius: Double { sqrt(area / .pi) }
    }

    private var seed: UInt64
    private var nextID: UInt64 = 1
    private var bank: [Bank] = []
    private(set) var leftEdge: Double = -Double(support + 1) * pitch
    private(set) var rightEdge: Double = Double(support + 1) * pitch
    private(set) var cornerRadius: Double = 25.0 / 136.0
    private var activeLeftIndex: Int = originIndex - support
    private var activeRightIndex: Int = originIndex + support
    private var flakes: [Flake] = []
    private var clumps: [Clump] = []
    private var untilFlake = 0.0
    private var windowVelocity = SIMD2<Double>.zero
    private var slip = 0.0
    private var energy = 0.0
    private var releaseBudget = 0.5
    private var sway = 0.0
    private var swayVelocity = 0.0
    private var breeze = 0.0

    /// Dynamic snowfall intensity from the daily weather rhythm:
    /// 0 = clear pause (no new flakes spawn; airborne flakes land naturally),
    /// 1 = standard steady snowfall, >1 = livelier twilight/evening flurry.
    var snowfallIntensity: Double = 1.0 {
        didSet {
            let clamped = snowfallIntensity.isFinite ? min(1.6, max(0, snowfallIntensity)) : 1.0
            if snowfallIntensity != clamped { snowfallIntensity = clamped }
        }
    }

    init(seed: UInt64 = 25,
         snowfallMassScale: Double = Self.productionSnowfallMassScale,
         initialSnowfallIntensity: Double = 1.0) {
        self.seed = seed
        self.snowfallMassScale = snowfallMassScale.isFinite && snowfallMassScale > 0
            ? min(1, snowfallMassScale) : Self.productionSnowfallMassScale
        let clampedIntensity = initialSnowfallIntensity.isFinite
            ? min(1.6, max(0, initialSnowfallIntensity)) : 1.0
        self.snowfallIntensity = clampedIntensity
        bank.reserveCapacity(Self.count)
        flakes.reserveCapacity(Self.maxFlakes)
        clumps.reserveCapacity(Self.maxClumps)

        let phase = random() * 2 * .pi
        for i in 0..<Self.count {
            let offset = i - Self.originIndex
            let angle = Double(offset) * Self.pitch
            let ridges = 0.005 * sin(8 * angle + phase) + 0.004 * cos(19 * angle - phase)
            let baseCap = 0.062 + 0.25 * ridges
            let inTreeZone = abs(offset) <= Self.support
            let edge = max(0, (abs(angle) - Self.shoulder) / (Self.extent - Self.shoulder))
            let flatTaper = ChristmasGround.isFlat ? (1 - 0.55 * edge * edge) : (cos(angle) * (1 - 0.42 * edge))
            let launch = inTreeZone ? (0.064 + ridges) * flatTaper * 0.84 : 0
            let toe = abs(offset) == Self.support ? 0.63 : abs(offset) == Self.support - 1 ? 0.89 : 1.0
            let capacity = inTreeZone ? baseCap * toe : 0
            let t = min(1, max(0, (abs(angle) - 0.08) / 0.33))
            let flank = t * t * (3 - 2 * t)
            let first = 0.005 + 0.012 * flank + 0.07 * ridges
            let crest = 0.056 - 0.034 * flank + 0.25 * ridges
            let grain = 0.50 + 0.46 * cos(28 * angle + phase) + 0.20 * sin(49 * angle - phase)
            let bonded = grain < 0.22 ? 0 : (0.0018 + 0.0052 * grain) * (0.75 + 0.25 * flank)
            let lip = 0.42 + 0.08 * sin(14 * angle + phase) + 0.06 * cos(25 * angle)
            bank.append(Bank(angle: angle, baseCapacity: baseCap, lipRatio: lip, capacity: capacity,
                             firstCoat: first, crest: crest, bonded: bonded, depth: min(launch, capacity)))
        }
        // An already inhabited scene during snowfall, or calm clear air if launched during a pause.
        let initialCount = clampedIntensity <= 0.005 ? 0 : max(2, min(28, Int(round(22 * min(1.25, clampedIntensity)))))
        for _ in 0..<initialCount { addFlake(initial: true) }
    }

    /// Update flat top-edge bounds in scene units (x = 0 at tree).
    /// Enables snow piling across the entire left span while keeping edges rounded.
    mutating func setBarBounds(leftEdge newLeft: Double, rightEdge newRight: Double, cornerRadius newCorner: Double) {
        guard newLeft.isFinite, newRight.isFinite, newCorner.isFinite else { return }
        let clampedLeft = min(-Self.extent, max(-Double(Self.maxLeftSupport) * Self.pitch, newLeft))
        let clampedRight = max(0.35, min(Self.extent, newRight))
        let clampedCorner = max(0.08, min(0.45, newCorner))
        guard abs(clampedLeft - leftEdge) > 1e-4 || abs(clampedRight - rightEdge) > 1e-4
                || abs(clampedCorner - cornerRadius) > 1e-4 else { return }
        leftEdge = clampedLeft
        rightEdge = clampedRight
        cornerRadius = clampedCorner

        let leftIdx = max(2, Self.originIndex + Int(ceil(clampedLeft / Self.pitch)))
        let rightIdx = min(Self.count - 3, Self.originIndex + Int(floor(clampedRight / Self.pitch)))
        activeLeftIndex = leftIdx
        activeRightIndex = rightIdx

        for i in bank.indices {
            if i < leftIdx || i > rightIdx {
                bank[i].capacity = 0
                if bank[i].depth > 0 { bank[i].depth = 0 }
            } else {
                let distEdge = min(i - leftIdx, rightIdx - i)
                let toe = distEdge == 0 ? 0.63 : distEdge == 1 ? 0.89 : 1.0
                bank[i].capacity = bank[i].baseCapacity * toe
                if bank[i].depth > bank[i].capacity * 1.15 {
                    bank[i].depth = bank[i].capacity * 1.15
                }
            }
        }
    }

    private func surfaceNormal(forX x: Double) -> SIMD2<Double> {
        if !ChristmasGround.isFlat {
            return SIMD2(0, 1)
        }
        if x < leftEdge {
            let theta = min(.pi * 0.52, (leftEdge - x) / cornerRadius)
            return SIMD2(-sin(theta), cos(theta))
        } else if x > rightEdge {
            let theta = min(.pi * 0.52, (x - rightEdge) / cornerRadius)
            return SIMD2(sin(theta), cos(theta))
        }
        return SIMD2(0, 1)
    }

    var frame: ChristmasSnowFrame {
        let lo = max(0, activeLeftIndex - 1)
        let hi = min(bank.count - 1, activeRightIndex + 1)
        let cap = bank[lo...hi].map {
            ChristmasSnowSample(angle: $0.angle, depth: $0.depth, lip: $0.depth * $0.lipRatio)
        }
        var particles: [ChristmasSnowParticle] = []
        particles.reserveCapacity(flakes.count + clumps.count)
        for f in flakes {
            let opacity = min(1, f.age * 2.4) * edgeFade(x: f.x, y: f.y)
            particles.append(ChristmasSnowParticle(
                x: f.x, y: f.y, z: f.z, radius: f.radius, alpha: opacity, rotation: f.phase, isClump: false
            ))
        }
        for c in clumps {
            let n = surfaceNormal(forX: c.progress * c.side)
            particles.append(ChristmasSnowParticle(
                x: c.x, y: c.y, z: c.z, radius: c.radius, alpha: edgeFade(x: c.x, y: c.y),
                rotation: c.rotation, isClump: true, touchingRim: c.flight == nil,
                restingOnRim: c.grip > 0, stretch: c.stretch, id: c.id, carriedLip: c.carriedLip,
                normalX: n.x, normalY: n.y
            ))
        }
        return ChristmasSnowFrame(
            cap: cap, particles: particles, sway: sway, energy: energy,
            leftEdge: leftEdge, rightEdge: rightEdge, cornerRadius: cornerRadius
        )
    }

    /// Pass the displacement since the previous tick, not absolute screen coordinates.
    /// A delayed tick must not replay seconds of missed frames or a suspended drag.
    /// Returning true transfers the whole flake to a branch before ground contact.
    mutating func advance(
        dt: Double, windowDeltaX: Double = 0, windowDeltaY: Double = 0,
        interceptFlake: (SIMD2<Double>, SIMD2<Double>, Double) -> Bool = { _, _, _ in false }
    ) {
        advanceWithLandings(dt: dt, windowDeltaX: windowDeltaX, windowDeltaY: windowDeltaY,
                            onRimLanding: { _ in }, interceptFlake: interceptFlake)
    }

    mutating func advanceWithLandings(
        dt: Double, windowDeltaX: Double = 0, windowDeltaY: Double = 0,
        onRimLanding: (ChristmasFlakeLanding) -> Void,
        interceptFlake: (SIMD2<Double>, SIMD2<Double>, Double) -> Bool
    ) {
        guard dt.isFinite, dt > 0 else { return }
        let duration = min(0.1, dt)
        func velocity(_ delta: Double) -> Double {
            guard delta.isFinite, dt <= 0.25 else { return 0 }
            return min(10, max(-10, delta / max(dt, 1 / 240)))
        }
        let target = SIMD2(velocity(windowDeltaX), velocity(windowDeltaY))
        // Use fine 90 Hz substeps while shaking or sliding clumps; when calm,
        // 30 Hz (1 step per calm display frame) keeps gentle snowfall exact at 1/3 CPU.
        let needsFineSteps = energy > 0.015 || !clumps.isEmpty
            || abs(windowVelocity.x) > 0.03 || abs(windowVelocity.y) > 0.03
            || abs(target.x) > 0.03 || abs(target.y) > 0.03
            || abs(swayVelocity) > 0.05 || abs(slip) > 0.005
        let rate = needsFineSteps ? 90.0 : 30.0
        let steps = max(1, Int(ceil(duration * rate)))
        let h = duration / Double(steps)
        for _ in 0..<steps {
            // Smooth quantized window positions before measuring acceleration.
            let impulse = (target - windowVelocity) * (1 - exp(-h / 0.055))
            windowVelocity += impulse
            moveBank(dt: h, impulse: impulse)
            moveFlakes(dt: h, onRimLanding: onRimLanding, intercept: interceptFlake)
            moveClumps(dt: h, impulse: impulse)
        }
    }

    private mutating func moveBank(dt: Double, impulse: SIMD2<Double>) {
        // A weighty, well-damped cantilever: gentle drags feel composed and steady.
        breeze += dt
        let wind = 0.005 * sin(1.3 * breeze) + 0.003 * cos(2.2 * breeze)
        swayVelocity += ((wind - sway) * 52 - 9.4 * swayVelocity) * dt - 0.22 * impulse.x
        sway = min(0.20, max(-0.20, sway + swayVelocity * dt))

        // Conservative downhill advection of only the loose layer. Traverse
        // against the flow so no parcel can move twice, or regrow a calved edge.
        slip = (slip - impulse.x * 0.09) * exp(-dt * 5)
        if abs(slip) > 0.001 {
            let fraction = min(0.4, abs(slip) * dt / Self.pitch)
            let direction = slip > 0 ? 1 : -1
            for k in 1..<(bank.count - 1) {
                let i = direction > 0 ? bank.count - 1 - k : k
                let j = i + direction
                guard bank[j].depth > max(0.0045, bank[j].bonded + 0.001) else { continue }
                let loose = max(0, bank[i].depth - 0.42 * bank[i].capacity)
                let amount = min(loose * fraction, max(0, bank[j].capacity - bank[j].depth))
                bank[i].depth -= amount
                bank[j].depth += amount
            }
        }

        // Granular angle-of-repose slumping & crest rounding between occupied
        // cells: sharp post-shake spikes relax smoothly without bridging true gaps.
        relaxSlope(dt: dt)

        // Ignore small mouse jitter. Reversals repeatedly break the bonds
        // between adjacent cells; long, gentle drags only shed a few crumbs.
        let jolt = max(0, abs(impulse.x) - 9 * dt) + 0.65 * max(0, abs(impulse.y) - 12 * dt)
        energy = min(1, energy * exp(-dt * 2.8) + 0.052 * jolt)
        let motion = max(0, abs(windowVelocity.x) + 0.45 * abs(windowVelocity.y) - 0.45)
        releaseBudget += dt * 0.85 * motion + jolt * (0.19 + 0.105 * energy)
        while releaseBudget >= 1 {
            releaseBudget -= 1
            let drag = abs(impulse.x) > 4 * dt ? impulse.x : windowVelocity.x
            let side: Double = abs(drag) > 0.01 ? (drag > 0 ? -1 : 1) : (random() < 0.5 ? -1 : 1)
            calve(side: side, hard: energy > 0.16 || abs(impulse.x) + abs(impulse.y) > 34 * dt)
        }
    }

    /// Peel a contiguous strip from the current exposed face, never from a
    /// random point further down the disc. Transfer its area and first moment.
    private mutating func calve(side: Double, hard: Bool = false) {
        guard clumps.count < Self.maxClumps else { return }
        let direction = Int(side)
        // A hard reversal shears down to a thin bonded layer. Strip the
        // crest too, rather than leaving a permanent tall peg in the middle.
        let limit = max(-1, 11 - Int(14 * energy))
        var edge = Self.support
        let crust = max(0.008, 0.012 * energy)
        while edge > limit && bank[Self.originIndex + direction * edge].depth <= crust {
            edge -= 1
        }
        guard edge > limit else { return }
        let width = min(edge - limit, 1 + Int(random() * 1.45 + 1.95 * energy))
        var area = 0.0, moment = 0.0, lip = 0.0
        // The tensile crack runs farther into the light top coat than into
        // the denser base. Take that sloping wedge into the SAME packet.
        let span = min(edge - limit, width + 2)
        for offset in 0..<span {
            let j = Self.originIndex + direction * (edge - offset)
            let base = hard ? min(bank[j].bonded, bank[j].depth) : 0
            let cut = offset < width ? 1.0 : offset == width ? 0.55 : 0.17
            let kept = base + (bank[j].depth - base) * (1 - cut)
            let mass = (bank[j].depth - kept) * Self.pitch
            area += mass
            moment += mass * abs(bank[j].angle)
            lip += mass * bank[j].depth * bank[j].lipRatio
            bank[j].depth = kept
        }
        let radius = sqrt(area / .pi)
        let length = Double(width) + Double(span - width) * 0.36
        let stretch = min(2.15, max(1, length * Self.pitch * 0.63 / radius))
        slide(side: side, angle: moment / area, area: area, stretch: stretch, lip: lip / area, canCatch: hard)
    }

    private mutating func slide(side: Double, angle: Double, area: Double,
                                stretch: Double, lip: Double = 0, canCatch: Bool = false) {
        var c = Clump(side: side, z: 0.2 + 0.8 * random(), id: nextID, area: area,
                      progress: angle, speed: 0.17 + 0.38 * random() + 0.19 * energy,
                      stretch: stretch, strength: 0.40 + 1.12 * random())
        nextID &+= 1
        c.carriedLip = lip
        c.canCatch = canCatch
        seat(&c)
        clumps.append(c)
    }

    private func seat(_ c: inout Clump) {
        let x = c.progress * c.side
        if ChristmasGround.isFlat {
            let h = c.radius / c.stretch
            if x < leftEdge {
                let arc = leftEdge - x
                let theta = arc / cornerRadius
                let r = cornerRadius + h
                c.x = leftEdge - sin(theta) * r
                c.y = (1.0 - cornerRadius) + cos(theta) * r
            } else if x > rightEdge {
                let arc = x - rightEdge
                let theta = arc / cornerRadius
                let r = cornerRadius + h
                c.x = rightEdge + sin(theta) * r
                c.y = (1.0 - cornerRadius) + cos(theta) * r
            } else {
                c.x = x
                c.y = 1 + depth(at: x) + h
            }
        } else {
            let distance = 1 + depth(at: x) + c.radius / c.stretch
            c.x = sin(x) * distance
            c.y = cos(x) * distance
        }
    }

    private mutating func moveClumps(dt: Double, impulse: SIMD2<Double>) {
        let gravity = 5.3
        for i in clumps.indices.reversed() {
            var c = clumps[i]
            if var velocity = c.flight {
                velocity -= impulse * 0.12
                velocity.y -= gravity * dt
                c.x += velocity.x * dt
                c.y += velocity.y * dt
                c.stretch += (1 - c.stretch) * (1 - exp(-dt * 11))
                // Resolve only the inward velocity on re-contact. Removing
                // the horizontal velocity would make the snow hang in space.
                if ChristmasGround.isFlat {
                    let target = 1 + depth(at: c.x) + c.radius / c.stretch
                    if c.x >= leftEdge && c.x <= rightEdge && c.y < target && velocity.y < 0 {
                        // Landed back on the flat bar top: merge into the snowbank so swept snow stays!
                        let absorbed = depositClump(at: c.x, area: c.area)
                        if absorbed >= c.area * 0.65 {
                            clumps.remove(at: i)
                            continue
                        }
                        c.area -= absorbed
                        c.y = 1 + depth(at: c.x) + c.radius / c.stretch
                        velocity.y = 0
                        velocity.x *= exp(-dt * 7.5)
                        if abs(velocity.x) < 0.14 {
                            c.flight = nil
                            c.grip = 0.35
                            c.speed = 0
                            c.progress = abs(c.x)
                        } else {
                            c.flight = velocity
                        }
                    } else {
                        c.flight = velocity
                    }
                } else {
                    let distance = hypot(c.x, c.y)
                    let target = 1 + c.radius / c.stretch
                    if distance < target {
                        let n = SIMD2(c.x, c.y) / max(1e-9, distance)
                        c.x = n.x * target
                        c.y = n.y * target
                        velocity -= n * min(0, velocity.x * n.x + velocity.y * n.y)
                    }
                    c.flight = velocity
                }
            } else if c.grip > 0 {
                // Static friction holds this very same packet on the rim.
                // Creep loads the bond on a slope; another jolt can break it.
                if ChristmasGround.isFlat {
                    c.grip = max(0, c.grip - dt * 0.65 - 0.055 * abs(impulse.x))
                    seat(&c)
                } else {
                    let load = max(0, sin(c.progress) - 0.56 * cos(c.progress))
                    let jolt = impulse.x * cos(c.progress) - impulse.y * c.side * sin(c.progress)
                    c.grip = max(0, c.grip - gravity * load * dt - 0.055 * abs(jolt))
                    seat(&c)
                }
            } else if ChristmasGround.isFlat {
                let xPos = c.progress * c.side
                let pastLeft = xPos < leftEdge
                let pastRight = xPos > rightEdge
                if pastLeft || pastRight {
                    // Sliding around the rounded capsule end: accelerate down the curve,
                    // then detach into free-fall and fade away!
                    let edgeSign: Double = pastLeft ? -1 : 1
                    let arc = pastLeft ? (leftEdge - xPos) : (xPos - rightEdge)
                    let theta = arc / cornerRadius
                    let slope = sin(min(.pi * 0.5, theta))
                    c.speed = min(2.8, max(0.22, c.speed + (gravity * slope * 0.85 - c.speed * 1.1) * dt))
                    c.progress += dt * c.speed * (c.side == edgeSign ? 1 : -1)
                    c.carriedLip *= exp(-18 * dt * c.speed)
                    let target = min(2.05, 1.25 + 0.38 * c.speed)
                    c.stretch += (target - c.stretch) * (1 - exp(-dt * 10))
                    seat(&c)
                    let newArc = pastLeft ? (leftEdge - c.progress * c.side) : (c.progress * c.side - rightEdge)
                    let newTheta = newArc / cornerRadius
                    if newTheta >= 1.12 {
                        c.carriedLip = 0
                        let tangent = SIMD2(edgeSign * cos(newTheta), -sin(newTheta))
                        c.flight = tangent * max(0.45, c.speed)
                    }
                } else {
                    // On the flat bar top: slide under inertia & friction; once slow, settle back into the bank.
                    c.speed = max(0, c.speed - c.speed * 2.8 * dt - 0.05 * impulse.x * c.side)
                    c.speed = min(2.3, c.speed)
                    c.progress += dt * c.speed
                    c.carriedLip *= exp(-15 * dt * max(0.2, c.speed))
                    let target = min(1.85, 1.15 + 0.32 * c.speed)
                    c.stretch += (target - c.stretch) * (1 - exp(-dt * 10))
                    seat(&c)
                    if c.speed < 0.12 {
                        let absorbed = depositClump(at: c.progress * c.side, area: c.area)
                        if absorbed >= c.area * 0.55 {
                            clumps.remove(at: i)
                            continue
                        }
                        c.area -= absorbed
                        c.grip = 0.4
                    }
                }
            } else {
                let slope = sin(c.progress)
                c.speed += (gravity * slope - c.speed * 1.65) * dt - 0.038 * impulse.x * c.side
                c.speed = min(2.45, max(0.20, c.speed))
                let previous = c.progress
                c.progress += dt * c.speed
                // The apron on the front of the disc folds into the packet as it rolls.
                c.carriedLip *= exp(-15 * dt * c.speed)
                let target = min(2.18, 1.28 + 0.43 * c.speed + 0.13 * sin(c.rotation))
                c.stretch += (target - c.stretch) * (1 - exp(-dt * 10))
                seat(&c)
                // Curvature, gravity and reversals load the cohesive neck.
                c.strain += (0.28 * gravity * slope + 0.5 * c.speed * c.speed) * dt + 0.009 * abs(impulse.x)
                let distance = 1 + c.radius / c.stretch
                let normal = gravity * cos(c.progress) + 1.85 - c.speed * c.speed * distance
                let pocket = 0.52 + 0.16 * c.z
                if c.canCatch && previous < pocket && c.progress >= pocket &&
                    c.area <= 0.0036 && c.speed < 1.5 &&
                    !clumps.contains(where: { $0.side == c.side && $0.grip > 0 }) {
                    c.canCatch = false
                    c.speed = 0
                    c.grip = 2.5 + 2.7 * c.z
                } else if (c.progress >= 1.18 && normal <= 0) || c.progress >= 1.54 {
                    // Finite adhesion delays separation. Leave on the tangent.
                    c.carriedLip = 0
                    c.flight = SIMD2(c.side * cos(c.progress), -sin(c.progress)) * (distance * c.speed)
                } else if c.progress > 0.53, c.strain > c.strength,
                          c.area >= 0.00096, clumps.count < Self.maxClumps - 7 {
                    // Keep packet slots available for the next real breakaway.
                    fracture(&c)
                }
            }
            c.rotation += c.speed * c.side * dt * 4.5
            let minY = ChristmasGround.isFlat ? (1.0 - cornerRadius * 1.95) : -1.22
            let minX = ChristmasGround.isFlat ? (leftEdge - cornerRadius - 0.28) : -1.30
            let maxX = ChristmasGround.isFlat ? (rightEdge + cornerRadius + 0.28) : 1.30
            if c.x <= minX || c.x >= maxX || c.y <= minY {
                clumps.remove(at: i)
            } else {
                clumps[i] = c
            }
        }
        if clumps.count > 1 { coalesce() }
    }

    /// A crack opens along the arc while both halves still touch. Preserve
    /// area, centroid and tangential momentum; never spray radial debris.
    private mutating func fracture(_ c: inout Clump) {
        let fraction = 0.23 + 0.22 * random()
        var chip = c
        chip.id = nextID
        nextID &+= 1
        chip.area = c.area * fraction
        c.area -= chip.area
        c.strength = .infinity
        chip.strength = .infinity
        chip.stretch = max(1, c.stretch * sqrt(fraction))
        c.stretch = max(1, c.stretch * sqrt(1 - fraction))
        let separation = 0.90 * (c.radius * c.stretch + chip.radius * chip.stretch)
        chip.progress += separation * (1 - fraction)
        c.progress -= separation * fraction
        let speed = 0.27 + 0.28 * random()
        chip.speed += speed * (1 - fraction)
        c.speed -= speed * fraction
        seat(&chip)
        seat(&c)
        clumps.append(chip)
    }

    /// Bounded by 28 live packets; no broad-phase tree or transient grid.
    /// Only closing, overlapping footprints can join, not separating siblings.
    private mutating func coalesce() {
        for i in clumps.indices.reversed() where clumps[i].flight == nil {
            for j in 0..<i where clumps[j].flight == nil {
                var a = clumps[j]
                let b = clumps[i]
                if a.grip > 0 || b.grip > 0 {
                    guard abs(a.z - b.z) < 0.10 else { continue }
                }
                let gap = b.progress - a.progress
                guard a.side == b.side, gap * (b.speed - a.speed) < 0,
                      abs(gap) < 0.92 * (a.radius * a.stretch + b.radius * b.stretch),
                      a.area + b.area < 0.0052 else { continue }
                if b.area > a.area { a.id = b.id }
                a.area += b.area
                let ratio = b.area / a.area
                a.progress += gap * ratio
                a.carriedLip += (b.carriedLip - a.carriedLip) * ratio
                a.speed += (b.speed - a.speed) * ratio
                a.stretch = min(2.2, max(a.stretch, b.stretch) + 0.22)
                a.strain = 0
                a.grip = 0
                a.canCatch = a.canCatch || b.canCatch
                a.strength = 0.32 + random() * 0.60
                seat(&a)
                clumps[j] = a
                clumps.remove(at: i)
                break
            }
        }
    }

    private mutating func addFlake(initial: Bool = false) {
        let z = random() * 2 - 1
        // Soft shoulders and a drifting, scalloped ceiling replace the former
        // uniform 2.30 R × 0.16 R spawn strip. No fixed vertical side walls.
        let x = (random() - 0.5) * 1.22 + (random() - 0.5) * 0.42 + 0.075 * sin(breeze * 0.53)
        let ceiling = 1.85 - 0.45 * x * x - 0.15 * random() + 0.018 * cos(9 * x + breeze * 0.8)
        let speedScale = 0.88 + 0.12 * min(1.3, max(0.3, snowfallIntensity))
        let flake = Flake(
            x: x, y: initial ? 1.15 + (ceiling - 1.15) * random() : ceiling,
            phase: random() * 2 * .pi, age: initial ? 0.5 : 0, z: z,
            radius: 0.0106 + 0.0035 * z + 0.0059 * random(),
            speed: (0.16 + 0.032 * z + 0.072 * random()) * speedScale
        )
        flakes.append(flake)
    }

    private mutating func moveFlakes(
        dt: Double,
        onRimLanding: (ChristmasFlakeLanding) -> Void,
        intercept: (SIMD2<Double>, SIMD2<Double>, Double) -> Bool
    ) {
        if snowfallIntensity <= 0.005 {
            // Clear pause: no new flakes spawn while airborne ones finish landing peacefully.
            untilFlake = 0.05
        } else {
            untilFlake -= dt
            if untilFlake <= 0 {
                let cap = max(2, min(Self.maxFlakes, Int(round(Double(Self.maxFlakes) * min(1.35, snowfallIntensity)))))
                if flakes.count < cap { addFlake() }
                let gap = (0.078 + 0.086 * random()) / max(0.08, snowfallIntensity)
                untilFlake = max(-gap, untilFlake) + gap
            }
        }
        for i in flakes.indices.reversed() {
            var f = flakes[i]
            let from = SIMD2(f.x, f.y)
            f.age += dt
            f.phase += (1.7 + f.z * 0.5) * dt
            f.x += (0.095 * sin(f.phase) + 0.019 * cos(breeze + f.z) - 0.42 * windowVelocity.x) * dt
            f.y -= (f.speed + 0.30 * windowVelocity.y) * dt
            let minY = ChristmasGround.isFlat ? 0.88 : -1.22
            if abs(f.x) >= 1.30 || f.y <= minY || f.y >= 1.87 {
                flakes.remove(at: i)
                continue
            }
            let area = 0.78 * .pi * f.radius * f.radius * snowfallMassScale
            // Gift roofs can sit below the apex on either side of the disc.
            if from.y >= 0.90, f.y < from.y, f.y <= 1.78, intercept(from, SIMD2(f.x, f.y), area) {
                flakes.remove(at: i)
                continue
            }
            if ChristmasGround.isFlat {
                let surfaceY = 1 + depth(at: f.x)
                if f.y <= surfaceY + f.radius * 0.5 && f.x >= leftEdge - 0.08 && f.x <= rightEdge + 0.08 {
                    let accumulates = f.x >= leftEdge && f.x <= rightEdge && abs(f.z) <= 0.34
                    if accumulates {
                        landPowder(at: f.x, area: area)
                    }
                    onRimLanding(ChristmasFlakeLanding(
                        x: f.x, y: surfaceY, z: f.z,
                        radius: f.radius, rotation: f.phase,
                        angle: f.x, accumulated: accumulates
                    ))
                    flakes.remove(at: i)
                    continue
                }
            } else if abs(f.y) <= 1.18, abs(f.x) <= 1.18 {
                let angle = atan2(f.x, f.y)
                let surfaceR = 1 + depth(at: angle)
                if hypot(f.x, f.y) <= surfaceR + f.radius * 0.5 {
                    // Only flakes crossing the disc's shallow support plane
                    // stick and add mass. Foreground/background and flank
                    // flakes still settle briefly and melt in place.
                    let accumulates = abs(angle) < Self.extent && abs(f.z) <= 0.34
                    if accumulates {
                        landPowder(at: angle, area: area)
                    }
                    if abs(angle) < 1.35 {
                        let contactX = sin(angle) * surfaceR
                        let contactY = cos(angle) * surfaceR
                        onRimLanding(ChristmasFlakeLanding(
                            x: contactX, y: contactY, z: f.z,
                            radius: f.radius, rotation: f.phase,
                            angle: angle, accumulated: accumulates
                        ))
                    }
                    flakes.remove(at: i)
                    continue
                }
            }
            flakes[i] = f
        }
    }

    /// Mass-conserving angle-of-repose slumping and peak rounding between
    /// adjacent occupied cells. Never spills across bare gaps (depth == 0).
    private mutating func relaxSlope(dt: Double) {
        let maxDiff = 0.0145
        let slopeRate = 1 - exp(-dt * 5.2)
        let peakRate = 1 - exp(-dt * 6.5)
        var deltas = Array(repeating: 0.0, count: bank.count)
        for i in 1..<(bank.count - 1) {
            let d = bank[i].depth
            guard d > 0.0006 else { continue }
            let leftD = bank[i - 1].depth
            let rightD = bank[i + 1].depth
            // 1. Angle of repose against lower occupied neighbours.
            if leftD > 0.0005 && d - leftD > maxDiff {
                let excess = (d - leftD - maxDiff) * 0.42 * slopeRate
                let room = max(0, bank[i - 1].capacity - leftD)
                let transfer = min(excess, room)
                deltas[i] -= transfer
                deltas[i - 1] += transfer
            }
            if rightD > 0.0005 && d - rightD > maxDiff {
                let excess = (d - rightD - maxDiff) * 0.42 * slopeRate
                let room = max(0, bank[i + 1].capacity - rightD)
                let transfer = min(excess, room)
                deltas[i] -= transfer
                deltas[i + 1] += transfer
            }
            // 2. Round sharp local peaks (positive curvature spikes).
            if leftD > 0.0005 && rightD > 0.0005 {
                let avg = 0.5 * (leftD + rightD)
                let spike = d - avg
                if spike > 0.0042 {
                    let drop = (spike - 0.0042) * 0.55 * peakRate
                    let leftRoom = max(0, bank[i - 1].capacity - leftD)
                    let rightRoom = max(0, bank[i + 1].capacity - rightD)
                    let toLeft = min(drop * 0.5, leftRoom)
                    let toRight = min(drop * 0.5, rightRoom)
                    deltas[i] -= (toLeft + toRight)
                    deltas[i - 1] += toLeft
                    deltas[i + 1] += toRight
                }
            }
        }
        for i in bank.indices where deltas[i] != 0 {
            bank[i].depth = min(0.074, max(0, bank[i].depth + deltas[i]))
        }
    }

    /// Snow height (radial depth above the disc rim) at a given polar angle.
    func snowDepth(at angle: Double) -> Double {
        depth(at: angle)
    }

    /// Displace snow ahead of a sliding gift box along the disc arc. Conserves
    /// mass by piling displaced snow into a berm ahead of the leading edge and
    /// calving real sliding clumps when overflowing or moving quickly.
    mutating func plowSnow(fromAngle: Double, toAngle: Double, halfWidth: Double, speed: Double) {
        guard fromAngle.isFinite, toAngle.isFinite, halfWidth.isFinite, speed.isFinite else { return }
        let delta = toAngle - fromAngle
        guard abs(delta) > 1e-5 else { return }
        let dir = delta > 0 ? 1 : -1
        let dSign = Double(dir)
        let lo = min(fromAngle, toAngle) - halfWidth * 0.85
        let hi = max(fromAngle, toAngle) + halfWidth * 0.85
        let strength = min(1, 0.55 + 0.45 * min(1, abs(speed) / 0.7))
        var pushedArea = 0.0
        var lipSum = 0.0

        for i in bank.indices where bank[i].capacity > 0 && bank[i].depth > 0.002 {
            let a = bank[i].angle
            guard a >= lo && a <= hi else { continue }
            let distFromCenter = abs(a - toAngle)
            let weight = distFromCenter <= halfWidth ? 1.0 : max(0, 1 - (distFromCenter - halfWidth) / 0.04)
            let floor = min(bank[i].depth, max(bank[i].bonded * 0.45, 0.0018))
            let removed = max(0, bank[i].depth - floor) * strength * weight
            guard removed > 1e-7 else { continue }
            bank[i].depth -= removed
            let mass = removed * Self.pitch
            pushedArea += mass
            lipSum += mass * bank[i].depth * bank[i].lipRatio
        }

        // Also knock loose any seated clumps in the gift's swept path.
        for i in clumps.indices where clumps[i].flight == nil {
            let ca = clumps[i].progress * clumps[i].side
            if ca >= lo - 0.04 && ca <= hi + 0.04 {
                clumps[i].grip = 0
                clumps[i].canCatch = false
                if clumps[i].side == dSign {
                    clumps[i].speed = min(2.4, max(clumps[i].speed, abs(speed) * 0.9 + 0.35))
                } else {
                    // Shoved across the crest onto the other side or launched.
                    let n = ChristmasGround.isFlat ? SIMD2(0, 1) : SIMD2(sin(ca), cos(ca))
                    let t = SIMD2(n.y, -n.x)
                    clumps[i].flight = t * (speed * 0.65) + n * (0.25 + 0.35 * min(1, abs(speed)))
                }
            }
        }

        guard pushedArea > 1e-9 else { return }
        let avgLip = lipSum / pushedArea
        let leadAngle = toAngle + dSign * (halfWidth + 0.018)
        let leadIndex = max(1, min(bank.count - 2, Self.originIndex + Int((leadAngle / Self.pitch).rounded())))
        var remaining = pushedArea

        // Pile displaced snow into a soft berm right ahead of the leading edge.
        // Keep most snow in the berm so pushing snow to the left builds real snowdrifts!
        let bermCap = 0.074
        let throwFraction = ChristmasGround.isFlat
            ? min(0.32, max(0, (abs(speed) - 0.85) * 0.25))
            : min(0.55, max(0, (abs(speed) - 0.65) * 0.35))
        var bermBudget = remaining * (1 - throwFraction)
        remaining -= bermBudget

        for step in 0..<5 where bermBudget > 1e-9 {
            let j = leadIndex + dir * step
            guard bank.indices.contains(j), bank[j].capacity > 0 else { break }
            let localMax = min(bermCap, max(bank[j].capacity * 1.18, 0.060))
            let room = max(0, localMax - bank[j].depth) * Self.pitch
            let share = min(bermBudget * (step == 0 ? 0.55 : step == 1 ? 0.65 : 1.0), room)
            bank[j].depth += share / Self.pitch
            bermBudget -= share
        }
        remaining += bermBudget

        // Excess pushed snow (or snow pushed past leftEdge/rightEdge!) calves off as clumps
        // that roll around the rounded capsule end and fall away.
        let minSpawn = ChristmasGround.isFlat ? (leftEdge - 0.04) : -0.62
        let maxSpawn = ChristmasGround.isFlat ? (rightEdge + 0.04) : 0.62
        while remaining > 0.00022 && clumps.count < Self.maxClumps {
            let chunk = min(remaining, 0.0018 + 0.0014 * random())
            remaining -= chunk
            let spawnAngle = min(maxSpawn, max(minSpawn, leadAngle + dSign * 0.018 * random()))
            let side: Double = spawnAngle == 0 ? dSign : (spawnAngle > 0 ? 1 : -1)
            let stretch = min(1.85, 1.15 + 0.35 * random())
            var c = Clump(side: side, z: 0.25 + 0.7 * random(), id: nextID, area: chunk,
                          progress: abs(spawnAngle),
                          speed: min(2.3, max(0.28, abs(speed) * 0.85 + 0.25 * random())),
                          stretch: stretch, strength: 0.45 + 0.8 * random())
            nextID &+= 1
            c.carriedLip = min(0.02, avgLip)
            seat(&c)
            if abs(speed) > 1.1 {
                let n = ChristmasGround.isFlat ? SIMD2(0, 1) : SIMD2(sin(spawnAngle), cos(spawnAngle))
                let t = SIMD2(n.y, -n.x)
                c.flight = t * (speed * 0.75) + n * (0.28 + 0.35 * random())
            }
            clumps.append(c)
        }
        reseatAllClumps()
    }

    /// Direct cursor click/drag disturbance on the ground snowbank.
    /// Carves a soft trail, pushes snow ahead of the finger, and flicks up real clumps.
    mutating func disturbSnow(fromAngle: Double, toAngle: Double, velocity: SIMD2<Double>,
                              brushHalfWidth: Double = 0.062) {
        guard fromAngle.isFinite, toAngle.isFinite,
              velocity.x.isFinite, velocity.y.isFinite else { return }
        let speed = hypot(velocity.x, velocity.y)
        let delta = toAngle - fromAngle
        let dir: Int
        if abs(delta) > 1e-4 {
            dir = delta > 0 ? 1 : -1
        } else if abs(velocity.x) > 0.05 {
            dir = velocity.x > 0 ? 1 : -1
        } else {
            dir = toAngle >= 0 ? 1 : -1
        }
        let dSign = Double(dir)
        let lo = min(fromAngle, toAngle) - brushHalfWidth
        let hi = max(fromAngle, toAngle) + brushHalfWidth
        let intensity = min(1, 0.24 + 0.50 * min(1, speed / 1.4))

        var displaced = 0.0
        var lipSum = 0.0
        for i in bank.indices where bank[i].capacity > 0 && bank[i].depth > 0.0015 {
            let a = bank[i].angle
            guard a >= lo && a <= hi else { continue }
            let dist = min(abs(a - toAngle), abs(a - fromAngle))
            let falloff = max(0, 1 - dist / max(0.01, brushHalfWidth))
            let smooth = falloff * falloff * (3 - 2 * falloff)
            let floor = min(bank[i].depth, bank[i].bonded * 0.4)
            let take = max(0, bank[i].depth - floor) * intensity * smooth
            guard take > 1e-7 else { continue }
            bank[i].depth -= take
            let mass = take * Self.pitch
            displaced += mass
            lipSum += mass * bank[i].depth * bank[i].lipRatio
        }

        // Shove nearby clumps with the cursor.
        let cursorPos = ChristmasGround.isFlat
            ? SIMD2(toAngle, 1 + depth(at: toAngle))
            : SIMD2(sin(toAngle), cos(toAngle)) * (1 + depth(at: toAngle))
        for i in clumps.indices {
            let d = hypot(clumps[i].x - cursorPos.x, clumps[i].y - cursorPos.y)
            if d < 0.14 {
                clumps[i].grip = 0
                clumps[i].canCatch = false
                if speed > 0.35 {
                    let boost = SIMD2(min(2.2, max(-2.2, velocity.x * 0.65)),
                                      min(1.6, max(-0.6, velocity.y * 0.65 + 0.25)))
                    clumps[i].flight = (clumps[i].flight ?? .zero) * 0.35 + boost
                } else {
                    clumps[i].speed = min(2.2, clumps[i].speed + 0.45)
                }
            }
        }

        guard displaced > 1e-9 else { return }
        let avgLip = lipSum / displaced
        let flickRatio = min(0.70, max(0.12, (speed - 0.25) * 0.38 + max(0, velocity.y) * 0.30))
        var bermArea = displaced * (1 - flickRatio)
        var sprayArea = displaced - bermArea

        // Push a gentle rim ahead of the drag (or on both sides on a straight tap).
        let isTap = abs(delta) < 0.005 && speed < 0.25
        let targets: [Int]
        if isTap {
            let centerIdx = Self.originIndex + Int((toAngle / Self.pitch).rounded())
            targets = [centerIdx - 2, centerIdx + 2, centerIdx - 3, centerIdx + 3]
        } else {
            let leadIdx = Self.originIndex + Int(((toAngle + dSign * (brushHalfWidth * 0.85)) / Self.pitch).rounded())
            targets = [leadIdx, leadIdx + dir, leadIdx + dir * 2]
        }
        for j in targets where bermArea > 1e-9 && bank.indices.contains(j) && bank[j].capacity > 0 {
            let localMax = min(0.072, max(bank[j].capacity * 1.12, 0.056))
            let room = max(0, localMax - bank[j].depth) * Self.pitch
            let add = min(bermArea * 0.55, room)
            bank[j].depth += add / Self.pitch
            bermArea -= add
        }
        sprayArea += bermArea

        // Spawn real snow chunks with the cursor's velocity.
        let minSpray = ChristmasGround.isFlat ? (leftEdge - 0.04) : -0.60
        let maxSpray = ChristmasGround.isFlat ? (rightEdge + 0.04) : 0.60
        while sprayArea > 0.00022 && clumps.count < Self.maxClumps {
            let chunk = min(sprayArea, 0.0012 + 0.0013 * random())
            sprayArea -= chunk
            let a = min(maxSpray, max(minSpray, toAngle + (random() - 0.5) * 0.05))
            let side: Double = a == 0 ? dSign : (a > 0 ? 1 : -1)
            var c = Clump(side: side, z: 0.15 + 0.8 * random(), id: nextID, area: chunk,
                          progress: abs(a), speed: min(2.2, 0.3 + speed * 0.55 + 0.3 * random()),
                          stretch: 1.1 + 0.35 * random(), strength: 0.4 + 0.7 * random())
            nextID &+= 1
            c.carriedLip = min(0.015, avgLip)
            seat(&c)
            if speed > 0.45 || velocity.y > 0.18 {
                let jitter = SIMD2((random() - 0.5) * 0.45, 0.22 + 0.45 * random())
                c.flight = SIMD2(min(2.4, max(-2.4, velocity.x * 0.60 + jitter.x)),
                                 min(1.8, max(-0.5, velocity.y * 0.55 + jitter.y)))
            }
            clumps.append(c)
        }
        reseatAllClumps()
    }

    /// Spawn a snow clump shed from a moving gift lid or external disturbance.
    mutating func spawnExternalClump(at position: SIMD2<Double>, velocity: SIMD2<Double>, area: Double) {
        guard position.x.isFinite, position.y.isFinite, area.isFinite, area > 1e-6,
              clumps.count < Self.maxClumps else { return }
        let angle = ChristmasGround.isFlat ? position.x : atan2(position.x, position.y)
        let side: Double = angle >= 0 ? 1 : -1
        var c = Clump(side: side, z: 0.35 + 0.55 * random(), id: nextID,
                      area: min(0.0038, area), progress: abs(angle),
                      speed: min(2.0, hypot(velocity.x, velocity.y)),
                      stretch: 1.15, strength: 0.5 + 0.6 * random())
        nextID &+= 1
        c.x = position.x
        c.y = position.y
        c.flight = SIMD2(min(2.5, max(-2.5, velocity.x)), min(2.0, max(-2.0, velocity.y)))
        clumps.append(c)
    }

    private mutating func reseatAllClumps() {
        for i in clumps.indices where clumps[i].flight == nil {
            var c = clumps[i]
            seat(&c)
            clumps[i] = c
        }
    }

    private func depth(at angle: Double) -> Double {
        let x = angle / Self.pitch + Double(Self.originIndex)
        let i = Int(floor(x))
        guard i >= 0, i + 1 < bank.count else { return 0 }
        return bank[i].depth + (bank[i + 1].depth - bank[i].depth) * (x - Double(i))
    }

    /// Re-absorb a slowed/landed snow clump into the flat snowbank so swept snow piles up.
    private mutating func depositClump(at x: Double, area: Double) -> Double {
        guard x >= leftEdge, x <= rightEdge, area > 1e-9 else { return 0 }
        let center = Self.originIndex + Int((x / Self.pitch).rounded())
        var accepted = 0.0
        for j in [center, center - 1, center + 1, center - 2, center + 2] {
            guard bank.indices.contains(j), bank[j].capacity > 0 else { continue }
            let localMax = min(0.074, max(bank[j].capacity * 1.15, 0.058))
            let room = max(0, localMax - bank[j].depth) * Self.pitch
            let take = min(area - accepted, room)
            bank[j].depth += take / Self.pitch
            accepted += take
            if accepted >= area - 1e-12 { break }
        }
        return accepted
    }

    /// Intersect a vertical fall with the live polar profile, not a bare disc
    /// approximation. Use the first cell hit from the apex even at a steep lip.
    func surfaceHeight(atX x: Double) -> Double {
        guard x.isFinite else { return -.infinity }
        if ChristmasGround.isFlat {
            guard x >= leftEdge - cornerRadius && x <= rightEdge + cornerRadius else { return -.infinity }
            return 1 + depth(at: x)
        }
        guard abs(x) <= 1 else { return -.infinity }
        let u = abs(x)
        let bare = sqrt(1 - u * u)
        guard u < sin(Self.extent) else { return bare }
        let side = x < 0 ? -1 : 1
        var low = asin(u / 1.075)
        var index = Int(low / Self.pitch) + 1
        while index <= Self.support + 1 {
            let cell = bank[Self.originIndex + side * index]
            var high = abs(cell.angle)
            if sin(high) * (1 + cell.depth) >= u {
                for _ in 0..<18 {
                    let angle = (low + high) * 0.5
                    if sin(angle) * (1 + depth(at: Double(side) * angle)) < u {
                        low = angle
                    } else {
                        high = angle
                    }
                }
                return cos(high) * (1 + depth(at: Double(side) * high))
            }
            low = high
            index += 1
        }
        return bare
    }

    /// Branch area is conserved, even at saturation. A packet landing beyond
    /// the bank or on a full cell slides from its own contact point. If all
    /// packet slots are occupied, the caller retains the unaccepted remainder.
    @discardableResult
    mutating func depositFallingTreeSnow(x: Double, mass: Double) -> Double {
        guard mass.isFinite, mass > 0 else { return 0 }
        let y = surfaceHeight(atX: x)
        guard y.isFinite else { return 0 }
        let angle = ChristmasGround.isFlat ? x : atan2(x, y)
        let accepted = settle(at: angle, area: mass)
        // Several branches can hit in one display tick. Reseat any packet
        // already crossing this patch before exposing the updated frame.
        if accepted > 0 {
            for i in clumps.indices where clumps[i].flight == nil {
                var c = clumps[i]
                if abs(c.side * c.progress - angle) <= 3 * Self.pitch {
                    seat(&c)
                    clumps[i] = c
                }
            }
        }
        let rest = mass - accepted
        guard rest > 1e-12, clumps.count < Self.maxClumps else { return accepted }
        let amount = min(rest, 0.0052)
        slide(side: x < 0 ? -1 : 1, angle: abs(angle), area: amount, stretch: 1.5)
        return accepted + amount
    }

    /// Quasi-static drift on a narrow arc. Powder first catches against the
    /// sheltered shoulders; with that foothold the centre can retain a higher
    /// crest. Late spill fills the flanks to the same radial carrying depth.
    /// These are storage limits, not timed animation states. Every transfer
    /// below is paid for by the area of one specific atmospheric impact.
    private mutating func landPowder(at angle: Double, area: Double) {
        // A loaded ledge can spread a shallow toe toward the bare rim.
        // Independent patches join only when powder actually covers the gap.
        let side = angle < 0 ? -1 : 1
        if energy < 0.05 {
            var edge = Self.support
            while edge > 0 && bank[Self.originIndex + side * edge].depth == 0 { edge -= 1 }
            let j = Self.originIndex + side * edge
            if edge < Self.support && bank[j].depth >= 0.054 {
                bank[j].depth -= 0.008
                bank[j + side].depth += 0.008
            }
        }
        var remaining = area
        for layer in 0..<3 {
            var room = 0.0
            for cell in bank where cell.capacity > 0 {
                room += driftRoom(cell, layer: layer, angle: angle)
            }
            guard room > 1e-12 else { continue }
            let share = min(1, remaining / (room * Self.pitch))
            for j in bank.indices where bank[j].capacity > 0 {
                let amount = share * driftRoom(bank[j], layer: layer, angle: angle)
                bank[j].depth += amount
                remaining -= amount * Self.pitch
            }
            if remaining < 1e-12 { return }
        }
        if abs(angle) > Self.shoulder && random() < 0.030 * snowfallMassScale {
            calve(side: Double(side))
        }
    }

    private func driftRoom(_ cell: Bank, layer: Int, angle: Double) -> Double {
        let target = layer == 0 ? cell.firstCoat : layer == 1 ? cell.crest : cell.capacity
        let offset = cell.angle - angle
        if cell.depth == 0 && abs(offset) > Self.pitch { return 0 }
        return max(0, target - cell.depth) / (1 + 9 * offset * offset)
    }

    /// Cohesive branch deposits stay at the impact point. Only the loose
    /// flakes above are redistributed by drift or scaled for packed density.
    private mutating func settle(at angle: Double, area: Double) -> Double {
        guard abs(angle) < Self.extent else { return 0 }
        let offset = Int((angle / Self.pitch).rounded())
        let direction = offset < 0 ? -1 : 1
        let index = Self.originIndex + offset
        guard abs(offset) <= Self.support,
              bank[index].depth > 0 || bank[index - direction].depth > 0 else { return 0 }
        var accepted = 0.0
        for j in [index, index - direction, index + direction] {
            if bank[j].depth == 0 && area - accepted < 0.00024 { continue }
            let room = max(0, bank[j].capacity - bank[j].depth) * Self.pitch
            let amount = min(area - accepted, room)
            bank[j].depth += amount / Self.pitch
            accepted += amount
            if accepted >= area { break }
        }
        return accepted
    }

    private func edgeFade(x: Double, y: Double) -> Double {
        if ChristmasGround.isFlat {
            let leftMargin = x - (leftEdge - cornerRadius - 0.22)
            let rightMargin = (rightEdge + cornerRadius + 0.22) - x
            let bottomMargin = y - (1.0 - cornerRadius * 1.85)
            let margin = min(leftMargin, rightMargin, 1.87 - y, bottomMargin)
            return min(1, max(0, margin / 0.15))
        }
        let margin = min(1.30 - abs(x), 1.87 - y, y + 1.22)
        return min(1, max(0, margin / 0.15))
    }

    /// SplitMix64 gives stable variations across launches, including a zero seed.
    private mutating func random() -> Double {
        seed &+= 0x9E3779B97F4A7C15
        var value = seed
        value = (value ^ (value >> 30)) &* 0xBF58476D1CE4E5B9
        value = (value ^ (value >> 27)) &* 0x94D049BB133111EB
        value ^= value >> 31
        return Double(value >> 11) * 0x1p-53
    }
}

//
//  ChristmasSceneRenderer.swift
//  kmgccc_player
//
//  A small gouache study. Distances use the disc radius; +y is up.
//  Tree strokes are baked paths. Moving paint and particles are batched by ink.
//
import Foundation
import SwiftUI

public nonisolated struct ChristmasSceneRenderer {
    private typealias Point = SIMD2<Double>

    public static func draw(
        in context: inout GraphicsContext, center: CGPoint, radius: CGFloat,
        snow: ChristmasSnowFrame, showsTree: Bool, night: Double, daySeed: Int,
        time: Double, podProgress: Double = 0, edrHeadroom: Double = 1,
        treeMotion: ChristmasTreeSnowFrame? = nil, giftSnow: ChristmasGiftSnowFrame? = nil,
        ornaments: [ChristmasOrnamentPose] = [], settled: [ChristmasSettledFlake] = []
    ) {
        guard radius.isFinite, radius > 0, !snow.cap.isEmpty else { return }
        var canvas = context
        canvas.translateBy(x: center.x, y: center.y)
        canvas.scaleBy(x: radius, y: -radius)
        let dusk = min(1, max(0, night))
        let painter = Self(
            palette: dusk == 0 ? daytime : dusk == 1 ? nighttime : makePalette(dusk),
            dusk: dusk, pod: min(1, max(0, podProgress)), pixel: 1 / Double(radius),
            edrHeadroom: edrHeadroom.isFinite ? min(2.2, max(1, edrHeadroom)) : 1
        )
        let motion: ChristmasTreeSnowFrame? = showsTree ? (treeMotion ?? {
            let placement = ChristmasTreePlacement(snow: snow, time: time)
            return .rest(base: placement.base, lean: placement.lean)
        }()) : nil
        let salt = Self.mix(UInt64(daySeed.magnitude))
        let lighting: TreeLighting? = motion.map { TreeLighting(salt: salt, time: time, motion: $0) }
        let flakeLights: [(pos: Point, tint: RGB, reach: Double, strength: Double)] = {
            guard dusk > 0.03, let lighting, let motion else { return [] }
            let c = cos(motion.lean), s = sin(motion.lean)
            func toDisc(_ q: V3) -> Point {
                motion.base + Point(c * q.x + s * q.y, -s * q.x + c * q.y) * Self.treeScale
            }
            var list: [(Point, RGB, Double, Double)] = []
            list.reserveCapacity(lighting.bulbs.count + 1)
            // Glowing star illuminates passing snowflakes in a generous warm golden aura.
            list.append((toDisc(lighting.star.position), RGB(1.0, 0.95, 0.74), 0.50, 1.08))
            // Currently lit fairy lamps only kiss flakes passing right next to them.
            for bulb in lighting.bulbs where bulb.pulse > 0.02 {
                let t = bulb.tint
                list.append((toDisc(bulb.position), RGB(t.x, t.y, t.z), 0.115, 0.78 * bulb.pulse))
            }
            return list
        }()

        painter.air(snow.particles, in: canvas, front: false, leftEdge: snow.leftEdge, rightEdge: snow.rightEdge, cornerRadius: snow.cornerRadius, lights: flakeLights)
        if showsTree, let motion, let lighting {
            let parcels = giftSnow ?? ChristmasGiftSnowSimulation(daySeed: UInt64(daySeed.magnitude)).frame
            let activeOrnaments = ornaments.isEmpty
                ? ChristmasOrnamentSimulation(daySeed: UInt64(daySeed.magnitude)).poses
                : ornaments
            painter.vignette(snow.cap, in: canvas, lighting: lighting, motion: motion,
                             parcels: parcels, ornaments: activeOrnaments, settled: settled,
                             lights: flakeLights, time: time)
        } else {
            let bankRims = painter.rims(snow.cap)
            painter.bank(bankRims, in: canvas)
            painter.paintSettled(settled, in: canvas, lights: flakeLights, filter: {
                if case .rim = $0.surface { return true }
                return false
            })
        }
        painter.air(snow.particles, in: canvas, front: true, leftEdge: snow.leftEdge, rightEdge: snow.rightEdge, cornerRadius: snow.cornerRadius, lights: flakeLights)
    }

    private enum Ink: Int, CaseIterable {
        case paper, powder, shade, fir, moss, sage, bark, red, linen, flame, teal, air, wood, fold, foil

        var tones: (UInt32, UInt32) {
            switch self {
            case .paper:  (0xFAF9F3, 0x687588)
            case .powder: (0xE7EDF1, 0x546479)
            case .shade:  (0xAEC0D3, 0x3D4F67)
            case .fir:    (0x254E39, 0x1D352E)
            case .moss:   (0x40764D, 0x2B4A3E)
            case .sage:   (0x769C64, 0x52745E)
            case .bark:   (0x785246, 0x483B3D)
            case .wood:   (0x3C2D2B, 0x191821)
            case .red:    (0xE43331, 0x854B4C)
            case .fold:   (0x921630, 0x483B3D)
            case .foil:   (0xFFCC38, 0xFFD284)
            case .linen:  (0xE3C28F, 0x9C805E)
            case .flame:  (0xF7D492, 0xFFD284)
            case .teal:   (0x508E83, 0x407973)
            case .air:    (0xFBFAF6, 0xBBCFE4)
            }
        }
    }

    private let palette: [Color]
    private let dusk: Double
    private let pod: Double
    private let pixel: Double
    private let edrHeadroom: Double
    private static let parcelOffset = Ink.allCases.count
    private static let daytime = makePalette(0)
    private static let nighttime = makePalette(1)

    private static func makePalette(_ amount: Double) -> [Color] {
        let pigments = Ink.allCases.map(\.tones) + ChristmasGiftWrapping.Pigment.allCases.map(\.tones)
        return pigments.map { light, dark in
            func component(_ shift: UInt32) -> Double {
                let a = Double((light >> shift) & 255), b = Double((dark >> shift) & 255)
                return (a + (b - a) * amount) / 255
            }
            return Color(.sRGB, red: component(16), green: component(8), blue: component(0))
        }
    }

    private func paint(_ canvas: GraphicsContext, _ path: Path, _ ink: Ink, alpha: Double = 1) {
        guard !path.isEmpty, alpha > 0.01 else { return }
        let color = palette[ink.rawValue]
        canvas.fill(path, with: .color(alpha < 1 ? color.opacity(alpha) : color))
    }

    private static func xy(_ p: Point) -> CGPoint { CGPoint(x: p.x, y: p.y) }

    private static func addOval(
        _ path: inout Path, _ center: Point, _ rx: Double, _ ry: Double
    ) {
        guard rx > 0, ry > 0 else { return }
        path.addEllipse(in: CGRect(x: center.x - rx, y: center.y - ry,
                                   width: 2 * rx, height: 2 * ry))
    }

    private static func oval(_ center: Point, _ rx: Double, _ ry: Double) -> Path {
        var path = Path()
        addOval(&path, center, rx, ry)
        return path
    }

    // The same point sources feed all receiving surfaces. Work in tree space
    // (+z towards the viewer); the world rotates back under the leaning tree.
    private typealias V3 = SIMD3<Double>
    private struct TreeLighting {
        struct Shell {
            let center, axes: V3
            var heading = Point(1, 0)

            func moved(by pose: ChristmasTreeTierPose) -> Shell {
                let p = pose.point(Point(center.x, center.y))
                return Shell(center: V3(p.x, p.y, center.z),
                             axes: V3(axes.x * pose.spread, axes.y, axes.z),
                             heading: Point(cos(pose.rotation), sin(pose.rotation)))
            }

            func turned(_ v: V3) -> V3 {
                V3(heading.x * v.x - heading.y * v.y, heading.y * v.x + heading.x * v.y, v.z)
            }

            func unit(_ v: V3) -> V3 {
                V3(heading.x * v.x + heading.y * v.y, heading.x * v.y - heading.y * v.x, v.z) / axes
            }

            /// Segment vs. ellipsoid in unit-sphere space. The outer needles
            /// transmit a little light; the woody interior blocks it entirely.
            func transmission(_ p: V3, _ delta: V3) -> Double {
                let a = unit(p - center), d = unit(delta)
                let t = min(1, max(0, -dot(a, d) / max(1e-9, dot(d, d))))
                let closest = a + t * d
                return min(1, max(0, (dot(closest, closest) - 0.61) / 0.39))
            }
        }

        // Four overlapping sprays of needles and the trunk. Their projection
        // only sets depth/normal and visibility, never the visible silhouette.
        static let shells = [
            Shell(center: V3(0.004, 0.194, 0), axes: V3(0.280, 0.075, 0.111)),
            Shell(center: V3(-0.017, 0.323, 0), axes: V3(0.215, 0.071, 0.093)),
            Shell(center: V3(0.005, 0.448, 0), axes: V3(0.151, 0.075, 0.071)),
            Shell(center: V3(-0.014, 0.577, 0), axes: V3(0.089, 0.095, 0.051)),
            Shell(center: V3(0, 0.093, 0), axes: V3(0.037, 0.155, 0.037))
        ]

        struct Source {
            let position: V3
            let reach, pulse: Double
            let tone: Ink

            var tint: V3 {
                switch tone {
                case .red: V3(1.0, 0.34, 0.24)
                case .teal: V3(0.32, 0.96, 0.88)
                default: V3(1.0, 0.80, 0.44)
                }
            }
        }
        let bulbs: [Source]
        let star: Source
        let base: Point
        let c, s: Double

        let occluders: [Shell]

        init(salt: UInt64, time: Double, motion: ChristmasTreeSnowFrame) {
            base = motion.base
            c = cos(motion.lean)
            s = sin(motion.lean)
            // Keep the sampled surfaces and their shadows in the same pose as
            // the brush strokes. The last shell is the fixed trunk.
            var moving = Self.shells
            for i in motion.tiers.indices { moving[i] = moving[i].moved(by: motion.tiers[i]) }
            occluders = moving

            // Real 2-channel interleaved fairy-light controller (Circuit A & Circuit B):
            // Bulbs are wired sequentially along the spiral garland (row 0 L->R,
            // row 1 R->L, row 2 L->R) so every adjacent bulb strictly alternates
            // A, B, A, B, A, B... and switches crisply as a unified circuit.
            //
            // Program loop (19.2 s, calm 1.2 s beat, hard-switched — no smooth fades):
            //   0.0 –  3.6 s : Both A & B steady ON (calm full glow)
            //   3.6 – 10.8 s : Classic alternating A ON / B OFF <-> A OFF / B ON (3 slow pairs)
            //  10.8 – 15.6 s : Combined accent (A+B -> A -> A+B -> B)
            //  15.6 – 19.2 s : Livelier alternating twinkle (A -> B -> A -> B, 0.9 s each)
            let cyclePeriod = 19.2
            let t = max(0, time)
            let cycleIndex = Int(floor(t / cyclePeriod))
            let localT = t - Double(cycleIndex) * cyclePeriod
            let onA: Bool
            let onB: Bool
            if localT < 3.6 {
                onA = true; onB = true
            } else if localT < 10.8 {
                let step = Int(floor((localT - 3.6) / 1.2))
                onA = step.isMultiple(of: 2)
                onB = !onA
            } else if localT < 15.6 {
                let step = Int(floor((localT - 10.8) / 1.2))
                switch step {
                case 0, 2: onA = true; onB = true
                case 1:    onA = true; onB = false
                default:   onA = false; onB = true
                }
            } else {
                let step = Int(floor((localT - 15.6) / 0.9))
                onA = step.isMultiple(of: 2)
                onB = !onA
            }

            // Dual-color stepping happens cleanly when a channel is OFF between
            // cycles (never flashing color mid-beam), keeping Circuit A & Circuit B
            // harmoniously distinct.
            let paletteA: [Ink] = [.flame, .red, .teal]
            let paletteB: [Ink] = [.teal, .flame, .red]
            let seedShift = Int((salt >> 5) % 3)
            let channelAShift = (seedShift + cycleIndex) % 3
            let channelBShift = (seedShift + cycleIndex) % 3

            var sources: [Source] = []
            sources.reserveCapacity(13)
            for i in 0..<13 {
                let row = i / 5, shell = Self.shells[row]
                let n = mix(salt &+ UInt64(i) &* 17)
                let step = Double(i % 5) / Double(row == 2 ? 2 : 4)
                let x = (2 * step - 1) * (0.186 - Double(row) * 0.052) + (Double(n & 15) - 7.5) * 0.002
                let y = 0.188 + Double(row) * 0.129 + 0.19 * abs(x)
                    + (Double((n >> 8) & 15) - 7.5) * 0.0023 - (i == 1 || i == 4 ? 0.032 : 0)
                let u = (x - shell.center.x) / shell.axes.x, v = (y - shell.center.y) / shell.axes.y
                let z = shell.axes.z * sqrt(max(0, 1 - u * u - v * v)) + 0.042

                // Wire order along the spiral: row 0 L->R (0..4), row 1 R->L (9..5 -> 5..9), row 2 L->R (10..12).
                let wireIndex: Int = switch row {
                case 0: i
                case 1: 5 + (9 - i)
                default: i
                }
                let isChannelA = wireIndex.isMultiple(of: 2)
                let isLit = isChannelA ? onA : onB
                let pulse = isLit ? 1.0 : 0.0

                // Fairy bulbs have a tight, intimate local light radius so they only
                // illuminate needles, snow, and ornaments right beside each bulb.
                let isGroundLamp = (i == 1 || i == 4)
                let reach: Double = isGroundLamp ? 0.155 : 0.118

                let tone: Ink
                if isGroundLamp {
                    tone = .flame
                } else if isChannelA {
                    // Alternating hues along Circuit A (e.g. gold / red / teal stepping per cycle).
                    tone = paletteA[(wireIndex / 2 + channelAShift) % 3]
                } else {
                    tone = paletteB[(wireIndex / 2 + channelBShift) % 3]
                }

                let at = motion.tiers[row].point(Point(x, y))
                sources.append(Source(position: V3(at.x, at.y, z), reach: reach, pulse: pulse, tone: tone))
            }
            bulbs = sources
            let tip = ChristmasTreeStar.center(in: motion.tiers[3])
            // The star is the brightest source in the scene — placed slightly proud
            // with generous downward reach so warm golden starlight cascades over
            // the upper tiers and top snow tufts.
            star = Source(position: V3(tip.x, tip.y, 0.118), reach: 0.48,
                          pulse: 1.48 * (0.92 + 0.08 * sin(time * 0.85)), tone: .flame)
        }

        static func dot(_ a: V3, _ b: V3) -> Double { a.x * b.x + a.y * b.y + a.z * b.z }

        /// Softened inverse-square response with a smooth finite cutoff.
        /// Backfaces, umbra, and bulbs currently blinked OFF emit zero light.
        static func irradiance(_ source: Source, at p: V3, normal: V3,
                               blockers: [Shell] = shells) -> Double {
            guard source.pulse > 0.001 else { return 0 }
            let d = source.position - p
            let distance2 = dot(d, d), ratio = distance2 / (source.reach * source.reach)
            let cosine = dot(normal, d)
            guard ratio < 1, cosine > 0 else { return 0 }
            var gain = cosine / sqrt(max(1e-12, distance2 * dot(normal, normal)))
            gain *= (1 - ratio) * (1 - ratio) / (1 + 8 * ratio)
            for shell in blockers {
                gain *= shell.transmission(p, d)
                if gain < 0.001 { return 0 }
            }
            return gain * (1.08 * source.pulse)
        }

        /// Downward starlight cascade onto the upper canopy (uses softer vertical
        /// wrap and gentle falloff so the bright star convincingly lights the top half).
        func starCanopyIrradiance(at p: V3, normal: V3) -> Double {
            guard star.pulse > 0.001 else { return 0 }
            let d = star.position - p
            let dist2 = Self.dot(d, d)
            let ratio = dist2 / (star.reach * star.reach)
            guard ratio < 1 else { return 0 }
            let cosTheta = Self.dot(normal, d) / sqrt(max(1e-12, dist2 * Self.dot(normal, normal)))
            let wrap = max(0, (cosTheta + 0.32) / 1.32)
            guard wrap > 0 else { return 0 }
            let falloff = (1 - ratio) * (1 - ratio) / (1 + 4.2 * ratio)
            return wrap * falloff * 0.92 * star.pulse
        }

        func sample(_ p: V3, _ normal: V3) -> (value: Double, tint: V3) {
            var value = starCanopyIrradiance(at: p, normal: normal)
            var tint = V3(1.0, 0.90, 0.56) * value
            for bulb in bulbs {
                let amount = Self.irradiance(bulb, at: p, normal: normal, blockers: occluders)
                if amount > 0 {
                    tint += bulb.tint * amount
                    value += amount
                }
            }
            // Keep colour continuous when two pulsing lights trade dominance.
            return (min(1, 1.28 * value), tint / max(1e-8, value))
        }

        /// Sample soft local glow on the snowbank right underneath the lowest bulbs.
        func snowbankSample(at p: V3) -> (value: Double, tint: V3) {
            var value = 0.0
            var tint = V3.zero
            for (i, bulb) in bulbs.enumerated() where i < 5 && bulb.pulse > 0.001 {
                let d = bulb.position - p
                let dist2 = Self.dot(d, d)
                let reach = (i == 1 || i == 4) ? 0.29 : 0.21
                let ratio = dist2 / (reach * reach)
                guard ratio < 1 else { continue }
                let win = (1 - ratio) * (1 - ratio)
                let gain = win / (1 + 14.0 * ratio) * bulb.pulse * 0.95
                if gain > 0.006 {
                    tint += bulb.tint * gain
                    value += gain
                }
            }
            return (min(1, value), value > 1e-8 ? tint / value : V3(1, 0.80, 0.44))
        }

        func local(_ p: Point, z: Double) -> V3 { V3(c * p.x - s * p.y, s * p.x + c * p.y, z) }

        func nearSurface(_ local: Point) -> V3 {
            var z = 0.0
            for shell in occluders.dropLast() {
                let d = shell.unit(V3(local.x, local.y, 0) - shell.center)
                z = max(z, shell.axes.z * sqrt(max(0, 1 - d.x * d.x - d.y * d.y)))
            }
            return V3(local.x, local.y, z + 0.018)
        }

        /// Soft wrap-around scattering sample for translucent snow puffs and
        /// 3D hanging ornaments/gifts on the front of the tree:
        /// - The bright Star casts generous warm golden light down onto upper snow & ornaments.
        /// - Tiny fairy bulbs only illuminate snow & ornaments right beside them (tight radius!).
        func scatterSample(at local: Point, bulbReachScale: Double = 1.0) -> (value: Double, tint: V3, dir: Point) {
            let p = nearSurface(local)
            var value = 0.0
            var tint = V3.zero
            var dirSum = Point.zero

            // 1. Bright Star: generous downward light onto upper tiers & snow tufts.
            if star.pulse > 0.001 {
                let d = star.position - p
                let dist2 = Self.dot(d, d)
                let reach = star.reach * 1.05
                let ratio = dist2 / (reach * reach)
                if ratio < 1 {
                    let win = (1 - ratio) * (1 - ratio)
                    let gain = win / (1 + 3.2 * ratio) * star.pulse * 1.08
                    if gain > 0.008 {
                        tint += V3(1.0, 0.92, 0.60) * gain
                        let planar = Point(d.x, d.y)
                        let len = max(1e-5, hypot(planar.x, planar.y))
                        dirSum += (planar / len) * gain
                        value += gain
                    }
                }
            }

            // 2. Small fairy bulbs: tight, crisp local pool right next to each lit bulb.
            for bulb in bulbs where bulb.pulse > 0.001 {
                let d = bulb.position - p
                let dist2 = Self.dot(d, d)
                let reach = min(0.112, bulb.reach) * bulbReachScale
                let ratio = dist2 / (reach * reach)
                guard ratio < 1 else { continue }
                let win = (1 - ratio) * (1 - ratio)
                let gain = win / (1 + 24.0 * ratio) * bulb.pulse * 1.35
                if gain > 0.008 {
                    tint += bulb.tint * gain
                    let planar = Point(d.x, d.y)
                    let len = max(1e-5, hypot(planar.x, planar.y))
                    dirSum += (planar / len) * gain
                    value += gain
                }
            }
            let normDir: Point = value > 1e-6 ? dirSum / value : Point(0, 1)
            return (min(1, value), value > 1e-8 ? tint / value : V3(1, 0.80, 0.44), normDir)
        }

        func ornament(at local: Point) -> (value: Double, tint: V3, dir: Point) {
            scatterSample(at: local, bulbReachScale: 1.06)
        }

        func gift(at anchor: Point, size: Double, angle: Double)
            -> (top: Double, left: Double, right: Double, front: Double, tint: V3) {
            let right = Point(cos(angle), sin(angle)), up = Point(-right.y, right.x)
            let center = (anchor - base) / ChristmasSceneRenderer.treeScale + up * (0.34 * size / ChristmasSceneRenderer.treeScale)
            let pTree = local(center, z: 0.036)
            var value = 0.0
            var tint = V3.zero
            var dirX = 0.0
            // Floor gifts sit slightly away from the tree, so only the closest lower
            // lit bulbs cast a gentle, believable edge highlight onto them.
            for (i, bulb) in bulbs.enumerated() where i < 5 && bulb.pulse > 0.001 {
                let d = bulb.position - pTree
                let dist2 = Self.dot(d, d)
                let reach = (i == 0 || i == 4) ? 0.34 : 0.28
                let ratio = dist2 / (reach * reach)
                guard ratio < 1 else { continue }
                let win = (1 - ratio) * (1 - ratio)
                let gain = win / (1 + 12.0 * ratio) * bulb.pulse * 1.05
                if gain > 0.008 {
                    tint += bulb.tint * gain
                    dirX += (d.x >= 0 ? 1 : -1) * gain
                    value += gain
                }
            }
            let total = min(1, value)
            let avgTint = value > 1e-8 ? tint / value : V3(1, 0.80, 0.44)
            let sideBias = value > 1e-6 ? dirX / value : 0
            let leftAmt = min(1, total * (0.50 + 0.50 * max(0, -sideBias)))
            let rightAmt = min(1, total * (0.50 + 0.50 * max(0, sideBias)))
            return (min(1, total * 1.05), leftAmt, rightAmt, min(1, total * 0.82), avgTint)
        }
    }

    static func lightingChecks() -> Bool {
        let source = TreeLighting.Source(position: V3(-0.12, 0.06, 0), reach: 0.5, pulse: 1, tone: .flame)
        let clear = V3(0.12, 0.06, 0.13), hidden = V3(0.12, 0.06, 0)
        let n = V3(-1, 0, 0)
        let facing = TreeLighting.irradiance(source, at: clear, normal: n)
        let back = TreeLighting.irradiance(source, at: clear, normal: -n)
        let shadow = TreeLighting.irradiance(source, at: hidden, normal: n)
        let upper = TreeLighting.Source(position: V3(0, 0.27, -0.14), reach: 0.5, pulse: 1, tone: .flame)
        let canopy = TreeLighting.irradiance(upper, at: V3(0, 0.083, 0.043), normal: V3(0, 1, 0))
        return facing > 0.08 && back == 0 && shadow == 0 && canopy == 0
    }

    private func reflectedLight(_ canvas: GraphicsContext, _ path: Path,
                                _ result: (value: Double, tint: V3)) {
        let v = min(1, max(0, result.value))
        let falloff = pow(v, 1.35)
        let alpha = falloff * 0.56 * dusk
        guard alpha > 0.018 else { return }
        // Subtle warm-amber/ember shift as light falls off away from the bulb.
        let shift = 1 - v
        let rgb = result.tint
        let pigment = Color(.sRGB,
                            red: rgb.x * (1 - 0.10 * shift),
                            green: rgb.y * (1 - 0.34 * shift),
                            blue: rgb.z * (1 - 0.62 * shift))
        canvas.fill(path, with: .color(pigment.opacity(alpha)))
    }

    /// Pre-baked hand-painted dry-brush gouache starlight strokes matching each
    /// upper tier's outward bough growth (replaces smooth digital airbrush blobs
    /// and eliminates hard tier seams while keeping brightness refined & painterly).
    private static let starTierSprites: [(image: CGImage, rect: CGRect)?] = buildStarTierSprites()

    private static func buildStarTierSprites() -> [(image: CGImage, rect: CGRect)?] {
        // Tier 0 gets no starlight; Tiers 1, 2, 3 get organic, asymmetric
        // dry-brush catch-strokes on uneven exposed bough tips & upper ridges
        // (zero symmetric ladder rows — natural pockets of shadow remain between dabs).
        let goldHot = RGB(1.00, 0.95, 0.72)
        let goldWarm = RGB(1.00, 0.80, 0.40)
        let emberSoft = RGB(0.94, 0.56, 0.26)

        return ChristmasTreeBough.tiers.enumerated().map { i, bough in
            guard i >= 1 else { return nil }
            let pad = 0.05
            let minX = bough.x - bough.w * 1.08 - pad
            let maxX = bough.x + bough.w * 1.08 + pad
            let minY = bough.y - pad
            let maxY = bough.y + bough.h * 1.10 + pad
            var c = GouacheCanvas(minX: minX, minY: minY, maxX: maxX, maxY: maxY, ppu: 240, grainSeed: 571 + i * 37)
            let p = bough.point

            if i == 3 {
                // Irregular sunlit-style golden dabs following actual asymmetric Tier 3 twigs.
                let twigs = 5
                for side in [-1.0, 1.0] {
                    for j in 0..<twigs {
                        let k = 581 + j * 43 + (side < 0 ? 11 : 73)
                        // Skip an occasional recessed twig so natural dark pine pockets stay visible.
                        if j == 1 && side > 0 { continue }
                        let (end, level, _, tipRise) = bough.twig(side: side, index: j)
                        let heightFrac = min(1, max(0, (level + 0.05) / 0.85))
                        let jitterStart = 0.08 + 0.30 * random(k + 1)
                        let jitterEnd = min(0.94, end * (0.64 + 0.34 * random(k + 2)))
                        let v0 = min(0.88, level + tipRise * 0.45 + (random(k + 3) - 0.35) * 0.08)
                        let v1 = min(0.84, level + tipRise * 0.20 + (random(k + 4) - 0.50) * 0.09)
                        let col = heightFrac > 0.52 ? goldHot : (random(k + 5) > 0.35 ? goldWarm : emberSoft)
                        let op = (0.28 + 0.40 * heightFrac) * (0.72 + 0.35 * random(k + 6))
                        c.strokeShortDabs(
                            from: p(side * jitterStart, v0),
                            to: p(side * jitterEnd, v1),
                            bow: -side * (0.04 + 0.05 * random(k + 7)),
                            dabLength: 0.022 + 0.014 * random(k + 8),
                            width: 0.013 + 0.009 * random(k + 9),
                            pigment: col, opacity: op, dryness: 0.58 + 0.14 * random(k + 10), seed: k
                        )
                    }
                }
                // Asymmetric bright golden catch-dabs near the very top tuft under the star.
                let crownSpots: [(Double, Double, Double, Double, Double)] = [
                    (-0.08, 0.84, 0.024, 0.017, 0.72),
                    ( 0.14, 0.76, 0.020, 0.014, 0.56),
                    (-0.26, 0.62, 0.022, 0.013, 0.48),
                    ( 0.04, 0.54, 0.026, 0.014, 0.42),
                    ( 0.32, 0.42, 0.019, 0.012, 0.36)
                ]
                for (idx, sp) in crownSpots.enumerated() {
                    let sk = 611 + idx * 19
                    c.dabOval(center: p(sp.0, sp.1), rx: sp.2, ry: sp.3,
                              angle: (random(sk) - 0.5) * 0.65,
                              pigment: idx < 2 ? goldHot : goldWarm,
                              opacity: sp.4, dryness: 0.58, seed: sk)
                }
            } else if i == 2 {
                // Organic, uneven starlight catching protruding upper twigs on Tier 2
                // (varied lengths, heights, and gaps — never symmetric horizontal bars).
                let twigs = 5
                for side in [-1.0, 1.0] {
                    for j in 0..<twigs {
                        let k = 641 + j * 47 + (side < 0 ? 17 : 89)
                        // Leave irregular shadow pockets by skipping some lower/recessed twigs.
                        if (j == 0 && side < 0) || (j == 2 && side > 0) { continue }
                        let (end, level, _, tipRise) = bough.twig(side: side, index: j)
                        let heightFrac = min(1, max(0, (level + 0.04) / 0.85))
                        guard heightFrac > 0.18 || random(k) > 0.45 else { continue }
                        let uStart = 0.10 + 0.36 * random(k + 1)
                        let uEnd = min(0.88, end * (0.48 + 0.42 * random(k + 2)))
                        let v0 = min(0.88, level + tipRise * 0.5 + (random(k + 3) - 0.4) * 0.10)
                        let v1 = min(0.82, level + tipRise * 0.15 + (random(k + 4) - 0.5) * 0.10)
                        let col = heightFrac > 0.58 ? goldWarm : emberSoft
                        let op = (0.14 + 0.28 * heightFrac) * (0.68 + 0.42 * random(k + 5))
                        c.strokeShortDabs(
                            from: p(side * uStart, v0),
                            to: p(side * uEnd, v1),
                            bow: -side * (0.04 + 0.05 * random(k + 6)),
                            dabLength: 0.024 + 0.016 * random(k + 7),
                            width: 0.014 + 0.008 * random(k + 8),
                            pigment: col, opacity: op, dryness: 0.64 + 0.12 * random(k + 9), seed: k
                        )
                    }
                }
            } else {
                // Tier 1: just 4 scattered, asymmetric whispers of warm amber on the
                // uppermost central ridges where starlight slips through the upper branches.
                let hints: [(Double, Double, Double, Double, Double)] = [
                    (-0.22, 0.78, -0.05, 0.72, 0.20),
                    ( 0.06, 0.82,  0.32, 0.70, 0.22),
                    (-0.42, 0.62, -0.20, 0.58, 0.14),
                    ( 0.16, 0.60,  0.38, 0.54, 0.15)
                ]
                for (idx, h) in hints.enumerated() {
                    let hk = 691 + idx * 29
                    c.strokeShortDabs(from: p(h.0, h.1), to: p(h.2, h.3),
                                      bow: (random(hk) - 0.5) * 0.08,
                                      dabLength: 0.028, width: 0.016,
                                      pigment: emberSoft, opacity: h.4, dryness: 0.72, seed: hk)
                }
            }
            return (c.makeImage(), CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY))
        }
    }

    /// Compact hand-painted gouache brush-stroke cluster for each fairy bulb's
    /// tight local illumination on the pine needles right behind/beside it.
    private static let bulbCanopyWarm: CGImage = bakeGouacheBulbCanopy(.flame, seed: 511)
    private static let bulbCanopyRed: CGImage = bakeGouacheBulbCanopy(.red, seed: 517)
    private static let bulbCanopyTeal: CGImage = bakeGouacheBulbCanopy(.teal, seed: 523)

    private static func bakeGouacheBulbCanopy(_ tone: Ink, seed: Int) -> CGImage {
        let core: RGB
        let mid: RGB
        let edge: RGB
        switch tone {
        case .red:
            core = RGB(1.00, 0.62, 0.46)
            mid  = RGB(0.98, 0.36, 0.24)
            edge = RGB(0.80, 0.22, 0.16)
        case .teal:
            core = RGB(0.76, 1.00, 0.94)
            mid  = RGB(0.32, 0.92, 0.84)
            edge = RGB(0.20, 0.68, 0.66)
        default:
            core = RGB(1.00, 0.94, 0.70)
            mid  = RGB(1.00, 0.76, 0.38)
            edge = RGB(0.92, 0.50, 0.22)
        }
        var c = GouacheCanvas(minX: -1.35, minY: -1.15, maxX: 1.35, maxY: 1.15, ppu: 28, grainSeed: seed)
        // Outer ember-shifted dry-brush pine-bough strokes.
        c.strokeGouache(from: Point(-1.05, 0.18), to: Point(1.02, -0.06), bow: -0.08,
                        width: 0.44, pigment: edge, opacity: 0.42, dryness: 0.72, seed: seed &+ 1)
        c.strokeGouache(from: Point(-0.88, -0.34), to: Point(0.84, -0.44), bow: 0.06,
                        width: 0.38, pigment: edge, opacity: 0.36, dryness: 0.74, seed: seed &+ 7)
        // Mid saturated short strokes hugging the bulb.
        c.strokeGouache(from: Point(-0.74, 0.12), to: Point(0.76, 0.04), bow: -0.06,
                        width: 0.42, pigment: mid, opacity: 0.66, dryness: 0.62, seed: seed &+ 13)
        c.strokeGouache(from: Point(-0.56, -0.22), to: Point(0.58, -0.18), bow: 0.05,
                        width: 0.36, pigment: mid, opacity: 0.58, dryness: 0.64, seed: seed &+ 19)
        // Bright local dry-brush catch dab right behind the bulb.
        c.dabOval(center: Point(0, 0.04), rx: 0.48, ry: 0.34, angle: 0.10,
                  pigment: core, opacity: 0.80, dryness: 0.54, seed: seed &+ 29)
        return c.makeImage()
    }

    private static func rgb(of ink: Ink, dusk: Double) -> RGB {
        let (l, d) = ink.tones
        let a = RGB(hex: l), b = RGB(hex: d)
        return RGB(a.r + (b.r - a.r) * dusk, a.g + (b.g - a.g) * dusk, a.b + (b.b - a.b) * dusk)
    }

    private static func rgb(of pigment: ChristmasGiftWrapping.Pigment, dusk: Double) -> RGB {
        let (l, d) = pigment.tones
        let a = RGB(hex: l), b = RGB(hex: d)
        return RGB(a.r + (b.r - a.r) * dusk, a.g + (b.g - a.g) * dusk, a.b + (b.b - a.b) * dusk)
    }

    /// Reusable soft-edged rough gouache dab sprites for painted shadows, snow grain,
    /// warm/colored canopy light dabs, and fairy-lamp halos (no sterile smooth gradients!).
    private static let gouacheLightDabWarm: CGImage = bakeRoughDab(RGB(1.0, 0.82, 0.44), dryness: 0.60, seed: 301)
    private static let gouacheLightDabRed: CGImage = bakeRoughDab(RGB(1.0, 0.38, 0.26), dryness: 0.60, seed: 307)
    private static let gouacheLightDabTeal: CGImage = bakeRoughDab(RGB(0.36, 0.96, 0.88), dryness: 0.60, seed: 311)
    private static let gouacheShadowDabDay: CGImage = bakeRoughDab(rgb(of: .shade, dusk: 0), dryness: 0.58, seed: 317)
    private static let gouacheShadowDabNight: CGImage = bakeRoughDab(rgb(of: .shade, dusk: 1).scaled(0.75), dryness: 0.58, seed: 317)
    private static let gouacheSnowDabDay: CGImage = bakeRoughDab(rgb(of: .paper, dusk: 0), dryness: 0.66, seed: 331)
    private static let gouacheSnowDabNight: CGImage = bakeRoughDab(rgb(of: .paper, dusk: 1), dryness: 0.66, seed: 331)
    private static let gouachePowderDabDay: CGImage = bakeRoughDab(rgb(of: .powder, dusk: 0), dryness: 0.64, seed: 337)
    private static let gouachePowderDabNight: CGImage = bakeRoughDab(rgb(of: .powder, dusk: 1), dryness: 0.64, seed: 337)

    private static func lightDabSprite(for tint: V3) -> CGImage {
        if tint.z > tint.x * 0.88 && tint.y > 0.72 {
            return gouacheLightDabTeal
        } else if tint.y < tint.x * 0.62 {
            return gouacheLightDabRed
        } else {
            return gouacheLightDabWarm
        }
    }

    /// Vivid luminous surface-illumination color for snow, ornaments, and gifts
    /// lit by the active fairy-light circuit (brightens toward specular white at
    /// peak intensity while preserving rich red/teal/gold hue).
    private static func luminousColor(for tint: V3, intensity: Double) -> Color {
        let lift = 0.24 * min(1, intensity)
        let r = min(1, tint.x + (1 - tint.x) * lift)
        let g = min(1, tint.y + (1 - tint.y) * lift)
        let b = min(1, tint.z + (1 - tint.z) * lift)
        return Color(.sRGB, red: r, green: g, blue: b)
    }

    private static func bakeRoughDab(_ color: RGB, dryness: Double, seed: Int) -> CGImage {
        var c = GouacheCanvas(minX: -1.25, minY: -1.25, maxX: 1.25, maxY: 1.25, ppu: 24, grainSeed: seed)
        c.dabOval(center: .zero, rx: 0.90, ry: 0.74, angle: 0.14,
                  pigment: color, opacity: 0.92, dryness: dryness, seed: seed)
        c.dabOval(center: Point(-0.10, 0.08), rx: 0.64, ry: 0.52, angle: -0.22,
                  pigment: color.scaled(1.06), opacity: 0.68, dryness: min(0.85, dryness + 0.12), seed: seed &+ 13)
        return c.makeImage()
    }

    /// Clean, hand-painted canopy lighting clipped strictly onto each tier's pine boughs:
    /// 1. Refined dry-brush gouache starlight strokes kissing the upper ridges of Tiers 3, 2, 1.
    /// 2. Compact hand-painted rough brush clusters right behind each currently lit fairy bulb.
    private func treeLight(in canvas: GraphicsContext, tier: Int,
                           pose: ChristmasTreeTierPose, lighting: TreeLighting) {
        guard dusk > 0.03 else { return }
        let origin = pose.point(.zero)
        let cosR = cos(pose.rotation), sinR = sin(pose.rotation)
        let invSpread = 1.0 / max(0.01, pose.spread)
        func toTierSpace(_ worldPos: V3) -> Point {
            let d = Point(worldPos.x, worldPos.y) - origin
            return Point((cosR * d.x + sinR * d.y) * invSpread, -sinR * d.x + cosR * d.y)
        }

        // 1. Hand-painted dry-brush golden starlight strokes on the upper tiers
        // (no smooth digital spotlight, no harsh tier cutoff!).
        if let starSprite = Self.starTierSprites[tier] {
            let starBreath = min(1.0, lighting.star.pulse / 1.48)
            var starCtx = canvas
            starCtx.opacity = dusk * (0.72 + 0.14 * starBreath)
            starCtx.draw(Image(decorative: starSprite.image, scale: 1), in: starSprite.rect)
        }

        // 2. Tight hand-painted gouache brush-light cluster right behind each active bulb.
        let shell = TreeLighting.shells[tier]
        let minY = shell.center.y - shell.axes.y - 0.045
        let maxY = shell.center.y + shell.axes.y + 0.045
        for (idx, bulb) in lighting.bulbs.enumerated() where bulb.pulse > 0.02 {
            let bp = toTierSpace(bulb.position)
            guard bp.y >= minY && bp.y <= maxY else { continue }
            let canopySprite: CGImage = bulb.tone == .teal ? Self.bulbCanopyTeal
                : bulb.tone == .red ? Self.bulbCanopyRed : Self.bulbCanopyWarm
            let rx = 0.062, ry = 0.042
            let tilt = -bp.x * 1.1 + (Self.random(tier * 97 + idx * 23) - 0.5) * 0.24
            var bCtx = canvas
            bCtx.opacity = dusk * 0.58 * bulb.pulse
            bCtx.translateBy(x: bp.x, y: bp.y)
            bCtx.rotate(by: .radians(tilt))
            bCtx.draw(Image(decorative: canopySprite, scale: 1),
                      in: CGRect(x: -rx, y: -ry, width: 2 * rx, height: 2 * ry))
        }
    }

    public static let treeScale = 1.18

    private static let dayBarkSprite: CGImage = bakeBarkTexture(dusk: 0)
    private static let nightBarkSprite: CGImage = bakeBarkTexture(dusk: 1)

    /// Hand-painted rough gouache wood bark texture: cylindrical warm-to-cool
    /// volume shading, staggered broken bark plates/fissures, and subtle dry-brush
    /// highlight ridges (replacing artificial evenly-spaced vertical stripes).
    private static func bakeBarkTexture(dusk: Double) -> CGImage {
        let wood = rgb(of: .wood, dusk: dusk)
        let bark = rgb(of: .bark, dusk: dusk)
        let linen = rgb(of: .linen, dusk: dusk)
        let darkCrevice = wood.scaled(0.68)
        let warmBark = bark.shifted(dr: 0.06 * (1 - dusk), dg: 0.02, db: -0.02)
        var c = GouacheCanvas(minX: -0.065, minY: -0.02, maxX: 0.065, maxY: 0.28, ppu: 460, grainSeed: 617)

        // Base cylindrical wood volume: darker under-canopy & right side, warmer left side.
        c.fillLoop([Point(-0.062, -0.01), Point(-0.062, 0.27), Point(0.062, 0.27), Point(0.062, -0.01)],
                   pigment: wood, opacity: 1.0, dryness: 0.35, brushAngle: 1.45, seed: 601)
        c.fillLoop([Point(-0.058, -0.01), Point(-0.058, 0.24), Point(0.015, 0.24), Point(0.018, -0.01)],
                   pigment: bark, opacity: 0.72, dryness: 0.48, brushAngle: 1.52, seed: 602)
        c.fillLoop([Point(-0.048, -0.01), Point(-0.044, 0.21), Point(-0.008, 0.21), Point(-0.010, -0.01)],
                   pigment: warmBark, opacity: 0.56, dryness: 0.55, brushAngle: 1.55, seed: 603)

        // Organic, staggered, broken bark plates & curved natural fissures (never uniform bars!).
        for k in 0..<22 {
            let key = 620 + k * 29
            let x = -0.044 + random(key) * 0.088
            let y0 = -0.005 + random(key + 1) * 0.21
            let h = 0.022 + random(key + 2) * 0.048
            let drift = (random(key + 3) - 0.5) * 0.011
            let bow = (random(key + 4) - 0.5) * 0.22
            let isCrevice = k.isMultiple(of: 2)
            let pig: RGB
            let op: Double
            if isCrevice {
                pig = darkCrevice
                op = 0.62 + 0.20 * random(key + 5)
            } else if x < 0.006 {
                pig = k % 6 == 1 ? linen.scaled(0.76) : warmBark
                op = 0.38 + 0.22 * random(key + 5)
            } else {
                pig = bark.scaled(0.84)
                op = 0.42
            }
            c.strokeGouache(from: Point(x, y0), to: Point(x + drift, y0 + h),
                            bow: bow, width: isCrevice ? 0.0052 + 0.003 * random(key + 6) : 0.0085 + 0.004 * random(key + 6),
                            pigment: pig, opacity: op, dryness: 0.60, seed: key)
        }
        // Subtle natural bark knot / shadow pocket near mid-trunk.
        c.dabOval(center: Point(-0.006, 0.092), rx: 0.0085, ry: 0.014, angle: 0.14,
                  pigment: darkCrevice, opacity: 0.65, dryness: 0.50, seed: 691)
        c.dabOval(center: Point(-0.010, 0.095), rx: 0.0055, ry: 0.010, angle: 0.14,
                  pigment: warmBark, opacity: 0.42, dryness: 0.58, seed: 692)
        // Deep cast shadow right under the dense lower bough skirt.
        c.fillLoop([Point(-0.060, 0.145), Point(-0.060, 0.275), Point(0.060, 0.275), Point(0.060, 0.140)],
                   pigment: darkCrevice, opacity: 0.58, dryness: 0.46, brushAngle: 0.1, seed: 699)
        return c.makeImage()
    }

    private func trunkLight(in canvas: GraphicsContext, motion: ChristmasTreeSnowFrame, lighting: TreeLighting) {
        // Keep the foot fixed on the disc, even as the crown leans. Map the
        // buried arc back into the moving tree's space.
        let angle = ChristmasTreePlacement.rootAngle
        let reach = 0.062, radius = 0.996
        func foot(_ a: Double, _ r: Double) -> Point {
            let position = ChristmasGround.isFlat ? Point(a, 1.0) : (Point(sin(a), cos(a)) * r)
            let local = lighting.local(position - lighting.base, z: 0)
            return Point(local.x, local.y) / Self.treeScale
        }
        let left = foot(angle - reach, radius), right = foot(angle + reach, radius)
        let tangentIntersection = foot(angle, radius / cos(reach))
        // Follow the posed tier pivots upward so the continuous wooden spine
        // bridges every tier even during strong S-curve shaking (no hollow gaps).
        let p0 = motion.tiers[0].point(ChristmasTreeBough.tiers[0].point(0, 0.25))
        let p1 = motion.tiers[1].point(ChristmasTreeBough.tiers[1].point(0, 0.25))
        let p2 = motion.tiers[2].point(ChristmasTreeBough.tiers[2].point(0, 0.25))
        let p3 = motion.tiers[3].point(ChristmasTreeBough.tiers[3].point(0, 0.45))

        var trunk = Path()
        trunk.move(to: Self.xy(left))
        trunk.addCurve(to: Self.xy(p0 + Point(-0.027, 0)),
                       control1: Self.xy(left + Point(0.024, 0.016)),
                       control2: Self.xy(p0 + Point(-0.036, -0.075)))
        trunk.addLine(to: Self.xy(p1 + Point(-0.020, 0)))
        trunk.addLine(to: Self.xy(p2 + Point(-0.014, 0)))
        trunk.addLine(to: Self.xy(p3 + Point(-0.007, 0)))
        trunk.addLine(to: Self.xy(p3 + Point(0.007, 0)))
        trunk.addLine(to: Self.xy(p2 + Point(0.014, 0)))
        trunk.addLine(to: Self.xy(p1 + Point(0.020, 0)))
        trunk.addLine(to: Self.xy(p0 + Point(0.024, 0)))
        trunk.addCurve(to: Self.xy(right),
                       control1: Self.xy(p0 + Point(0.038, -0.075)),
                       control2: Self.xy(right + Point(-0.022, 0.010)))
        if ChristmasGround.isFlat {
            trunk.addLine(to: Self.xy(left))
        } else {
            trunk.addQuadCurve(to: Self.xy(left), control: Self.xy(tangentIntersection))
        }
        trunk.closeSubpath()

        // Fill upper hidden spine with dark wood, then clip rich hand-painted
        // gouache bark texture onto the visible trunk body.
        paint(canvas, trunk, .wood)
        var barkCtx = canvas
        barkCtx.clip(to: trunk)
        let barkImg = dusk > 0.5 ? Self.nightBarkSprite : Self.dayBarkSprite
        barkCtx.draw(Image(decorative: barkImg, scale: 1),
                     in: CGRect(x: -0.065, y: -0.02, width: 0.130, height: 0.30))
        if dusk > 0.04 {
            let response = lighting.sample(V3(0, 0.095, 0.037), V3(0, 0, 1))
            if response.value > 0.03 {
                var warm = barkCtx
                warm.blendMode = .plusLighter
                warm.opacity = min(0.28, dusk * 0.34 * response.value)
                warm.draw(Image(decorative: Self.lampHaloWarm, scale: 1),
                          in: CGRect(x: -0.055, y: 0.01, width: 0.11, height: 0.16))
            }
        }
    }

    private func groundLight(in canvas: GraphicsContext, bank: [Rim],
                             clipShape: Path, lighting: TreeLighting) {
        guard bank.count > 2 else { return }
        // Clip hand-painted shadow & lantern washes strictly inside the live snowbank.
        var wash = canvas
        wash.clip(to: clipShape)
        let shadowDab = dusk > 0.5 ? Self.gouacheShadowDabNight : Self.gouacheShadowDabDay

        // Only evaluate trunk shadow on cells near twelve o'clock (skip distant flanks).
        for b in bank where abs(b.cell - 24) <= 9 {
            let mid = b.point(0.62)
            let p = lighting.local(mid - lighting.base, z: 0.014)
            let shadow = max(0, 1 - abs(p.x) / 0.12)
            guard shadow > 0.04 else { continue }
            let jitter = (Self.random(b.cell * 37 + 11) - 0.5) * 0.008
            let w = 0.038 + 0.020 * shadow
            let h = 0.020 + 0.014 * b.depth * 14
            var sCtx = wash
            sCtx.opacity = min(0.85, 0.62 * shadow)
            let rect = CGRect(x: mid.x - w * 0.5 + jitter, y: mid.y - h * 0.65, width: w, height: h)
            sCtx.draw(Image(decorative: shadowDab, scale: 1), in: rect)
        }

        // At night, project wide, horizontally diffused hand-painted light pools
        // onto the curved snowbank from whichever bottom-row fairy bulbs are currently lit.
        // Because the bulbs sit above the snow, each light cone spreads wide horizontally
        // along the snowbank arc with soft feathered inverse-square falloff.
        guard dusk > 0.03 else { return }
        let c = lighting.c, s = lighting.s
        for (i, bulb) in lighting.bulbs.prefix(5).enumerated() where bulb.pulse > 0.02 {
            let worldPt = lighting.base + Point(c * bulb.position.x + s * bulb.position.y,
                                                -s * bulb.position.x + c * bulb.position.y) * Self.treeScale
            let isLowLamp = (i == 1 || i == 4)
            let spreadHalf = isLowLamp ? 0.225 : 0.175
            let peakAlpha = dusk * bulb.pulse * (isLowLamp ? 0.34 : 0.22)
            let sprite = Self.lightDabSprite(for: bulb.tint)
            // Sample staggered cells along the snowbank arc so the light spreads smoothly
            // and horizontally along the real curvature without harsh small dots.
            for (idx, b) in bank.enumerated() where idx.isMultiple(of: 2) {
                let surfacePt = b.point(0.62)
                let dx = surfacePt.x - worldPt.x
                let u = abs(dx) / spreadHalf
                guard u < 1.0 else { continue }
                let win = (1 - u * u) * (1 - u * u)
                let falloff = win / (1 + 2.4 * u * u)
                let alpha = peakAlpha * falloff
                guard alpha > 0.016 else { continue }
                let slopeAngle = atan2(b.tangent.y, b.tangent.x)
                let jitterY = (Self.random(b.cell * 53 + i * 17) - 0.5) * 0.008
                let strokeW = 0.078 + 0.036 * (1 - u)
                let strokeH = 0.028 + 0.018 * (1 - u)
                var pCtx = wash
                pCtx.opacity = alpha
                pCtx.translateBy(x: surfacePt.x, y: surfacePt.y + jitterY)
                pCtx.rotate(by: .radians(slopeAngle))
                pCtx.draw(Image(decorative: sprite, scale: 1),
                          in: CGRect(x: -strokeW * 0.5, y: -strokeH * 0.52, width: strokeW, height: strokeH))
            }
        }
    }

    private static let unitLampCore = oval(Point(-0.10, 0.14), 0.58, 0.54)
    private static let lampSpriteRedDay = bakeLampSprite(.red, dusk: 0)
    private static let lampSpriteTealDay = bakeLampSprite(.teal, dusk: 0)
    private static let lampSpriteFlameDay = bakeLampSprite(.flame, dusk: 0)
    private static let lampSpriteRedNight = bakeLampSprite(.red, dusk: 1)
    private static let lampSpriteTealNight = bakeLampSprite(.teal, dusk: 1)
    private static let lampSpriteFlameNight = bakeLampSprite(.flame, dusk: 1)

    private static func bakeLampSprite(_ tone: Ink, dusk: Double) -> CGImage {
        let col = rgb(of: tone, dusk: dusk)
        var c = GouacheCanvas(minX: -1.35, minY: -1.35, maxX: 1.35, maxY: 1.35, ppu: 22, grainSeed: tone.rawValue * 53 + Int(dusk * 7))
        c.dabOval(center: .zero, rx: 1.02, ry: 0.90, angle: 0.15,
                  pigment: col, opacity: 0.94, dryness: 0.44, seed: tone.rawValue * 19)
        c.dabOval(center: Point(-0.18, 0.20), rx: 0.48, ry: 0.40, angle: -0.3,
                  pigment: RGB(1, 0.97, 0.88), opacity: dusk > 0.5 ? 0.55 : 0.35, dryness: 0.55, seed: tone.rawValue * 29)
        return c.makeImage()
    }

    /// Hand-painted rough gouache fairy-lamp glow halos (dry-brush bristle strokes
    /// & paper tooth with inverse-square core-to-ember hue shift — never sterile smooth discs!).
    private static let lampHaloWarm: CGImage = bakeGouacheLampHalo(tone: .flame, seed: 401)
    private static let lampHaloRed: CGImage = bakeGouacheLampHalo(tone: .red, seed: 407)
    private static let lampHaloTeal: CGImage = bakeGouacheLampHalo(tone: .teal, seed: 413)

    private static func bakeGouacheLampHalo(tone: Ink, seed: Int) -> CGImage {
        let core: RGB
        let mid: RGB
        let ember: RGB
        switch tone {
        case .teal:
            core  = RGB(0.88, 1.00, 0.96)
            mid   = RGB(0.36, 0.94, 0.86)
            ember = RGB(0.18, 0.68, 0.66)
        case .red:
            core  = RGB(1.00, 0.84, 0.68)
            mid   = RGB(1.00, 0.42, 0.26)
            ember = RGB(0.84, 0.20, 0.14)
        default:
            core  = RGB(1.00, 0.96, 0.82)
            mid   = RGB(1.00, 0.72, 0.34)
            ember = RGB(0.92, 0.40, 0.16)
        }
        var c = GouacheCanvas(minX: -1.15, minY: -1.15, maxX: 1.15, maxY: 1.15, ppu: 32, grainSeed: seed)
        // Outer ember-shifted dry-brush radiating wisps (authentic rough brushstroke halo!).
        for k in 0..<7 {
            let a = Double(k) * (2 * .pi / 7.0) + (random(seed + k * 11) - 0.5) * 0.26
            let rOuter = 0.74 + 0.18 * random(seed + k * 17)
            let p0 = Point(cos(a) * 0.16, sin(a) * 0.16)
            let p1 = Point(cos(a) * rOuter, sin(a) * rOuter)
            c.strokeGouache(from: p0, to: p1, bow: (random(seed + k * 23) - 0.5) * 0.16,
                            width: 0.30, pigment: ember, opacity: 0.18, dryness: 0.78, seed: seed &+ k &* 7)
        }
        // Mid inverse-square dry-brush ring.
        c.dabOval(center: Point(0.03, -0.02), rx: 0.64, ry: 0.58, angle: 0.3,
                  pigment: ember, opacity: 0.26, dryness: 0.74, seed: seed &+ 51)
        c.dabOval(center: Point(-0.02, 0.02), rx: 0.46, ry: 0.42, angle: -0.25,
                  pigment: mid, opacity: 0.48, dryness: 0.62, seed: seed &+ 59)
        // Tight incandescent core dab right around the glass bulb.
        c.dabOval(center: .zero, rx: 0.28, ry: 0.26, angle: 0.12,
                  pigment: core, opacity: 0.72, dryness: 0.48, seed: seed &+ 67)
        return c.makeImage()
    }

    /// Hand-painted fairy lamp with crisp discrete ON/OFF & color-switching
    /// at night: when blinked OFF, renders as a dim unlit glass bulb with zero
    /// halo; when ON, radiates `.plusLighter` inverse-square colored bloom.
    private func lamp(_ canvas: GraphicsContext, _ at: Point, _ radius: Double,
                      tone: Ink, pulse: Double) {
        let bodySprite: CGImage = switch (tone, dusk > 0.5) {
        case (.red, false): Self.lampSpriteRedDay
        case (.teal, false): Self.lampSpriteTealDay
        case (_, false): Self.lampSpriteFlameDay
        case (.red, true): Self.lampSpriteRedNight
        case (.teal, true): Self.lampSpriteTealNight
        default: Self.lampSpriteFlameNight
        }
        let lit = pulse > 0.02
        // Hand-painted rough gouache glow halo using `.plusLighter` when lit.
        if dusk > 0.03 && lit {
            let haloSprite: CGImage = tone == .teal ? Self.lampHaloTeal
                : tone == .red ? Self.lampHaloRed : Self.lampHaloWarm
            let haloR = radius * (2.35 + 0.15 * pulse)
            var halo = canvas
            halo.blendMode = .plusLighter
            halo.opacity = dusk * (0.50 * pulse)
            halo.draw(Image(decorative: haloSprite, scale: 1),
                      in: CGRect(x: at.x - haloR, y: at.y - haloR, width: 2 * haloR, height: 2 * haloR))
        }
        let bodyR = radius * 1.15
        var bodyCtx = canvas
        if dusk > 0.03 && !lit {
            // Unlit glass bulb when blinked OFF at night.
            bodyCtx.opacity = 1.0 - 0.58 * dusk
        }
        bodyCtx.draw(Image(decorative: bodySprite, scale: 1),
                     in: CGRect(x: at.x - bodyR, y: at.y - bodyR, width: 2 * bodyR, height: 2 * bodyR))

        guard dusk > 0.02 && lit else { return }
        var bulb = canvas
        bulb.translateBy(x: at.x, y: at.y)
        bulb.scaleBy(x: radius, y: radius)
        if edrHeadroom > 1.01 {
            let light = 1 + (edrHeadroom - 1) * (0.55 + pulse * 0.45) * dusk
            let rgb: (Double, Double, Double)
            switch tone {
            case .teal: rgb = (0.68, 1.0, 0.86)
            case .red: rgb = (1.0, 0.52, 0.38)
            default: rgb = (1.0, 0.88, 0.68)
            }
            let emission = Color(.sRGBLinear, red: rgb.0 * light, green: rgb.1 * light, blue: rgb.2 * light)
            bulb.fill(Self.unitLampCore, with: .color(emission.opacity(dusk * (0.86 * pulse))))
        } else {
            let emission: Color
            switch tone {
            case .teal: emission = Color(.sRGB, red: 0.82, green: 1, blue: 0.94)
            case .red: emission = Color(.sRGB, red: 1, green: 0.80, blue: 0.66)
            default: emission = Color(.sRGB, red: 1, green: 0.97, blue: 0.84)
            }
            bulb.fill(Self.unitLampCore, with: .color(emission.opacity(dusk * (0.84 * pulse))))
        }
    }

    /// Midpoint quadratics make soft, irregular contours rather than a silhouette
    /// of connected arrowheads. Closed shapes are not cut into visible facets.
    private static func loop(_ points: [Point]) -> Path {
        guard points.count > 2, let first = points.first, let last = points.last else { return Path() }
        var path = Path()
        path.move(to: xy((first + last) * 0.5))
        for i in points.indices {
            let p = points[i], q = points[(i + 1) % points.count]
            path.addQuadCurve(to: xy((p + q) * 0.5), control: xy(p))
        }
        path.closeSubpath()
        return path
    }

    private static func mix(_ key: UInt64) -> UInt64 {
        var x = key &+ 0x9E37_79B9_7F4A_7C15
        x = (x ^ (x >> 30)) &* 0xBF58_476D_1CE4_E5B9
        x = (x ^ (x >> 27)) &* 0x94D0_49BB_1331_11EB
        return x ^ (x >> 31)
    }

    private static func random(_ key: Int) -> Double {
        Double(mix(UInt64(truncatingIfNeeded: key)) & 0xffff) / 65535
    }

    private struct Rim {
        let cell: Int
        let x: Double
        let normal: Point
        let depth, lip, grain, retreat: Double

        var tangent: Point { Point(normal.y, -normal.x) }

        // The lower coat stays pinned. Only the upper powder curls back
        // towards the thicker snow at a broken edge.
        func point(_ mix: Double) -> Point {
            let t = min(1, max(0, (mix - 0.15) / 0.85))
            let shift = retreat * (t * t * (3 - 2 * t))
            if ChristmasGround.isFlat {
                return Point(x + shift, 1 - lip + (depth + lip) * mix)
            }
            return normal * (1 - lip + (depth + lip) * mix) + tangent * shift
        }
    }

    private func cleared(_ angle: Double) -> Double {
        let t = min(1, max(0, (abs(angle + .pi / 4) - 0.20) / 0.16))
        return 1 - pod * (1 - t * t * (3 - 2 * t))
    }

    private static let rimTrace = 0.0005

    private func rims(_ samples: [ChristmasSnowSample]) -> [Rim] {
        // Newly dusted gaps stay optically open until a visible coat forms.
        let trace = Self.rimTrace
        // Collect contiguous occupied runs so narrow islands smooth into soft,
        // rounded snow mounds instead of pinching into sharp spikes.
        var rims: [Rim] = []
        rims.reserveCapacity(samples.count)
        var start = 0
        while start < samples.count {
            while start < samples.count && samples[start].depth <= trace { start += 1 }
            guard start < samples.count else { break }
            var end = start + 1
            while end < samples.count && samples[end].depth > trace { end += 1 }
            let runLen = end - start
            let runSpan = Double(max(1, runLen - 1)) * 0.022
            for i in start..<end {
                let s = samples[i]
                let scope = cleared(s.angle) * min(1, (s.depth - trace) * 800)
                let fuzz = Self.random(i * 13 + 5)
                // Visual 3-point rounding within the contiguous run suppresses spiky peaks.
                let leftD = i > start ? samples[i - 1].depth : s.depth * 0.52
                let rightD = i + 1 < end ? samples[i + 1].depth : s.depth * 0.52
                let smoothed = runLen == 1
                    ? min(s.depth, sqrt(s.depth * 0.015))
                    : (0.22 * leftD + 0.56 * s.depth + 0.22 * rightD)
                let depth = smoothed * (0.97 + 0.06 * fuzz) * scope
                let lipScale = ChristmasGround.isFlat ? 0.34 : 1.28
                let lip = min(ChristmasGround.isFlat ? 0.016 : 0.048, s.lip * lipScale) * scope

                func shoulder(_ direction: Int) -> Double {
                    var thickness = 0.0
                    for n in 1...4 {
                        let j = i + direction * n
                        guard j >= start && j < end else { break }
                        thickness += min(0.042, min(smoothed, samples[j].depth))
                    }
                    return thickness / 4
                }
                let left = shoulder(-1), right = shoulder(1)
                // Strictly bound curl-back by run width and local height so narrow
                // islands never cross or pinch into sharp horns.
                let maxRetreat = min(0.013, runSpan * 0.17, depth * 0.40)
                let rawRetreat = (right - left) * 0.55 * scope
                let retreat = min(maxRetreat, max(-maxRetreat, rawRetreat))
                let rimNormal = ChristmasGround.isFlat ? Point(0, 1) : Point(sin(s.angle), cos(s.angle))
                rims.append(Rim(cell: i, x: s.angle, normal: rimNormal,
                                depth: depth, lip: lip, grain: fuzz, retreat: retreat))
            }
            start = end
        }
        return rims
    }

    /// Each run gets its own closed outline, even a one-cell remnant. Keep
    /// the toe within the boundary cell, with a soft, rounded drift bevel
    /// above it. The lighting wash and occlusion masks use this same profile.
    private static func bankBand(_ bank: [Rim], low: Double, high: Double, broken: Double) -> Path {
        func lower(_ r: Rim) -> Double { low + broken * (r.grain - 0.5) }
        var path = Path()
        var contour: [Point] = []
        contour.reserveCapacity(bank.count * 2 + 18)
        func turn(_ r: Rim, from: Double, to: Double, side: Double) {
            let edge = r.tangent * (side * min(0.015, 0.007 + 0.24 * (r.depth + r.lip)))
            for i in 0...8 {
                let u = Double(i) / 8
                let t = from + (to - from) * u
                let bulge = sin(u * .pi) * (0.96 - 0.28 * t)
                let grain = 0.94 + 0.16 * sin(12 * t + r.grain * 6)
                contour.append(r.point(t) + edge * (bulge * grain))
            }
        }
        var start = 0
        while start < bank.count {
            var end = start + 1
            while end < bank.count && bank[end].cell == bank[end - 1].cell + 1 { end += 1 }
            let run = bank[start..<end], first = bank[start], last = bank[end - 1]
            contour.removeAll(keepingCapacity: true)
            for r in run { contour.append(r.point(lower(r))) }
            turn(last, from: lower(last), to: high, side: 1)
            for r in run.reversed() { contour.append(r.point(high)) }
            turn(first, from: high, to: lower(first), side: -1)
            path.addPath(loop(contour))
            start = end
        }
        return path
    }

    private func bank(_ rims: [Rim], in canvas: GraphicsContext) {
        guard !rims.isEmpty else { return }
        paint(canvas, Self.bankBand(rims, low: 0, high: 1, broken: 0.065), .shade)
        paint(canvas, Self.bankBand(rims, low: 0.21, high: 1, broken: 0.20), .powder)
        paint(canvas, Self.bankBand(rims, low: 0.44, high: 0.99, broken: 0.26), .paper)

        // Overlay rough hand-painted gouache snow dabs on alternating cells
        // (wider strokes give the same lush tooth with ~3x fewer image draws).
        let snowDab = dusk > 0.5 ? Self.gouacheSnowDabNight : Self.gouacheSnowDabDay
        let powderDab = dusk > 0.5 ? Self.gouachePowderDabNight : Self.gouachePowderDabDay
        let shadeDab = dusk > 0.5 ? Self.gouacheShadowDabNight : Self.gouacheShadowDabDay
        for (idx, rim) in rims.enumerated() where idx.isMultiple(of: 2) && rim.depth > 0.0018 {
            let size = min(1, sqrt(rim.depth * 30))
            let angle = atan2(rim.tangent.y, rim.tangent.x)
            for grain in 0..<2 {
                let key = rim.cell * 131 + grain * 17
                let a = Self.random(key + 1), b = Self.random(key + 2), c = Self.random(key + 3)
                let rx = (0.017 + 0.014 * a) * size
                let ry = (0.0085 + 0.0065 * b) * size
                let at = rim.point(0.20 + 0.76 * b) + rim.tangent * (c - 0.5) * 0.018
                var dabCtx = canvas
                dabCtx.translateBy(x: at.x, y: at.y)
                dabCtx.rotate(by: .radians(angle))
                let rect = CGRect(x: -rx, y: -ry, width: 2 * rx, height: 2 * ry)
                if grain == 0 {
                    dabCtx.opacity = 0.66
                    dabCtx.draw(Image(decorative: snowDab, scale: 1), in: rect)
                } else if idx.isMultiple(of: 4) {
                    dabCtx.opacity = 0.36
                    dabCtx.draw(Image(decorative: shadeDab, scale: 1), in: rect)
                } else {
                    dabCtx.opacity = 0.60
                    dabCtx.draw(Image(decorative: powderDab, scale: 1), in: rect)
                }
            }
        }
    }

    private struct Brush {
        let ink: Ink
        let shape: Path
        let opacity: Double

        init(_ ink: Ink, _ shape: Path, _ opacity: Double = 1) {
            self.ink = ink
            self.shape = shape
            self.opacity = opacity
        }
    }

    // MARK: - Procedural Storybook Gouache / Colored-Pencil Bough Tuft Sprites
    //
    // Inspired by gouache flat-brush & dry-brush rendering: each fluffy cartoon bough
    // tuft is painted ONCE offscreen with bold, cozy, overlapping painterly brushstrokes
    // featuring cold-press paper tooth, soft bristle streaks, dry-brush tip 飞白, and
    // subtle pigment glazing. At runtime, ~28 cached CGImage tufts draw at < 0.5 ms/frame
    // while each fluffy bough cluster flexes gently around its own branch anchor.

    private struct NeedleCluster: Sendable {
        let pivot: Point
        let rect: CGRect
        let side: Double      // -1 left, 0 center, +1 right
        let reach: Double     // 0.2 inner .. 1.0 outer edge
        let phase: Double
        let stiffness: Double
        let image: CGImage
    }

    private struct RGB: Sendable {
        var r, g, b: Double

        init(hex: UInt32) {
            r = Double((hex >> 16) & 255) / 255
            g = Double((hex >> 8) & 255) / 255
            b = Double(hex & 255) / 255
        }

        init(_ r: Double, _ g: Double, _ b: Double) {
            self.r = r; self.g = g; self.b = b
        }

        func scaled(_ f: Double) -> RGB {
            RGB(min(1, max(0, r * f)), min(1, max(0, g * f)), min(1, max(0, b * f)))
        }

        func shifted(dr: Double, dg: Double, db: Double) -> RGB {
            RGB(min(1, max(0, r + dr)), min(1, max(0, g + dg)), min(1, max(0, b + db)))
        }
    }

    private struct GouachePalette: Sendable {
        let deepFir, fir, moss, sage, brightSage: RGB

        static func forDusk(_ dusk: Double) -> GouachePalette {
            func tone(_ ink: Ink) -> RGB {
                let (l, d) = ink.tones
                let a = RGB(hex: l), b = RGB(hex: d)
                return RGB(a.r + (b.r - a.r) * dusk,
                           a.g + (b.g - a.g) * dusk,
                           a.b + (b.b - a.b) * dusk)
            }
            let fir = tone(.fir)
            let moss = tone(.moss)
            let sage = tone(.sage)
            let deepFir = fir.scaled(0.84).shifted(dr: -0.01, dg: 0.0, db: 0.02)
            let brightSage = sage.scaled(1.10).shifted(dr: 0.03 * (1 - dusk), dg: 0.03, db: -0.01)
            return GouachePalette(deepFir: deepFir, fir: fir, moss: moss, sage: sage, brightSage: brightSage)
        }
    }

    /// Lightweight offscreen gouache / colored-pencil canvas with cold-press paper
    /// tooth, soft bristle streaks, and dry-brush tip breakup (飞白).
    private struct GouacheCanvas {
        let minX, minY, ppu: Double
        let width, height: Int
        let grainSeed: Int
        var r, g, b, a: [Float]

        init(minX: Double, minY: Double, maxX: Double, maxY: Double, ppu: Double, grainSeed: Int) {
            self.minX = minX
            self.minY = minY
            self.ppu = ppu
            self.width = max(8, Int(ceil((maxX - minX) * ppu)))
            self.height = max(8, Int(ceil((maxY - minY) * ppu)))
            self.grainSeed = grainSeed
            let count = width * height
            r = Array(repeating: 0, count: count)
            g = Array(repeating: 0, count: count)
            b = Array(repeating: 0, count: count)
            a = Array(repeating: 0, count: count)
        }

        private static func hash2D(_ ix: Int, _ iy: Int, _ seed: Int) -> Double {
            var h = UInt64(truncatingIfNeeded: ix &* 374761393 &+ iy &* 668265263 &+ seed &* 1442695041)
            h = (h ^ (h >> 13)) &* 1274126177
            return Double((h ^ (h >> 16)) & 0xffff) / 65535.0
        }

        private static func valueNoise(_ x: Double, _ y: Double, _ seed: Int) -> Double {
            let ix = Int(floor(x)), iy = Int(floor(y))
            let fx = x - Double(ix), fy = y - Double(iy)
            let ux = fx * fx * (3 - 2 * fx), uy = fy * fy * (3 - 2 * fy)
            let v00 = hash2D(ix, iy, seed)
            let v10 = hash2D(ix + 1, iy, seed)
            let v01 = hash2D(ix, iy + 1, seed)
            let v11 = hash2D(ix + 1, iy + 1, seed)
            return (v00 + (v10 - v00) * ux) * (1 - uy) + (v01 + (v11 - v01) * ux) * uy
        }

        /// Coarser cold-press paper grain in [0, 1] so rough hand-painted crayon /
        /// dry-gouache texture reads clearly even at normal desktop window size.
        private func paperTooth(_ px: Int, _ py: Int) -> Double {
            let x = Double(px), y = Double(py)
            let coarse = Self.valueNoise(x * 0.25, y * 0.25, grainSeed)
            let chunk = Self.valueNoise(x * 0.12, y * 0.15, grainSeed &+ 37)
            let grit = Self.valueNoise(x * 0.55, y * 0.55, grainSeed &+ 91)
            return 0.50 * coarse + 0.32 * chunk + 0.18 * grit
        }

        /// Paint one bold, cozy gouache/crayon brush sweep: plump rounded body,
        /// subtle bristle texture along the stroke, soft toothy edges and gentle tip 飞白.
        mutating func strokeGouache(from p0: Point, to p2: Point, bow: Double,
                                    width: Double, pigment: RGB, opacity: Double,
                                    dryness: Double, seed: Int) {
            let delta = p2 - p0
            let length = hypot(delta.x, delta.y)
            guard length > 1e-4 else { return }
            let dir = delta / length
            let perp = Point(-dir.y, dir.x)
            let p1 = (p0 + p2) * 0.5 + perp * (length * bow)

            // Subtle organic pigment shift between brushstrokes (hand-mixed gouache feel).
            let toneVar = 0.95 + 0.10 * ChristmasSceneRenderer.random(seed + 1)
            let warmShift = (ChristmasSceneRenderer.random(seed + 2) - 0.5) * 0.032
            let col = pigment.scaled(toneVar).shifted(dr: warmShift, dg: warmShift * 0.5, db: -warmShift * 0.3)
            let sr = Float(col.r), sg = Float(col.g), sb = Float(col.b)

            let pxLen = length * ppu
            let maxPxR = max(1.2, width * ppu * 0.5)
            // Step densely enough for smooth buttery gouache body.
            let stepPx = max(0.85, min(1.8, maxPxR * 0.28))
            let steps = max(5, Int(ceil(pxLen / stepPx)))
            let bPhase1 = ChristmasSceneRenderer.random(seed + 3) * 6.28
            let bPhase2 = ChristmasSceneRenderer.random(seed + 4) * 6.28

            for step in 0...steps {
                let t = Double(step) / Double(steps)
                let u = 1 - t
                let pt = p0 * (u * u) + p1 * (2 * u * t) + p2 * (t * t)
                let tanVec = (p1 - p0) * (2 * u) + (p2 - p1) * (2 * t)
                let tanLen = max(1e-6, hypot(tanVec.x, tanVec.y))
                let tx = tanVec.x / tanLen, ty = tanVec.y / tanLen

                let fx = (pt.x - minX) * ppu
                let fy = (pt.y - minY) * ppu

                // Chunky, cozy flat-gouache / oil-pastel envelope: plump rounded body,
                // rough painterly edge, never thin or spiky.
                let startRound = min(1, sqrt(t * 4.0 + 0.18))
                let tipTaper = 0.38 + 0.62 * pow(max(0, 1 - t), 0.45)
                let halfW = max(1.3, maxPxR * startRound * tipTaper)
                // Rich pigment in the belly, rougher dry-brush breakup at the tail.
                let load = opacity * (1.0 - (0.14 + 0.42 * dryness) * pow(t, 1.9))

                let x0 = max(0, Int(floor(fx - halfW - 1.5)))
                let x1 = min(self.width - 1, Int(ceil(fx + halfW + 1.5)))
                let y0 = max(0, Int(floor(fy - halfW - 1.5)))
                let y1 = min(self.height - 1, Int(ceil(fy + halfW + 1.5)))
                guard x0 <= x1 && y0 <= y1 else { continue }

                for py in y0...y1 {
                    let dy = Double(py) + 0.5 - fy
                    for px in x0...x1 {
                        let dx = Double(px) + 0.5 - fx
                        let dist = hypot(dx, dy)
                        guard dist < halfW + 1.2 else { continue }
                        let normDist = dist / max(0.8, halfW)
                        let edge = min(1, max(0, (1.14 - normDist) / 0.44))
                        guard edge > 0.01 else { continue }

                        // Coarse hog-bristle / crayon ridges visible across the stroke.
                        let across = (dx * (-ty) + dy * tx) / max(1.0, halfW)
                        let bristle = 0.76 + 0.15 * sin(across * 7.5 + bPhase1) + 0.09 * cos(across * 13.5 + bPhase2)
                        let rawCov = load * edge * bristle

                        // Stronger paper-tooth bite along edges and dry tails for
                        // authentic rough hand-painted texture (粗糙手绘笔触感).
                        let edgeZone = max(0, normDist - 0.38) / 0.74
                        let tipZone = max(0, t - 0.48) / 0.52
                        let toothInfluence = min(1, 0.22 + dryness * 0.52 + edgeZone * 0.78 + tipZone * 0.55)
                        let tooth = paperTooth(px, py)
                        let grain = min(1, max(0, (tooth - (1 - rawCov) * 0.88 + 0.28) / 0.34))
                        let finalCov = rawCov * ((1 - toothInfluence) + toothInfluence * grain)
                        let alpha = Float(min(0.97, finalCov))
                        guard alpha > 0.012 else { continue }

                        let idx = py * self.width + px
                        let dstA = a[idx]
                        let inv = 1 - alpha
                        // Soft gouache wet-on-wet pigment pickup when overlapping.
                        let pickup: Float = dstA > 0.12 ? 0.16 : 0.0
                        let pr = sr * (1 - pickup) + (dstA > 0.01 ? (r[idx] / dstA) * pickup : 0)
                        let pg = sg * (1 - pickup) + (dstA > 0.01 ? (g[idx] / dstA) * pickup : 0)
                        let pb = sb * (1 - pickup) + (dstA > 0.01 ? (b[idx] / dstA) * pickup : 0)
                        r[idx] = pr * alpha + r[idx] * inv
                        g[idx] = pg * alpha + g[idx] * inv
                        b[idx] = pb * alpha + b[idx] * inv
                        a[idx] = alpha + dstA * inv
                    }
                }
            }
        }

        /// Paint a path as a sequence of SHORT, choppy, overlapping rough gouache
        /// dabs (never one long smooth stripe), giving true hand-painted rhythm.
        mutating func strokeShortDabs(from p0: Point, to p2: Point, bow: Double,
                                      dabLength: Double, width: Double,
                                      pigment: RGB, opacity: Double,
                                      dryness: Double, seed: Int) {
            let span = p2 - p0
            let totalLen = hypot(span.x, span.y)
            guard totalLen > 1e-4 else { return }
            let dir = span / totalLen
            let perp = Point(-dir.y, dir.x)
            let ctrl = (p0 + p2) * 0.5 + perp * (totalLen * bow)
            let count = max(2, Int(ceil(totalLen / max(0.010, dabLength * 0.62))))
            for idx in 0..<count {
                let k = seed &+ idx &* 41
                let t0 = max(0, (Double(idx) - 0.18) / Double(count))
                let t1 = min(1, (Double(idx) + 1.08) / Double(count))
                func eval(_ t: Double) -> Point {
                    let u = 1 - t
                    return p0 * (u * u) + ctrl * (2 * u * t) + p2 * (t * t)
                }
                let a = eval(t0), b = eval(t1)
                let mid = (a + b) * 0.5
                let d = b - a
                let dl = max(1e-5, hypot(d.x, d.y))
                let angle = atan2(d.y, d.x) + (ChristmasSceneRenderer.random(k) - 0.5) * 0.34
                let dabDir = Point(cos(angle), sin(angle))
                let half = max(dabLength * 0.42, dl * 0.58) * (0.85 + 0.30 * ChristmasSceneRenderer.random(k + 1))
                let jitter = Point((ChristmasSceneRenderer.random(k + 2) - 0.5) * width * 0.24,
                                   (ChristmasSceneRenderer.random(k + 3) - 0.5) * width * 0.24)
                let dabW = width * (0.86 + 0.28 * ChristmasSceneRenderer.random(k + 4))
                let dabDry = min(0.88, dryness + 0.16 * (Double(idx) / Double(count)))
                strokeGouache(from: mid + jitter - dabDir * half,
                              to: mid + jitter + dabDir * half,
                              bow: (ChristmasSceneRenderer.random(k + 5) - 0.5) * 0.22,
                              width: dabW, pigment: pigment, opacity: opacity,
                              dryness: dabDry, seed: k)
            }
        }

        /// Stamp a single rough hand-painted gouache oval dab with paper-tooth edges.
        mutating func dabOval(center: Point, rx: Double, ry: Double, angle: Double = 0,
                              pigment: RGB, opacity: Double, dryness: Double, seed: Int) {
            guard rx > 1e-5, ry > 1e-5 else { return }
            let toneVar = 0.95 + 0.10 * ChristmasSceneRenderer.random(seed + 1)
            let col = pigment.scaled(toneVar)
            let sr = Float(col.r), sg = Float(col.g), sb = Float(col.b)
            let ca = cos(angle), sa = sin(angle)
            let reach = max(rx, ry) * ppu + 2.0
            let cx = (center.x - minX) * ppu
            let cy = (center.y - minY) * ppu
            let x0 = max(0, Int(floor(cx - reach)))
            let x1 = min(self.width - 1, Int(ceil(cx + reach)))
            let y0 = max(0, Int(floor(cy - reach)))
            let y1 = min(self.height - 1, Int(ceil(cy + reach)))
            guard x0 <= x1 && y0 <= y1 else { return }
            let rPx = max(0.8, rx * ppu), ryPx = max(0.8, ry * ppu)
            let phase = ChristmasSceneRenderer.random(seed + 2) * 6.28

            for py in y0...y1 {
                let dy = Double(py) + 0.5 - cy
                for px in x0...x1 {
                    let dx = Double(px) + 0.5 - cx
                    let lx = (dx * ca + dy * sa) / rPx
                    let ly = (-dx * sa + dy * ca) / ryPx
                    let normDist = hypot(lx, ly)
                    guard normDist < 1.18 else { continue }
                    let edge = min(1, max(0, (1.16 - normDist) / 0.44))
                    let bristle = 0.80 + 0.14 * sin(ly * 6.5 + phase) + 0.06 * cos(lx * 11.0 - phase)
                    let rawCov = opacity * edge * bristle
                    guard rawCov > 0.015 else { continue }
                    let edgeZone = max(0, normDist - 0.36) / 0.80
                    let toothInfluence = min(1, 0.20 + dryness * 0.55 + edgeZone * 0.78)
                    let tooth = paperTooth(px, py)
                    let grain = min(1, max(0, (tooth - (1 - rawCov) * 0.86 + 0.30) / 0.36))
                    let alpha = Float(min(0.97, rawCov * ((1 - toothInfluence) + toothInfluence * grain)))
                    guard alpha > 0.01 else { continue }
                    let idx = py * self.width + px
                    let inv = 1 - alpha
                    r[idx] = sr * alpha + r[idx] * inv
                    g[idx] = sg * alpha + g[idx] * inv
                    b[idx] = sb * alpha + b[idx] * inv
                    a[idx] = alpha + a[idx] * inv
                }
            }
        }

        /// Fill a closed storybook contour (midpoint-quadratic loop) with rough
        /// hand-painted gouache texture: coarse paper tooth, diagonal brush ridges,
        /// and soft dry-brush edge breakup (no sterile vector cutouts).
        mutating func fillLoop(_ points: [Point], pigment: RGB, opacity: Double = 1.0,
                               dryness: Double = 0.36, brushAngle: Double = 0.45, seed: Int) {
            guard points.count >= 3 else { return }
            // Subdivide midpoint-quadratic loop into a smooth closed polygon in pixel space.
            var poly: [Point] = []
            poly.reserveCapacity(points.count * 4)
            for i in points.indices {
                let pPrev = points[(i + points.count - 1) % points.count]
                let p = points[i]
                let pNext = points[(i + 1) % points.count]
                let a = (pPrev + p) * 0.5
                let b = (p + pNext) * 0.5
                for s in 0..<4 {
                    let t = Double(s) / 4.0
                    let u = 1 - t
                    let q = a * (u * u) + p * (2 * u * t) + b * (t * t)
                    poly.append(Point((q.x - minX) * ppu, (q.y - minY) * ppu))
                }
            }
            var minPx = Double.infinity, minPy = Double.infinity
            var maxPx = -Double.infinity, maxPy = -Double.infinity
            for v in poly {
                minPx = min(minPx, v.x); maxPx = max(maxPx, v.x)
                minPy = min(minPy, v.y); maxPy = max(maxPy, v.y)
            }
            let x0 = max(0, Int(floor(minPx - 2)))
            let x1 = min(self.width - 1, Int(ceil(maxPx + 2)))
            let y0 = max(0, Int(floor(minPy - 2)))
            let y1 = min(self.height - 1, Int(ceil(maxPy + 2)))
            guard x0 <= x1 && y0 <= y1 else { return }

            let toneVar = 0.96 + 0.08 * ChristmasSceneRenderer.random(seed + 1)
            let col = pigment.scaled(toneVar)
            let sr = Float(col.r), sg = Float(col.g), sb = Float(col.b)
            let ca = cos(brushAngle), sa = sin(brushAngle)
            let bPhase = ChristmasSceneRenderer.random(seed + 2) * 6.28
            let n = poly.count

            for py in y0...y1 {
                let y = Double(py) + 0.5
                for px in x0...x1 {
                    let x = Double(px) + 0.5
                    var inside = false
                    var minDist2 = Double.infinity
                    var j = n - 1
                    for i in 0..<n {
                        let vi = poly[i], vj = poly[j]
                        if ((vi.y > y) != (vj.y > y)) &&
                            (x < (vj.x - vi.x) * (y - vi.y) / (vj.y - vi.y) + vi.x) {
                            inside.toggle()
                        }
                        let ex = vj.x - vi.x, ey = vj.y - vi.y
                        let len2 = max(1e-8, ex * ex + ey * ey)
                        let proj = min(1, max(0, ((x - vi.x) * ex + (y - vi.y) * ey) / len2))
                        let dx = x - (vi.x + proj * ex), dy = y - (vi.y + proj * ey)
                        let d2 = dx * dx + dy * dy
                        if d2 < minDist2 { minDist2 = d2 }
                        j = i
                    }
                    let edgeDist = sqrt(minDist2)
                    guard inside || edgeDist < 1.35 else { continue }
                    let signedDist = inside ? edgeDist : -edgeDist
                    let tooth = paperTooth(px, py)
                    // Rough organic hand-painted perimeter: paper tooth breaks up the exact edge.
                    let roughShift = (tooth - 0.5) * (1.2 + 1.6 * dryness)
                    let edge = min(1, max(0, (signedDist + 0.85 + roughShift) / 1.55))
                    guard edge > 0.015 else { continue }
                    let across = (x * (-sa) + y * ca) * 0.42
                    let bristle = 0.86 + 0.09 * sin(across + bPhase) + 0.05 * cos(across * 2.1 - bPhase)
                    let interiorGrain = 0.84 + 0.16 * tooth
                    let rawCov = opacity * edge * bristle * ((1 - dryness * 0.5) + dryness * 0.5 * interiorGrain)
                    let alpha = Float(min(0.98, rawCov))
                    guard alpha > 0.01 else { continue }
                    let idx = py * self.width + px
                    let dstA = a[idx]
                    let inv = 1 - alpha
                    let pickup: Float = dstA > 0.15 ? 0.12 : 0.0
                    let pr = sr * (1 - pickup) + (dstA > 0.01 ? (r[idx] / dstA) * pickup : 0)
                    let pg = sg * (1 - pickup) + (dstA > 0.01 ? (g[idx] / dstA) * pickup : 0)
                    let pb = sb * (1 - pickup) + (dstA > 0.01 ? (b[idx] / dstA) * pickup : 0)
                    r[idx] = pr * alpha + r[idx] * inv
                    g[idx] = pg * alpha + g[idx] * inv
                    b[idx] = pb * alpha + b[idx] * inv
                    a[idx] = alpha + dstA * inv
                }
            }
        }

        /// Paint one cozy, choppy short-dabbed cartoon gouache tuft (used for mid
        /// and outer bough clusters — short rough brushstrokes, never long stripes!).
        mutating func paintShortDabTuft(origin: Point, tip: Point, arch: Double,
                                        dabLength: Double, fatness: Double,
                                        palette: GouachePalette, litBoost: Double, seed: Int) {
            let span = tip - origin
            let len = hypot(span.x, span.y)
            guard len > 1e-4 else { return }
            let dir = span / len
            let perp = Point(-dir.y, dir.x)
            let upOffset = Point(0, fatness * 0.22)
            let downOffset = Point(0, -fatness * 0.22)

            // 1. Short shadowed gouache dabs underneath.
            strokeShortDabs(from: origin + downOffset * 0.85,
                            to: tip + downOffset * 0.65,
                            bow: arch * 0.9, dabLength: dabLength * 1.05, width: fatness * 1.06,
                            pigment: palette.deepFir, opacity: 0.94, dryness: 0.36, seed: seed &+ 3)

            // 2. Short overlapping spruce-green body dabs.
            strokeShortDabs(from: origin, to: tip + upOffset * 0.25,
                            bow: arch * 1.05, dabLength: dabLength, width: fatness * 0.94,
                            pigment: palette.fir, opacity: 0.92, dryness: 0.42, seed: seed &+ 17)
            strokeShortDabs(from: origin + upOffset * 0.35, to: tip + upOffset * 0.48,
                            bow: arch * 1.10, dabLength: dabLength * 0.90, width: fatness * 0.82,
                            pigment: palette.moss, opacity: 0.88, dryness: 0.48, seed: seed &+ 31)

            // 3. Cheerful short dry-brush sunlit sage dabs along upper edge & outer tip.
            let baseAngle = atan2(dir.y, dir.x)
            for k in 0..<3 {
                let dk = seed &+ 101 &+ k &* 29
                let frac = 0.42 + Double(k) * 0.26
                let fan = (Double(k) - 1.0) * 0.38 + (ChristmasSceneRenderer.random(dk) - 0.5) * 0.24
                let a = baseAngle + fan
                let d = Point(cos(a), sin(a))
                let spot = origin + (tip - origin) * frac + upOffset * (0.52 + 0.16 * Double(k))
                    + perp * ((ChristmasSceneRenderer.random(dk + 4) - 0.5) * fatness * 0.35)
                let shortLen = dabLength * (0.72 + 0.36 * ChristmasSceneRenderer.random(dk + 1))
                let isLight = litBoost > 0.36 || k == 2
                let pig: RGB = isLight
                    ? (k == 2 && litBoost > 0.55 ? palette.brightSage : palette.sage)
                    : palette.moss
                strokeGouache(from: spot - d * (shortLen * 0.35),
                              to: spot + d * (shortLen * 0.65),
                              bow: (ChristmasSceneRenderer.random(dk + 2) - 0.5) * 0.20,
                              width: fatness * (0.58 + 0.18 * ChristmasSceneRenderer.random(dk + 3)),
                              pigment: pig, opacity: isLight ? 0.85 : 0.90,
                              dryness: 0.66, seed: dk)
            }
        }

        func makeImage() -> CGImage {
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            for i in 0..<(width * height) {
                let alpha = min(1, max(0, a[i]))
                let o = i * 4
                bytes[o]     = UInt8(min(255, max(0, Int(r[i] * 255 + 0.5))))
                bytes[o + 1] = UInt8(min(255, max(0, Int(g[i] * 255 + 0.5))))
                bytes[o + 2] = UInt8(min(255, max(0, Int(b[i] * 255 + 0.5))))
                bytes[o + 3] = UInt8(min(255, max(0, Int(alpha * 255 + 0.5))))
            }
            let data = Data(bytes) as CFData
            let provider = CGDataProvider(data: data)!
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
            return CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: width * 4, space: colorSpace, bitmapInfo: bitmapInfo,
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
            )!
        }
    }

    private static let dayBoughs: [[NeedleCluster]] = buildBoughSprites(dusk: 0)
    private static let nightBoughs: [[NeedleCluster]] = buildBoughSprites(dusk: 1)

    private static func buildBoughSprites(dusk: Double) -> [[NeedleCluster]] {
        let palette = GouachePalette.forDusk(dusk)
        let ppu = 340.0

        func bakeCluster(pivot: Point, side: Double, reach: Double,
                         phase: Double, stiffness: Double,
                         bounds: (minX: Double, minY: Double, maxX: Double, maxY: Double),
                         seed: Int, paint: (inout GouacheCanvas) -> Void) -> NeedleCluster {
            let pad = 0.052
            let x0 = bounds.minX - pad, y0 = bounds.minY - pad
            let x1 = bounds.maxX + pad, y1 = bounds.maxY + pad
            var canvas = GouacheCanvas(minX: x0, minY: y0, maxX: x1, maxY: y1, ppu: ppu, grainSeed: seed)
            paint(&canvas)
            let rect = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
            return NeedleCluster(pivot: pivot, rect: rect, side: side, reach: reach,
                                 phase: phase, stiffness: stiffness, image: canvas.makeImage())
        }

        // Paint a natural outward-growing evergreen bough using layered SHORT, rough
        // gouache strokes following the branch's true outward growth direction
        // (slightly longer near the trunk, shorter & chubbier toward the outer tip!).
        func paintOutwardBough(_ c: inout GouacheCanvas, origin: Point, tip: Point,
                               arch: Double, fatness: Double, dabLen: Double,
                               litBoost: Double, seed: Int) {
            let span = tip - origin
            let len = hypot(span.x, span.y)
            guard len > 1e-4 else { return }
            let dir = span / len
            let perp = Point(-dir.y, dir.x)
            let upOff = Point(0, fatness * 0.22)
            let downOff = Point(0, -fatness * 0.22)

            // 1. Shadowed underside short dabs following natural outward bough growth.
            c.strokeShortDabs(from: origin + downOff * 0.85,
                              to: tip + downOff * 0.60 - dir * (len * 0.04),
                              bow: arch * 0.85, dabLength: dabLen * 1.05, width: fatness * 1.06,
                              pigment: palette.deepFir, opacity: 0.95, dryness: 0.34, seed: seed &+ 3)

            // 2. Plump overlapping spruce-green body dabs growing outward.
            c.strokeShortDabs(from: origin + perp * (fatness * 0.08),
                              to: tip + perp * (fatness * 0.10),
                              bow: arch, dabLength: dabLen, width: fatness * 0.94,
                              pigment: palette.fir, opacity: 0.93, dryness: 0.38, seed: seed &+ 11)
            c.strokeShortDabs(from: origin + upOff * 0.28,
                              to: tip + upOff * 0.42,
                              bow: arch * 1.05, dabLength: dabLen * 0.88, width: fatness * 0.82,
                              pigment: palette.moss, opacity: 0.89, dryness: 0.44, seed: seed &+ 23)

            // 3. Sunlit upper-edge short dabs + 2 chubby outer-tip sprigs fanning outward.
            c.strokeShortDabs(from: origin + upOff * 0.56 + dir * (len * 0.10),
                              to: tip + upOff * 0.58 - dir * (len * 0.05),
                              bow: arch * 1.05, dabLength: dabLen * 0.78, width: fatness * 0.64,
                              pigment: litBoost > 0.45 ? palette.sage : palette.moss,
                              opacity: 0.84, dryness: 0.54, seed: seed &+ 37)

            let baseAngle = atan2(dir.y, dir.x)
            for k in 0..<2 {
                let dk = seed &+ 101 &+ k &* 29
                let fan = (k == 0 ? -0.28 : 0.30) + (random(dk) - 0.5) * 0.14
                let a = baseAngle + fan
                let d = Point(cos(a), sin(a))
                let spot = tip - dir * (len * 0.18) + perp * ((k == 0 ? -0.12 : 0.12) * fatness)
                let shortLen = min(dabLen * 0.92, fatness * (0.85 + 0.32 * random(dk + 1)))
                let isTop = d.y > -0.05 || k == 1
                let pig: RGB = isTop && litBoost > 0.36
                    ? (k == 1 ? palette.brightSage : palette.sage)
                    : palette.moss
                c.strokeGouache(from: spot, to: spot + d * shortLen,
                                bow: (random(dk + 2) - 0.5) * 0.16,
                                width: fatness * (0.60 + 0.14 * random(dk + 3)),
                                pigment: pig, opacity: isTop ? 0.86 : 0.92,
                                dryness: 0.64, seed: dk)
            }
        }

        return ChristmasTreeBough.tiers.enumerated().map { i, bough in
            func p(_ u: Double, _ v: Double) -> Point { bough.point(u, v) }
            let fat = 0.041 - 0.0048 * Double(i)
            let twigCount = i < 2 ? 9 : 5
            // Cap Tier 3 cleanly below the star's bottom notch (y ≈ 0.658) so zero
            // green brushstrokes ever climb onto the star!
            let topCapV = i == 3 ? 0.84 : 0.94
            var clusters: [NeedleCluster] = []

            // 1. Steady trunk-hugging inner conifer body + inner half of all boughs
            // (reach = 0.09 -> rock-solid near trunk, zero holes, natural outward growth!).
            let corePivot = p(0, 0.26)
            var cMinX = p(-0.74, -0.15).x, cMaxX = p(0.74, -0.15).x
            var cMinY = p(0, -0.15).y, cMaxY = i == 3 ? 0.684 : p(0, topCapV).y
            for side in [-1.0, 1.0] {
                for tIdx in 0..<twigCount {
                    let (end, level, _, tipRise) = bough.twig(side: side, index: tIdx)
                    let midPt = p(side * (end * 0.78), min(topCapV - 0.04, level + tipRise * 0.5))
                    cMinX = min(cMinX, midPt.x); cMaxX = max(cMaxX, midPt.x)
                    cMinY = min(cMinY, midPt.y); cMaxY = max(cMaxY, midPt.y)
                }
            }
            clusters.append(bakeCluster(
                pivot: corePivot, side: 0, reach: 0.09,
                phase: Double(i) * 1.15, stiffness: 0.85,
                bounds: (cMinX, cMinY, cMaxX, cMaxY),
                seed: i * 911 + 13
            ) { c in
                // Outward-growing overlapping gouache boughs from trunk out to ~74% span.
                let rows = i < 3 ? 6 : 4
                for r in 0..<rows {
                    let v = -0.05 + Double(r) * ((topCapV - 0.08) / Double(rows))
                    let span = (1.0 - 0.62 * max(0, v)) * 0.66
                    for s in [-1.0, 1.0] {
                        let k = i * 313 + r * 43 + (s < 0 ? 7 : 23)
                        let origin = p(0, min(topCapV - 0.03, v + 0.14))
                        let tip = p(s * span, min(topCapV - 0.06, v - 0.02 + 0.04 * random(k)))
                        // Natural slightly-drooping outward arch (negative for right, positive for left).
                        c.strokeShortDabs(from: origin, to: tip, bow: -s * 0.06,
                                          dabLength: 0.046, width: fat * 1.28,
                                          pigment: r == 0 ? palette.deepFir : palette.fir,
                                          opacity: 0.96, dryness: 0.30, seed: k)
                        c.strokeShortDabs(from: origin + Point(0, 0.007),
                                          to: tip + Point(-s * 0.010, 0.008),
                                          bow: -s * 0.05, dabLength: 0.040, width: fat * 0.98,
                                          pigment: s < 0 ? palette.moss : palette.fir,
                                          opacity: 0.88, dryness: 0.38, seed: k &+ 17)
                    }
                }
                // Bridge inner stems of EVERY twig smoothly out to its outer-tip hinge so
                // no outer cluster can ever look detached from the core!
                for side in [-1.0, 1.0] {
                    for tIdx in 0..<twigCount {
                        let (end, level, stem, tipRise) = bough.twig(side: side, index: tIdx)
                        let bk = i * 487 + tIdx * 61 + (side < 0 ? 11 : 41)
                        let vStart = min(topCapV - 0.05, level + 0.14)
                        let vMid = min(topCapV - 0.06, level + tipRise * 0.55)
                        let o = p(side * (stem * 0.48), vStart)
                        let m = p(side * (end * 0.74), vMid)
                        c.strokeShortDabs(from: o, to: m, bow: -side * 0.05,
                                          dabLength: 0.038, width: fat * 1.02,
                                          pigment: tIdx.isMultiple(of: 2) ? palette.fir : palette.deepFir,
                                          opacity: 0.94, dryness: 0.36, seed: bk)
                    }
                }
                // Soft central trunk-cover dabs (outward-angled, never vertical lines!).
                for k in 0..<4 {
                    let v = -0.06 + Double(k) * ((topCapV - 0.08) / 4.0)
                    let ck = i * 419 + k * 29
                    let dirSign = k.isMultiple(of: 2) ? 1.0 : -1.0
                    c.strokeGouache(from: p(-0.08 * dirSign, min(topCapV - 0.04, v + 0.08)),
                                    to: p(0.10 * dirSign, min(topCapV - 0.06, v - 0.02)),
                                    bow: 0.08, width: fat * 1.24,
                                    pigment: k.isMultiple(of: 2) ? palette.fir : palette.moss,
                                    opacity: 0.94, dryness: 0.34, seed: ck)
                }
                // On Tier 3, paint a snug pointed conifer leader tip reaching right up
                // into the star's bottom V-notch (y = 0.656..0.676, tucked behind paintStar)
                // so the star sits firmly mounted on the treetop with zero floating gap!
                if i == 3 {
                    let apexBase = Point(-0.011, 0.630)
                    let apexTip = Point(-0.011, 0.674)
                    c.strokeGouache(from: apexBase + Point(-0.018, 0), to: apexTip,
                                    bow: 0.05, width: 0.022, pigment: palette.deepFir,
                                    opacity: 0.98, dryness: 0.34, seed: 941)
                    c.strokeGouache(from: apexBase + Point(0.018, 0), to: apexTip,
                                    bow: -0.05, width: 0.022, pigment: palette.fir,
                                    opacity: 0.96, dryness: 0.36, seed: 947)
                    c.dabOval(center: Point(-0.011, 0.655), rx: 0.020, ry: 0.018, angle: 0.08,
                              pigment: palette.moss, opacity: 0.92, dryness: 0.42, seed: 953)
                }
            })

            // 2. Small, natural outward-growing outer bough-tip tufts!
            // Grouped snugly in pairs (Tiers 0-1) or singles (Tiers 2-3), pivoted
            // at the mid-outer branch elbow (60% out) with SHORT rough gouache dabs
            // following the real branch growth direction — zero horizontal bars,
            // zero vertical streaks, and EVERY snow shelf sits cleanly on lush green!
            let groupStep = i < 2 ? 2 : 1
            for side in [-1.0, 1.0] {
                var j = 0
                while j < twigCount {
                    let endJ = min(twigCount, j + groupStep)
                    let key = i * 677 + j * 83 + (side < 0 ? 19 : 53)
                    var minX = Double.infinity, minY = Double.infinity
                    var maxX = -Double.infinity, maxY = -Double.infinity
                    var lobes: [(origin: Point, tip: Point, arch: Double, key: Int, lit: Double)] = []
                    var pivotSum = Point.zero

                    for tIdx in j..<endJ {
                        let (end, level, stem, tipRise) = bough.twig(side: side, index: tIdx)
                        let bk = i * 521 + tIdx * 89 + (side < 0 ? 17 : 73)
                        let vO = min(topCapV - 0.05, level + 0.13)
                        let vT = min(topCapV - 0.06, level + tipRise * 0.62)
                        let origin = p(side * max(stem * 0.72, end * 0.56), vO)
                        let tip = p(side * (end + 0.02), vT)
                        let lit = (side < 0 ? 0.72 : 0.42) + 0.18 * (Double(tIdx) / Double(twigCount))
                        // Subtle natural droop instead of upward banana curl!
                        lobes.append((origin, tip, -side * (0.04 + 0.05 * random(bk)), bk, lit))
                        pivotSum += origin
                        minX = min(minX, origin.x, tip.x); maxX = max(maxX, origin.x, tip.x)
                        minY = min(minY, origin.y, tip.y); maxY = max(maxY, origin.y, tip.y)
                    }
                    let pivot = pivotSum / Double(lobes.count)
                    let reach = min(0.95, 0.62 + 0.33 * (Double(twigCount - j) / Double(twigCount)))
                    let phase = random(key + 7) * 2 * .pi
                    let stiff = 0.80 + 0.40 * random(key + 11)

                    clusters.append(bakeCluster(
                        pivot: pivot, side: side, reach: reach, phase: phase, stiffness: stiff,
                        bounds: (minX, minY, maxX, maxY), seed: key
                    ) { c in
                        for lobe in lobes {
                            paintOutwardBough(&c, origin: lobe.origin, tip: lobe.tip,
                                              arch: lobe.arch, fatness: fat * 0.90,
                                              dabLen: 0.028 - 0.002 * Double(i),
                                              litBoost: lobe.lit, seed: lobe.key)
                        }
                    })
                    j = endJ
                }
            }

            // 3. Lush overlapping front scalloped gouache boughs (natural outward-downward
            // growth across the belly — stopping cleanly below the star on Tier 3!).
            let frontSpecs: [(u: Double, v: Double, dirU: Double, dirV: Double, lit: Double)] = switch i {
            case 0: [(-0.36, 0.22, -0.26, -0.14, 0.84), (-0.06, 0.28, -0.06, -0.16, 0.68), (0.24, 0.24, 0.22, -0.14, 0.46)]
            case 1: [(-0.32, 0.28, -0.22, -0.14, 0.86), (0.04, 0.34, 0.06, -0.15, 0.62), (0.32, 0.24, 0.20, -0.13, 0.44)]
            case 2: [(-0.24, 0.32, -0.18, -0.14, 0.88), (0.18, 0.30, 0.16, -0.13, 0.54)]
            default: [(-0.14, 0.38, -0.14, -0.12, 0.88), (0.12, 0.42, 0.14, -0.12, 0.60)]
            }
            for (fIdx, spec) in frontSpecs.enumerated() {
                let fk = i * 829 + fIdx * 107 + 37
                let origin = p(spec.u, min(topCapV - 0.06, spec.v + 0.09))
                let tip = p(spec.u + spec.dirU, min(topCapV - 0.08, spec.v + spec.dirV))
                let side: Double = spec.u < -0.08 ? -1 : spec.u > 0.08 ? 1 : 0
                clusters.append(bakeCluster(
                    pivot: origin, side: side, reach: 0.36 + 0.22 * abs(spec.u),
                    phase: random(fk + 3) * 2 * .pi, stiffness: 0.84 + 0.28 * random(fk + 5),
                    bounds: (min(origin.x, tip.x), min(origin.y, tip.y), max(origin.x, tip.x), max(origin.y, tip.y)),
                    seed: fk
                ) { c in
                    paintOutwardBough(&c, origin: origin, tip: tip, arch: -side * 0.06,
                                      fatness: fat * 0.84, dabLen: 0.030,
                                      litBoost: spec.lit, seed: fk)
                })
            }

            return clusters
        }
    }

    private func canopy(in tree: GraphicsContext, motion: ChristmasTreeSnowFrame,
                        time: Double, lighting: TreeLighting) {
        let useNight = dusk > 0.02
        let useDay = dusk < 0.98

        func drawTier(_ index: Int, into target: inout GraphicsContext) {
            let pose = motion.tiers[index]
            let flex = motion.twigs.indices.contains(index) ? motion.twigs[index] : ChristmasTreeTwigFlex()
            let at = pose.point(.zero)
            var tierCtx = target
            tierCtx.translateBy(x: at.x, y: at.y)
            tierCtx.rotate(by: .radians(pose.rotation))
            tierCtx.scaleBy(x: pose.spread, y: 1)

            let dayList = Self.dayBoughs[index]
            let nightList = useNight ? Self.nightBoughs[index] : dayList
            for cIdx in dayList.indices {
                let dc = dayList[cIdx]
                let baseBend = dc.side < 0 ? flex.leftBend : dc.side > 0 ? flex.rightBend : 0.5 * (flex.leftBend + flex.rightBend)
                let baseFlut = dc.side < 0 ? flex.leftFlutter : dc.side > 0 ? flex.rightFlutter : 0.5 * (flex.leftFlutter + flex.rightFlutter)
                let r2 = dc.reach * dc.reach
                let subFreq = 1.25 + 0.55 * dc.stiffness
                let phaseLag = sin(dc.phase + time * subFreq * 2.0)
                let subJiggle = baseFlut * r2 * (0.45 + 0.55 * phaseLag) * dc.stiffness
                let breeze = 0.010 * r2 * sin(time * subFreq + dc.phase)
                let rawAngle = baseBend * r2 * 0.55 * dc.stiffness + subJiggle + breeze
                let localAngle = min(0.11, max(-0.11, rawAngle))

                var branch = tierCtx
                branch.translateBy(x: dc.pivot.x, y: dc.pivot.y)
                branch.rotate(by: .radians(localAngle))
                branch.translateBy(x: -dc.pivot.x, y: -dc.pivot.y)

                if !useNight {
                    branch.draw(Image(decorative: dc.image, scale: 1), in: dc.rect)
                } else if !useDay {
                    branch.draw(Image(decorative: nightList[cIdx].image, scale: 1), in: dc.rect)
                } else {
                    branch.draw(Image(decorative: dc.image, scale: 1), in: dc.rect)
                    branch.opacity = dusk
                    branch.draw(Image(decorative: nightList[cIdx].image, scale: 1), in: dc.rect)
                }
            }
        }

        if dusk > 0.03 {
            // Single shared offscreen Metal LayerTask for the entire canopy
            // (cuts 4 per-tier offscreen render passes down to 1 while keeping
            // all starlight & bulb strokes cleanly `.sourceAtop`-clipped to pine needles).
            tree.drawLayer { litLayer in
                var mutableLayer = litLayer
                for index in ChristmasTreeBough.tiers.indices {
                    drawTier(index, into: &mutableLayer)
                }
                mutableLayer.blendMode = .sourceAtop
                for index in ChristmasTreeBough.tiers.indices {
                    let pose = motion.tiers[index]
                    let at = pose.point(.zero)
                    var lightCtx = mutableLayer
                    lightCtx.translateBy(x: at.x, y: at.y)
                    lightCtx.rotate(by: .radians(pose.rotation))
                    lightCtx.scaleBy(x: pose.spread, y: 1)
                    treeLight(in: lightCtx, tier: index, pose: pose, lighting: lighting)
                }
            }
        } else {
            var mutableTree = tree
            for index in ChristmasTreeBough.tiers.indices {
                drawTier(index, into: &mutableTree)
            }
        }
    }

    // Hand-painted rough gouache snow tufts (cached once for day, night, and 3 lit
    // night colors — eliminates ~18 per-frame GPU `drawLayer` offscreen switches!).
    private static let daySnowStamps: [CGImage] = buildSnowStamps(dusk: 0)
    private static let nightSnowStamps: [CGImage] = buildSnowStamps(dusk: 1)
    private static let litSnowWarmStamps: [CGImage] = buildSnowStamps(dusk: 1, litTint: RGB(1.00, 0.90, 0.62))
    private static let litSnowRedStamps: [CGImage] = buildSnowStamps(dusk: 1, litTint: RGB(1.00, 0.52, 0.42))
    private static let litSnowTealStamps: [CGImage] = buildSnowStamps(dusk: 1, litTint: RGB(0.52, 0.98, 0.92))

    private static func buildSnowStamps(dusk: Double, litTint: RGB? = nil) -> [CGImage] {
        let baseShade = rgb(of: .shade, dusk: dusk)
        let basePowder = rgb(of: .powder, dusk: dusk)
        let basePaper = rgb(of: .paper, dusk: dusk)
        func blend(_ base: RGB, _ tint: RGB, amount: Double) -> RGB {
            RGB(min(1, base.r + (tint.r - base.r) * amount),
                min(1, base.g + (tint.g - base.g) * amount),
                min(1, base.b + (tint.b - base.b) * amount))
        }
        let shadeCol = litTint.map { blend(baseShade, $0, amount: 0.34) } ?? baseShade
        let powderCol = litTint.map { blend(basePowder, $0, amount: 0.66) } ?? basePowder
        let paperCol = litTint.map { blend(basePaper, $0.scaled(1.12), amount: 0.86) } ?? basePaper
        return (0..<16).map { index in
            let key = index * 31
            let mound = 0.48 + 0.55 * random(key)
            let crest = -0.58 + 1.04 * random(key + 1)
            let rim = [
                Point(-1, -0.11), Point(-0.77, 0.53), Point(-0.55, 0.37),
                Point(crest, mound + 0.33), Point(0.37, 0.52), Point(0.60, 0.84),
                Point(0.87, 0.28), Point(1.03, 0.12)
            ]
            let shadePoly = rim + [
                Point(0.88, -0.54), Point(0.38, -0.45), Point(0.19, -1),
                Point(-0.31, -0.69), Point(-0.75, -0.78), Point(-1.04, -0.44)
            ]
            let powderPoly = rim + [
                Point(0.80, -0.23), Point(0.27, -0.12), Point(-0.15, -0.59),
                Point(-0.77, -0.24), Point(-0.93, -0.43)
            ]
            var c = GouacheCanvas(minX: -1.30, minY: -1.25, maxX: 1.30, maxY: 1.35, ppu: 26, grainSeed: key &+ 17)
            c.fillLoop(shadePoly, pigment: shadeCol, opacity: 0.94, dryness: 0.52, brushAngle: 0.2, seed: key)
            c.fillLoop(powderPoly, pigment: powderCol, opacity: 0.90, dryness: 0.56, brushAngle: -0.15, seed: key &+ 7)
            // Chunky rough dry-brush white/lit snow crown dabs.
            for n in 0..<4 {
                let u = -0.62 + Double(n) * 0.42 + (random(key + 2 + n) - 0.5) * 0.18
                let y = 0.25 + 0.30 * (1 - abs(u))
                c.dabOval(center: Point(u, y), rx: 0.42, ry: 0.32, angle: (random(key + 11 + n) - 0.5) * 0.5,
                          pigment: paperCol, opacity: 0.92, dryness: 0.60, seed: key &+ n &* 13)
            }
            return c.makeImage()
        }
    }

    private func branchSnow(_ patches: [ChristmasTreeSnowPatch], in canvas: GraphicsContext,
                            base: Point, lighting: TreeLighting) {
        let stamps = dusk > 0.5 ? Self.nightSnowStamps : Self.daySnowStamps
        let stampRect = CGRect(x: -1.30, y: -1.25, width: 2.60, height: 2.60)
        for patch in patches where patch.radii.x > 0 && patch.radii.y > 0 {
            let stampIdx = Int(patch.seed % UInt64(stamps.count))
            let img = stamps[stampIdx]
            var center = base + (patch.center - base) * Self.treeScale
            if !patch.isStar {
                // Seat branch snow snugly inward and down onto the actual green boughs
                // so no outer snow puff ever looks detached or floating off a tip.
                let inwardPull = patch.tier == 3 ? 0.16 : 0.09
                center.x = base.x + (center.x - base.x) * (1 - inwardPull)
                center.y -= (patch.tier == 3 ? 0.012 : 0.008) * Self.treeScale
            }
            // Keep branch snow compact & nestled onto the needles (not floating balls!).
            let rx = patch.radii.x * Self.treeScale * (patch.isStar ? 0.92 : 0.80)
            let ry = patch.radii.y * Self.treeScale * (patch.isStar ? 0.92 : 0.96)
            var mark = canvas
            mark.translateBy(x: center.x, y: center.y)
            mark.rotate(by: .radians(patch.rotation))
            mark.scaleBy(x: rx, y: ry)
            mark.draw(Image(decorative: img, scale: 1), in: stampRect)
            if dusk > 0.03 {
                let response: (value: Double, tint: V3, dir: Point)
                if patch.isStar {
                    response = (0.82, V3(1.0, 0.94, 0.70), Point(0, -1))
                } else {
                    let q = lighting.local(patch.center - lighting.base, z: 0)
                    response = lighting.scatterSample(at: Point(q.x, q.y), bulbReachScale: 1.0)
                }
                let v = min(1, max(0, response.value))
                let litAlpha = min(0.92, pow(v, 1.12) * 0.96 * dusk)
                if litAlpha > 0.05 {
                    let litTable: [CGImage]
                    if response.tint.z > response.tint.x * 0.88 && response.tint.y > 0.72 {
                        litTable = Self.litSnowTealStamps
                    } else if response.tint.y < response.tint.x * 0.62 {
                        litTable = Self.litSnowRedStamps
                    } else {
                        litTable = Self.litSnowWarmStamps
                    }
                    mark.opacity = litAlpha
                    mark.draw(Image(decorative: litTable[stampIdx], scale: 1), in: stampRect)
                }
            }
        }
    }

    private func vignette(_ cap: [ChristmasSnowSample], in canvas: GraphicsContext,
                          lighting: TreeLighting, motion: ChristmasTreeSnowFrame,
                          parcels: ChristmasGiftSnowFrame,
                          ornaments: [ChristmasOrnamentPose],
                          settled: [ChristmasSettledFlake],
                          lights: [(pos: Point, tint: RGB, reach: Double, strength: Double)],
                          time: Double) {
        let base = motion.base

        // Trunk tilt is inherited by all four joints; each tier then gets
        // its own continuous curved spine, rotation, stretch and outer-twig whip.
        var treeCanvas = canvas
        treeCanvas.translateBy(x: base.x, y: base.y)
        treeCanvas.scaleBy(x: Self.treeScale, y: Self.treeScale)
        treeCanvas.rotate(by: .radians(-motion.lean))
        trunkLight(in: treeCanvas, motion: motion, lighting: lighting)
        // Compute the snowbank rim profile once and share it across bank + groundLight.
        let bankRims = rims(cap)
        bank(bankRims, in: canvas)
        if bankRims.count > 2 {
            let bankClip = Self.bankBand(bankRims, low: 0.05, high: 0.99, broken: 0.16)
            groundLight(in: canvas, bank: bankRims, clipShape: bankClip, lighting: lighting)
        }
        paintSettled(settled, in: canvas, lights: lights, filter: {
            if case .rim = $0.surface { return true }
            return false
        })
        for gift in parcels.gifts where gift.kind != .right {
            present(gift, wrapping: .init(gift, in: parcels), in: canvas, cap: cap, lighting: lighting)
        }

        canopy(in: treeCanvas, motion: motion, time: time, lighting: lighting)
        // Paint the star under the real snow layers. A falling cap kept its
        // paint and z-order on the exact tick it left the star or a bough.
        paintStar(in: treeCanvas, tier: motion.tiers[3], lighting: lighting)
        branchSnow(motion.attached, in: canvas, base: base, lighting: lighting)
        branchSnow(motion.airborne, in: canvas, base: base, lighting: lighting)
        paintSettled(settled, in: canvas, lights: lights, filter: {
            if case .tree = $0.surface { return true }
            return false
        })
        baubles(in: treeCanvas, motion: motion, ornaments: ornaments, lighting: lighting)
        for gift in parcels.gifts where gift.kind == .right {
            present(gift, wrapping: .init(gift, in: parcels), in: canvas, cap: cap, lighting: lighting)
        }
        paintSettled(settled, in: canvas, lights: lights, filter: {
            if case .gift = $0.surface { return true }
            return false
        })
    }

    // Thread-safe lazy cache for hand-painted rough gouache floor-gift sprites
    // (only the 1–3 active daily gift wrappings are ever baked!).
    private final class GiftSpriteCache: @unchecked Sendable {
        struct Key: Hashable {
            let paper: Int
            let ribbon: Int
            let motif: Int
            let isNight: Bool
        }
        private let lock = NSLock()
        private var store: [Key: (body: CGImage, bow: CGImage)] = [:]

        func sprites(for wrapping: ChristmasGiftWrapping, isNight: Bool) -> (body: CGImage, bow: CGImage) {
            let key = Key(paper: wrapping.paper.rawValue, ribbon: wrapping.ribbon.rawValue,
                          motif: wrapping.motif.rawValue, isNight: isNight)
            lock.lock()
            if let hit = store[key] {
                lock.unlock()
                return hit
            }
            lock.unlock()
            let built = ChristmasSceneRenderer.bakeGiftSprites(wrapping: wrapping, dusk: isNight ? 1 : 0)
            lock.lock()
            store[key] = built
            lock.unlock()
            return built
        }
    }

    private static let giftCache = GiftSpriteCache()
    private static let giftRect = CGRect(x: -0.68, y: -0.12, width: 1.36, height: 1.30)

    private static func bakeGiftSprites(wrapping: ChristmasGiftWrapping, dusk: Double) -> (body: CGImage, bow: CGImage) {
        let tint = rgb(of: wrapping.paper, dusk: dusk)
        let ribbon = rgb(of: wrapping.ribbon, dusk: dusk)
        let bark = rgb(of: .bark, dusk: dusk)
        let wood = rgb(of: .wood, dusk: dusk)
        let linen = rgb(of: .linen, dusk: dusk)
        let flame = rgb(of: .flame, dusk: dusk)
        let seed = wrapping.paper.rawValue * 97 + wrapping.ribbon.rawValue * 31 + wrapping.motif.rawValue * 17

        let front = [
            Point(-0.51, 0.015), Point(-0.51, 0.62), Point(-0.39, 0.66), Point(0.23, 0.57),
            Point(0.31, 0.54), Point(0.29, 0.01), Point(0.22, 0), Point(-0.45, 0)
        ]
        let side = [
            Point(0.21, 0), Point(0.26, 0.56), Point(0.48, 0.70), Point(0.54, 0.66),
            Point(0.52, 0.12), Point(0.49, 0.007), Point(0.28, 0)
        ]
        let top = ChristmasGift.lid + [
            Point(0.55, 0.67), Point(0.30, 0.53), Point(0.16, 0.535), Point(-0.48, 0.56)
        ]

        var body = GouacheCanvas(minX: -0.68, minY: -0.12, maxX: 0.68, maxY: 1.18, ppu: 76, grainSeed: seed &+ 5)
        body.dabOval(center: Point(0.01, 0.01), rx: 0.52, ry: 0.06, pigment: wood, opacity: 0.24, dryness: 0.60, seed: seed)
        body.fillLoop(side, pigment: tint, opacity: 0.98, dryness: 0.44, brushAngle: 1.1, seed: seed &+ 1)
        body.fillLoop(side, pigment: bark, opacity: 0.34 + 0.10 * dusk, dryness: 0.55, brushAngle: 0.8, seed: seed &+ 2)
        body.fillLoop(front, pigment: tint, opacity: 0.98, dryness: 0.44, brushAngle: 0.25, seed: seed &+ 3)
        body.fillLoop(top, pigment: tint, opacity: 0.98, dryness: 0.44, brushAngle: -0.25, seed: seed &+ 4)
        body.fillLoop(top, pigment: linen, opacity: 0.24 * (1 - dusk), dryness: 0.58, brushAngle: 0.1, seed: seed &+ 5)

        // Hand-painted wrapping motif (dots, stars, stripes, tartan)
        let mAlpha = wrapping.motif == .tartan ? 0.36 : wrapping.motif == .stripes ? 0.52 : 0.86
        switch wrapping.motif {
        case .dots:
            for (k, pt) in [Point(-0.35, 0.19), Point(0.14, 0.17), Point(0.08, 0.43),
                            Point(-0.35, 0.46), Point(0.19, 0.49)].enumerated() {
                body.dabOval(center: pt, rx: 0.042, ry: 0.036, pigment: ribbon, opacity: mAlpha, dryness: 0.52, seed: seed + k * 7)
            }
        case .stars:
            for (k, pt) in [Point(-0.35, 0.47), Point(0.12, 0.43), Point(0.06, 0.16)].enumerated() {
                body.strokeGouache(from: pt - Point(0, 0.08), to: pt + Point(0, 0.08), bow: 0.05,
                                   width: 0.036, pigment: ribbon, opacity: mAlpha, dryness: 0.52, seed: seed + k * 9)
                body.strokeGouache(from: pt - Point(0.075, 0), to: pt + Point(0.075, 0), bow: -0.05,
                                   width: 0.036, pigment: ribbon, opacity: mAlpha, dryness: 0.52, seed: seed + k * 9 + 1)
            }
        case .stripes:
            for (k, x) in [-0.43, -0.20, 0.03].enumerated() {
                body.strokeGouache(from: Point(x + 0.03, 0.07), to: Point(x + 0.18, 0.57), bow: 0.03,
                                   width: 0.058, pigment: ribbon, opacity: mAlpha, dryness: 0.54, seed: seed + k * 11)
            }
        case .tartan:
            for (k, x) in [-0.34, 0.10].enumerated() {
                body.strokeGouache(from: Point(x, 0.02), to: Point(x + 0.02, 0.61), bow: 0.02,
                                   width: 0.055, pigment: ribbon, opacity: mAlpha, dryness: 0.52, seed: seed + k * 13)
            }
            for (k, y) in [0.18, 0.44].enumerated() {
                body.strokeGouache(from: Point(-0.48, y + 0.02), to: Point(0.24, y - 0.02), bow: 0.02,
                                   width: 0.052, pigment: ribbon, opacity: mAlpha, dryness: 0.52, seed: seed + k * 15)
            }
        }

        // Hand-painted vertical, horizontal & lid silk ribbons
        body.fillLoop([Point(-0.20, 0.005), Point(-0.215, 0.61), Point(-0.115, 0.595), Point(-0.08, 0.001)],
                      pigment: ribbon, opacity: 0.96, dryness: 0.44, brushAngle: 1.5, seed: seed &+ 21)
        body.fillLoop([Point(-0.48, 0.30), Point(0.28, 0.253), Point(0.54, 0.39),
                       Point(0.53, 0.448), Point(0.28, 0.324), Point(-0.48, 0.37)],
                      pigment: ribbon, opacity: 0.96, dryness: 0.44, brushAngle: 0.1, seed: seed &+ 22)
        body.fillLoop([Point(-0.216, 0.57), Point(-0.041, 0.78), Point(0.069, 0.766), Point(-0.114, 0.559)],
                      pigment: ribbon, opacity: 0.96, dryness: 0.44, brushAngle: 0.6, seed: seed &+ 23)

        // Separate rough hand-painted bow sprite so snow on the lid sits UNDER the bow!
        var bowCanvas = GouacheCanvas(minX: -0.68, minY: -0.12, maxX: 0.68, maxY: 1.18, ppu: 76, grainSeed: seed &+ 77)
        let bowLoop = [
            Point(-0.12, 0.74), Point(-0.42, 0.86), Point(-0.33, 1.027),
            Point(-0.19, 1.004), Point(-0.052, 0.829), Point(0.133, 0.99),
            Point(0.272, 0.93), Point(0.242, 0.805), Point(-0.003, 0.744)
        ]
        bowCanvas.fillLoop(bowLoop.map { $0 + Point(0.008, -0.028) },
                           pigment: wood, opacity: 0.48, dryness: 0.55, seed: seed &+ 31)
        bowCanvas.fillLoop(bowLoop, pigment: ribbon, opacity: 0.97, dryness: 0.46, seed: seed &+ 32)
        bowCanvas.fillLoop([Point(-0.30, 0.935), Point(-0.055, 0.79), Point(-0.32, 0.869)],
                           pigment: wood, opacity: 0.38, dryness: 0.55, seed: seed &+ 33)
        bowCanvas.fillLoop([Point(0.17, 0.92), Point(0.18, 0.855), Point(-0.06, 0.78)],
                           pigment: wood, opacity: 0.38, dryness: 0.55, seed: seed &+ 34)
        bowCanvas.dabOval(center: Point(-0.066, 0.79), rx: 0.072, ry: 0.068,
                          pigment: ribbon, opacity: 0.98, dryness: 0.42, seed: seed &+ 35)
        bowCanvas.dabOval(center: Point(-0.08, 0.81), rx: 0.048, ry: 0.042,
                          pigment: flame, opacity: 0.34, dryness: 0.56, seed: seed &+ 36)

        return (body.makeImage(), bowCanvas.makeImage())
    }

    private func present(_ gift: ChristmasGift, wrapping: ChristmasGiftWrapping,
                         in canvas: GraphicsContext, cap: [ChristmasSnowSample], lighting: TreeLighting) {
        let light = lighting.gift(at: gift.anchor, size: gift.size, angle: gift.angle)
        let mirror = gift.scale.x < 0
        let sprites = Self.giftCache.sprites(for: wrapping, isNight: dusk > 0.5)
        var box = canvas
        box.translateBy(x: gift.anchor.x, y: gift.anchor.y)
        box.rotate(by: .radians(gift.angle))
        box.scaleBy(x: gift.scale.x, y: gift.scale.y)

        let sideAmount = mirror ? light.left : light.right
        let avgLight = max(light.front, sideAmount, light.top)
        box.draw(Image(decorative: sprites.body, scale: 1), in: Self.giftRect)
        if dusk > 0.03 && avgLight > 0.05 {
            let falloff = pow(min(1, avgLight), 0.95)
            // Tucked additive colored light dab directly inside the gift silhouette
            // (zero offscreen Metal LayerTask overhead while preserving ribbons & texture).
            let treeSideX: Double = (gift.azimuth < 0 ? 0.14 : -0.14) * (mirror ? -1 : 1)
            var glowCtx = box
            glowCtx.blendMode = .plusLighter
            glowCtx.opacity = min(0.36, dusk * falloff * 0.38)
            glowCtx.draw(Image(decorative: Self.lightDabSprite(for: light.tint), scale: 1),
                         in: CGRect(x: treeSideX - 0.36, y: 0.08, width: 0.72, height: 0.68))
        }
        powder(on: gift, in: box, light: max(light.top, avgLight * 0.88), tint: light.tint)
        box.draw(Image(decorative: sprites.bow, scale: 1), in: Self.giftRect)
        if dusk > 0.03 && avgLight > 0.06 {
            var bowGlow = box
            bowGlow.blendMode = .plusLighter
            bowGlow.opacity = min(0.28, dusk * pow(min(1, avgLight), 0.95) * 0.30)
            bowGlow.draw(Image(decorative: Self.lightDabSprite(for: light.tint), scale: 1),
                         in: CGRect(x: -0.26, y: 0.64, width: 0.52, height: 0.28))
        }
        coverFoot(of: gift, cap: cap, in: canvas)
    }

    /// The near bank can obscure wrapping, never lift the parcel. As the
    /// shoulder recedes the mask shrinks and reveals the same stationary foot.
    private func coverFoot(of gift: ChristmasGift, cap: [ChristmasSnowSample], in canvas: GraphicsContext) {
        guard gift.lift < 0.020 else { return }
        let seatFade = 1 - min(1, max(0, (gift.lift - 0.004) / 0.016))
        var base = [Point](), ridge = [Point](), seam = [Point]()
        var previous: Int?
        var hasGap = false
        let half = 0.51 * abs(gift.scale.x)
        for (i, s) in cap.enumerated() where s.depth > Self.rimTrace {
            let reach = abs(s.angle - gift.azimuth)
            guard reach < half + 0.045 else { continue }
            if let previous, i != previous + 1 { hasGap = true }
            previous = i
            let slope = min(1, (half + 0.045 - reach) / 0.038)
            let grain = Self.random(i * 13 + 5)
            let lift = s.depth * slope * (0.14 + 0.27 * grain)
            if ChristmasGround.isFlat {
                let lip = s.lip * 0.28
                base.append(Point(s.angle, 1 - 0.62 * lip))
                seam.append(Point(s.angle, 1 - 0.24 * lip * (1 + grain)))
                ridge.append(Point(s.angle, 1 + lift))
            } else {
                let n = Point(sin(s.angle), cos(s.angle))
                base.append(n * (1 - 0.62 * s.lip))
                seam.append(n * (1 - 0.24 * s.lip * (1 + grain)))
                ridge.append(n * (1 + lift))
            }
        }
        guard ridge.count >= 2 else { return }
        var front = canvas
        if hasGap {
            // The little overpaint on a parcel's foot must never bridge
            // actual bare disc between disconnected pieces of powder.
            front.clip(to: Self.bankBand(rims(cap), low: 0, high: 1, broken: 0.065))
        }
        paint(front, Self.loop(base + ridge.reversed()), .powder, alpha: seatFade)
        paint(front, Self.loop(seam + ridge.reversed()), .paper, alpha: 0.86 * seatFade)
    }

    /// The collision polyline is the spine of both the blue underpaint and
    /// the white crest. A bare strip has no thickness, flecks or white edging.
    private func powder(on gift: ChristmasGift, in box: GraphicsContext, light: Double, tint: V3) {
        guard gift.mass > 0 else { return }
        var low = [Point](), mid = [Point](), high = [Point]()
        var grains = Path()
        let lid = ChristmasGift.lid
        for i in 0...8 {
            let j = min(3, i / 2)
            let t = Double(i - j * 2) * 0.5
            let floor = lid[j] * (1 - t) + lid[j + 1] * t
            let peak = gift.roof(j) * (1 - t) + gift.roof(j + 1) * t
            let cover = min(1, (peak.y - floor.y) * 16)
            let grain = Self.random(Int(gift.variant & 0xffff) + i * 13)
            let tip = peak + Point(0, (grain - 0.5) * 0.054 * cover)
            low.append(floor - Point(0, 0.052 * cover))
            mid.append(floor - Point(0, 0.007 * cover))
            high.append(tip)
            if cover > 0.45 {
                Self.addOval(&grains, tip, 0.015 + 0.019 * grain, 0.011 * cover)
            }
        }
        let face = Self.loop(mid + high.reversed())
        paint(box, Self.loop(low + high.reversed()), .shade)
        paint(box, face, .paper)
        paint(box, grains, .paper, alpha: 0.72)
        if dusk > 0.03 && light > 0.03 {
            let litCol = Self.luminousColor(for: tint, intensity: light)
            let alpha = min(0.84, 0.78 * dusk * pow(min(1, light), 0.82))
            box.fill(face, with: .color(litCol.opacity(alpha)))
            box.fill(grains, with: .color(litCol.opacity(alpha * 0.85)))
        }
    }

    private func baubles(in canvas: GraphicsContext, motion: ChristmasTreeSnowFrame,
                         ornaments: [ChristmasOrnamentPose], lighting: TreeLighting) {
        for (i, bulb) in lighting.bulbs.enumerated() {
            lamp(canvas, Point(bulb.position.x, bulb.position.y), i % 4 == 0 ? 0.0155 : 0.0125,
                 tone: bulb.tone, pulse: bulb.pulse)
        }
        for pose in ornaments {
            let spec = pose.spec
            // Pendulum angle is gravity-referenced in world space; add motion.lean
            // inside treeCanvas (which is rotated by -motion.lean) so angle = 0
            // always hangs straight down from the pinned branch knot.
            let swing = pose.angle + motion.lean
            let anchor = motion.tiers[spec.tier].point(spec.anchor)
            let bodyTreePt = anchor + Point(sin(swing), -cos(swing)) * spec.stringDrop
            let illum = lighting.ornament(at: bodyTreePt)
            switch spec.kind {
            case .globe, .bell, .miniGift:
                ornament(in: canvas, anchor: anchor, swing: swing, pose: pose,
                         illumination: illum)
            case .heroCane:
                paintHeroCharm(in: canvas, anchor: anchor, swing: swing,
                               stringDrop: spec.stringDrop, variant: 0, illumination: illum)
            case .heroDeer:
                paintHeroCharm(in: canvas, anchor: anchor, swing: swing,
                               stringDrop: spec.stringDrop, variant: 1, illumination: illum)
            case .heroCap:
                paintHeroCharm(in: canvas, anchor: anchor, swing: swing,
                               stringDrop: spec.stringDrop, variant: 2, illumination: illum)
            }
        }
    }

    // MARK: - Hand-Painted Rough Gouache Star, Ornaments & Hero Charms

    private static let starRect = CGRect(x: -0.088, y: -0.088, width: 0.176, height: 0.176)
    private static let starGlowRect = CGRect(x: -0.155, y: -0.155, width: 0.310, height: 0.310)
    private static let starSilhouettePath: Path = loop(unitStarVertices)
    private static let dayStarSprite: CGImage = bakeDayStarSprite()
    private static let nightStarBodySprite: CGImage = bakeNightStarSprites().body
    private static let nightStarHaloSprite: CGImage = bakeNightStarSprites().halo

    private static let unitStarVertices: [Point] = (0..<10).map { i in
        let a = Double(i) * .pi / 5
        let r = i.isMultiple(of: 2) ? 0.071 : 0.030
        return Point(sin(a) * r, cos(a) * r)
    }

    private static func bakeDayStarSprite() -> CGImage {
        let vertices = unitStarVertices
        var c = GouacheCanvas(minX: -0.088, minY: -0.088, maxX: 0.088, maxY: 0.088, ppu: 480, grainSeed: 709)
        c.fillLoop(vertices, pigment: rgb(of: .foil, dusk: 0), opacity: 0.98, dryness: 0.46, brushAngle: 0.5, seed: 701)
        let shade = [
            Point(-47, -60), Point(-6, -11), Point(-2, 2), Point(66, 24),
            Point(44, 8), Point(29, -3), Point(49, -57), Point(5, -31)
        ].map { $0 * 0.001 }
        let light = [
            Point(-69, 20), Point(-15, 30), Point(1, 68), Point(1, 16),
            Point(-3, 3), Point(-35, -45), Point(-26, -5), Point(-32, 6)
        ].map { $0 * 0.001 }
        let glint = [
            Point(-15, 16), Point(-2, 48), Point(-4, 24), Point(-9, 19)
        ].map { $0 * 0.001 }
        c.fillLoop(shade, pigment: RGB(0.92, 0.50, 0.12), opacity: 0.65, dryness: 0.56, brushAngle: -0.6, seed: 702)
        c.fillLoop(light, pigment: RGB(1.0, 0.98, 0.90), opacity: 0.44, dryness: 0.62, brushAngle: 0.7, seed: 703)
        c.fillLoop(glint, pigment: RGB(1.0, 0.99, 0.95), opacity: 0.85, dryness: 0.52, seed: 704)
        return c.makeImage()
    }

    /// Split night star into two clean physical layers:
    /// 1. `body`: opaque glowing 5-point star (incandescent warm white-yellow interior
    ///    across all 5 arms, golden-amber near outer edges), drawn with `.normal`.
    /// 2. `halo`: pure inverse-square 1/(1 + k*d^2) atmospheric bloom shifting from
    ///    bright white-yellow -> golden amber -> warm orange-red ember, drawn with
    ///    `.plusLighter` additive light blending!
    private static func bakeNightStarSprites() -> (body: CGImage, halo: CGImage) {
        let vertices = unitStarVertices
        var poly: [Point] = []
        poly.reserveCapacity(vertices.count * 4)
        for i in vertices.indices {
            let pPrev = vertices[(i + vertices.count - 1) % vertices.count]
            let p = vertices[i]
            let pNext = vertices[(i + 1) % vertices.count]
            let a = (pPrev + p) * 0.5
            let b = (p + pNext) * 0.5
            for s in 0..<4 {
                let t = Double(s) / 4.0
                let u = 1 - t
                poly.append(a * (u * u) + p * (2 * u * t) + b * (t * t))
            }
        }
        let n = poly.count

        func signedDistToStar(_ wx: Double, _ wy: Double) -> (inside: Bool, dist: Double) {
            var inside = false
            var minDist2 = Double.infinity
            var j = n - 1
            for i in 0..<n {
                let vi = poly[i], vj = poly[j]
                if ((vi.y > wy) != (vj.y > wy)) &&
                    (wx < (vj.x - vi.x) * (wy - vi.y) / (vj.y - vi.y) + vi.x) {
                    inside.toggle()
                }
                let ex = vj.x - vi.x, ey = vj.y - vi.y
                let len2 = max(1e-10, ex * ex + ey * ey)
                let proj = min(1, max(0, ((wx - vi.x) * ex + (wy - vi.y) * ey) / len2))
                let dx = wx - (vi.x + proj * ex), dy = wy - (vi.y + proj * ey)
                let d2 = dx * dx + dy * dy
                if d2 < minDist2 { minDist2 = d2 }
                j = i
            }
            return (inside, sqrt(minDist2))
        }

        func makeCGImage(_ bytes: [UInt8], size: Int) -> CGImage {
            let data = Data(bytes) as CFData
            let provider = CGDataProvider(data: data)!
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
            return CGImage(
                width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: size * 4, space: colorSpace, bitmapInfo: bitmapInfo,
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
            )!
        }

        // 1. Opaque glowing 5-point star body
        let bodySize = 96
        let bodyExt = 0.088
        var bodyBytes = [UInt8](repeating: 0, count: bodySize * bodySize * 4)
        for py in 0..<bodySize {
            let wy = -bodyExt + (Double(py) + 0.5) / Double(bodySize) * (2 * bodyExt)
            for px in 0..<bodySize {
                let wx = -bodyExt + (Double(px) + 0.5) / Double(bodySize) * (2 * bodyExt)
                let (inside, dist) = signedDistToStar(wx, wy)
                let sd = inside ? dist : -dist
                let aa = min(1, max(0, (sd + 0.0022) / 0.0038))
                guard aa > 0.01 else { continue }
                let depthT = min(1, max(0, sd) / 0.020)
                let radial = min(1, hypot(wx, wy) / 0.068)
                let hot = min(1, 0.38 + 0.62 * pow(depthT, 0.50) * (1.0 - 0.30 * radial))
                let warm = 1.0 - hot
                let grain = 0.96 + 0.08 * random(px * 131 + py * 53 + 709)
                let rCol = min(1, (0.96 + 0.04 * warm) * grain)
                let gCol = min(1, (1.00 - 0.16 * warm) * grain)
                let bCol = min(1, (0.86 - 0.42 * pow(warm, 0.85)) * grain)
                let o = (py * bodySize + px) * 4
                bodyBytes[o]     = UInt8(min(255, max(0, Int(rCol * aa * 255 + 0.5))))
                bodyBytes[o + 1] = UInt8(min(255, max(0, Int(gCol * aa * 255 + 0.5))))
                bodyBytes[o + 2] = UInt8(min(255, max(0, Int(bCol * aa * 255 + 0.5))))
                bodyBytes[o + 3] = UInt8(min(255, max(0, Int(aa * 255 + 0.5))))
            }
        }

        // 2. Steep, optical inverse-square star halo with subtle cold-press grain:
        //    - Bright ONLY right against the 5-pointed star edge (1/(1 + 115*u^2)
        //      steep decay) with a gentle, natural ivory-gold -> soft honey-amber shift.
        //    - Plus a barely-there wide atmospheric whisper (max ~0.065) so far-out
        //      halo never stays bright or muddy orange-brown.
        let haloSize = 160
        let haloExt = 0.155
        var haloBytes = [UInt8](repeating: 0, count: haloSize * haloSize * 4)
        for py in 0..<haloSize {
            let wy = -haloExt + (Double(py) + 0.5) / Double(haloSize) * (2 * haloExt)
            for px in 0..<haloSize {
                let wx = -haloExt + (Double(px) + 0.5) / Double(haloSize) * (2 * haloExt)
                let (inside, dist) = signedDistToStar(wx, wy)
                let d = inside ? 0.0 : dist
                let r = hypot(wx, wy)

                // A. Very steep near-edge halo: bright immediately next to the star,
                //    dropping rapidly within a few points.
                let uNear = d / 0.068
                var nearAlpha = 0.0
                if uNear < 1.0 {
                    let invSq = 1.0 / (1.0 + 115.0 * uNear * uNear)
                    let win = pow(max(0, 1.0 - uNear * uNear), 2.4)
                    nearAlpha = invSq * win * 0.54
                }

                // B. Very faint, fast-fading atmospheric whisper.
                let uWide = r / haloExt
                var wideAlpha = 0.0
                if uWide < 1.0 {
                    let invWide = 1.0 / (1.0 + 18.0 * uWide * uWide)
                    let winWide = pow(max(0, 1.0 - uWide * uWide), 2.2)
                    wideAlpha = invWide * winWide * 0.065
                }

                // Subtle cold-press watercolor/gouache grain whisper.
                let grain = 0.95 + 0.10 * random(px * 197 + py * 53 + 733)
                let rawAlpha = min(0.58, (nearAlpha + wideAlpha) * grain)
                guard rawAlpha > 0.003 else { continue }

                // Gentle, natural warm color shift (pale ivory-gold -> soft warm honey-amber;
                // never heavy muddy orange-brown).
                let normInt = min(1.0, rawAlpha / 0.54)
                let shift = 1.0 - pow(normInt, 0.52)
                let rCol = 0.97 + 0.03 * shift
                let gCol = 1.00 - 0.24 * pow(shift, 1.08)
                let bCol = 0.84 - 0.42 * pow(shift, 0.92)

                let o = (py * haloSize + px) * 4
                haloBytes[o]     = UInt8(min(255, max(0, Int(rCol * rawAlpha * 255 + 0.5))))
                haloBytes[o + 1] = UInt8(min(255, max(0, Int(gCol * rawAlpha * 255 + 0.5))))
                haloBytes[o + 2] = UInt8(min(255, max(0, Int(bCol * rawAlpha * 255 + 0.5))))
                haloBytes[o + 3] = UInt8(min(255, max(0, Int(rawAlpha * 255 + 0.5))))
            }
        }
        return (makeCGImage(bodyBytes, size: bodySize), makeCGImage(haloBytes, size: haloSize))
    }

    private func paintStar(in canvas: GraphicsContext, tier: ChristmasTreeTierPose, lighting: TreeLighting) {
        let star = ChristmasTreeStar.center(in: tier)
        var sCtx = canvas
        sCtx.translateBy(x: star.x, y: star.y)
        sCtx.rotate(by: .radians(tier.rotation))

        if dusk > 0.02 {
            // Steep near-edge contour halo + subtle wide whisper (`.plusLighter`).
            let starBreath = min(1.0, lighting.star.pulse / 1.48)
            let breathe = 0.99 + 0.02 * starBreath
            var haloCtx = sCtx
            haloCtx.blendMode = .plusLighter
            haloCtx.opacity = dusk * (0.72 + 0.10 * starBreath)
            haloCtx.scaleBy(x: breathe, y: breathe)
            haloCtx.draw(Image(decorative: Self.nightStarHaloSprite, scale: 1), in: Self.starGlowRect)
        }

        if dusk < 0.98 {
            var dayCtx = sCtx
            if dusk > 0.02 { dayCtx.opacity = 1 - dusk }
            dayCtx.draw(Image(decorative: Self.dayStarSprite, scale: 1), in: Self.starRect)
        }
        if dusk > 0.02 {
            var bodyCtx = sCtx
            bodyCtx.opacity = dusk
            bodyCtx.draw(Image(decorative: Self.nightStarBodySprite, scale: 1), in: Self.starRect)

            // On EDR/HDR displays, apply a smooth continuous radial HDR luminance
            // roll-off across the full 5-pointed star (zero sharp inner-island seam!).
            if edrHeadroom > 1.01 {
                let starBreath = min(1.0, lighting.star.pulse / 1.48)
                let excess = min(1.0, edrHeadroom - 1.0) * (0.48 + 0.16 * starBreath) * dusk
                let peak = Color(.sRGBLinear,
                                 red: (0.96 + 0.85 * excess),
                                 green: (1.00 + 0.88 * excess),
                                 blue: (0.78 + 0.62 * excess),
                                 opacity: 0.36 * dusk)
                let mid = Color(.sRGBLinear,
                                red: (0.98 + 0.45 * excess),
                                green: (0.94 + 0.42 * excess),
                                blue: (0.68 + 0.28 * excess),
                                opacity: 0.18 * dusk)
                let tip = Color(.sRGBLinear, red: 1.0, green: 0.86, blue: 0.56, opacity: 0.0)
                let gradient = Gradient(stops: [
                    .init(color: peak, location: 0.0),
                    .init(color: mid, location: 0.48),
                    .init(color: tip, location: 1.0)
                ])
                var hdrCtx = sCtx
                hdrCtx.blendMode = .plusLighter
                hdrCtx.fill(
                    Self.starSilhouettePath,
                    with: .radialGradient(gradient, center: .zero, startRadius: 0, endRadius: 0.072)
                )
            }
        }
    }

    // Hand-painted rough gouache sprites for globe, bell, and mini-gift (3 tones × day/night).
    private static let ornamentRect = CGRect(x: -1.30, y: -1.30, width: 2.60, height: 2.85)
    private static let dayOrnamentSprites: [Int: CGImage] = buildOrnamentSprites(dusk: 0)
    private static let nightOrnamentSprites: [Int: CGImage] = buildOrnamentSprites(dusk: 1)
    private static let clapperSpriteDay: CGImage = bakeClapperSprite(dusk: 0)
    private static let clapperSpriteNight: CGImage = bakeClapperSprite(dusk: 1)

    private static func ornamentKey(kind: ChristmasOrnamentKind, toneIndex: Int) -> Int {
        kind.rawValue * 8 + toneIndex
    }

    private static func bakeClapperSprite(dusk: Double) -> CGImage {
        var c = GouacheCanvas(minX: -0.5, minY: -1.25, maxX: 0.5, maxY: -0.35, ppu: 24, grainSeed: 811)
        c.dabOval(center: Point(0, -0.82), rx: 0.30, ry: 0.24,
                  pigment: rgb(of: .foil, dusk: dusk), opacity: 0.96, dryness: 0.45, seed: 811)
        return c.makeImage()
    }

    private static func buildOrnamentSprites(dusk: Double) -> [Int: CGImage] {
        var dict: [Int: CGImage] = [:]
        let bark = rgb(of: .bark, dusk: dusk)
        let linen = rgb(of: .linen, dusk: dusk)
        let paper = rgb(of: .paper, dusk: dusk)
        let foil = rgb(of: .foil, dusk: dusk)
        let red = rgb(of: .red, dusk: dusk)

        let crown = [Point(-0.32, 0.84), Point(-0.25, 1.21), Point(0.24, 1.17), Point(0.31, 0.87), Point(0.01, 0.98)]
        let heel = [Point(-0.80, -0.52), Point(0.15, -0.83), Point(0.74, -0.32),
                    Point(0.96, 0.22), Point(0.95, -0.42), Point(0.43, -0.97), Point(-0.26, -1.05)]
        let bellShape = [Point(-0.25, 1), Point(-0.69, 0), Point(-1, -0.60), Point(0, -0.84),
                         Point(0.94, -0.59), Point(0.53, 0.26), Point(0.28, 1)]
        let sliver = [Point(-0.80, -0.06), Point(-0.74, 0.47), Point(-0.33, 0.82),
                      Point(-0.09, 0.71), Point(-0.53, 0.38), Point(-0.62, 0.06)]

        for kind in [ChristmasOrnamentKind.globe, .bell, .miniGift] {
            for toneIndex in 0..<3 {
                let tintInk: Ink = toneIndex == 0 ? .red : toneIndex == 1 ? .linen : .teal
                let tint = rgb(of: tintInk, dusk: dusk)
                let seed = kind.rawValue * 137 + toneIndex * 43 + Int(dusk * 11)
                var c = GouacheCanvas(minX: -1.30, minY: -1.30, maxX: 1.30, maxY: 1.55, ppu: 22, grainSeed: seed)

                switch kind {
                case .globe:
                    c.dabOval(center: .zero, rx: 1.02, ry: 1.04, pigment: tint, opacity: 0.98, dryness: 0.44, seed: seed)
                    c.fillLoop(heel, pigment: bark, opacity: 0.40, dryness: 0.56, seed: seed &+ 1)
                    c.fillLoop(crown, pigment: linen, opacity: 0.96, dryness: 0.48, seed: seed &+ 2)
                    c.fillLoop(sliver, pigment: paper, opacity: 0.72 - 0.44 * dusk, dryness: 0.58, seed: seed &+ 3)
                    let dotCol = tintInk == .linen ? red : linen
                    for (k, pt) in [Point(-0.46, -0.15), Point(-0.08, -0.26), Point(0.35, -0.18)].enumerated() {
                        c.dabOval(center: pt, rx: 0.14, ry: 0.13, pigment: dotCol, opacity: 0.88, dryness: 0.50, seed: seed + 10 + k)
                    }
                case .bell:
                    c.fillLoop(bellShape, pigment: tint, opacity: 0.98, dryness: 0.46, seed: seed)
                    c.dabOval(center: Point(-0.04, -0.59), rx: 0.80, ry: 0.18, pigment: bark, opacity: 0.78, dryness: 0.52, seed: seed &+ 1)
                    c.fillLoop(crown, pigment: linen, opacity: 0.96, dryness: 0.48, seed: seed &+ 2)
                    let bellSliver = sliver.map { Point($0.x * 0.62, $0.y) }
                    c.fillLoop(bellSliver, pigment: paper, opacity: 0.68 - 0.40 * dusk, dryness: 0.58, seed: seed &+ 3)
                case .miniGift:
                    let ribbonCol = tintInk == .linen ? red : foil
                    c.fillLoop([Point(-0.88, -0.86), Point(-0.92, 0.62), Point(0.02, 0.74),
                                Point(0.92, 0.58), Point(0.86, -0.88), Point(-0.04, -0.96)],
                               pigment: tint, opacity: 0.98, dryness: 0.46, seed: seed)
                    c.fillLoop([Point(0.22, -0.90), Point(0.26, 0.68), Point(0.92, 0.58), Point(0.86, -0.88)],
                               pigment: bark, opacity: 0.32, dryness: 0.56, seed: seed &+ 1)
                    c.fillLoop([Point(-0.18, -0.92), Point(-0.19, 0.72), Point(0.18, 0.70), Point(0.16, -0.93)],
                               pigment: ribbonCol, opacity: 0.96, dryness: 0.44, seed: seed &+ 2)
                    c.fillLoop([Point(-0.90, -0.16), Point(-0.90, 0.18), Point(0.89, 0.14), Point(0.88, -0.20)],
                               pigment: ribbonCol, opacity: 0.96, dryness: 0.44, seed: seed &+ 3)
                    c.fillLoop([Point(-0.06, 0.66), Point(-0.62, 1.08), Point(-0.36, 1.24),
                                Point(0.0, 0.82), Point(0.42, 1.20), Point(0.64, 0.98), Point(0.08, 0.66)],
                               pigment: ribbonCol, opacity: 0.96, dryness: 0.48, seed: seed &+ 4)
                default:
                    break
                }
                dict[ornamentKey(kind: kind, toneIndex: toneIndex)] = c.makeImage()
            }
        }
        return dict
    }

    private func ornament(in canvas: GraphicsContext, anchor: Point, swing: Double,
                          pose: ChristmasOrnamentPose, illumination: (value: Double, tint: V3, dir: Point)) {
        let spec = pose.spec
        let r = spec.radius
        let dropUnit = spec.stringDrop / max(1e-5, r)

        // Pivot around the top branch knot at `anchor`.
        var pivot = canvas
        pivot.translateBy(x: anchor.x, y: anchor.y)
        pivot.rotate(by: .radians(swing))
        pivot.scaleBy(x: r, y: r)

        // Sketchy hand-drawn hanging twine & knot pinned to the branch.
        let stringLen = max(0.35, dropUnit - 0.82)
        paint(pivot, Self.oval(.zero, 0.15, 0.15), .linen, alpha: 0.78)
        paint(pivot, Self.oval(Point(0, -stringLen * 0.5), 0.095, stringLen * 0.54), .linen, alpha: 0.80)

        var toy = pivot
        toy.translateBy(x: 0, y: -dropUnit)

        let table = dusk > 0.5 ? Self.nightOrnamentSprites : Self.dayOrnamentSprites
        if let sprite = table[Self.ornamentKey(kind: spec.kind, toneIndex: spec.toneIndex)] {
            toy.draw(Image(decorative: sprite, scale: 1), in: Self.ornamentRect)
        }
        if spec.kind == .bell {
            var clap = toy
            clap.translateBy(x: 0, y: 0.25)
            clap.rotate(by: .radians(pose.clapperAngle))
            clap.translateBy(x: 0, y: -0.25)
            clap.draw(Image(decorative: dusk > 0.5 ? Self.clapperSpriteNight : Self.clapperSpriteDay, scale: 1),
                      in: CGRect(x: -0.5, y: -1.25, width: 1.0, height: 0.90))
        }
        let v = min(1, max(0, illumination.value))
        let glowAlpha = dusk > 0.03 ? min(0.42, dusk * pow(v, 1.05) * 0.44) : 0.0
        if glowAlpha > 0.03 {
            // Tucked additive colored gouache light dab inside the ornament silhouette
            // (eliminates 4 per-frame offscreen Metal LayerTask passes!).
            let ox = illumination.dir.x * 0.22
            let oy = illumination.dir.y * 0.22
            var glowCtx = toy
            glowCtx.blendMode = .plusLighter
            glowCtx.opacity = glowAlpha
            glowCtx.draw(Image(decorative: Self.lightDabSprite(for: illumination.tint), scale: 1),
                         in: CGRect(x: ox - 0.72, y: oy - 0.72, width: 1.44, height: 1.44))
        }
    }

    // Hand-painted rough gouache sprites for Hero Charms (Candy Cane, Reindeer, Santa Hat).
    private static let heroRect = CGRect(x: -82, y: -92, width: 164, height: 184)
    private static let dayHeroSprites: [CGImage] = [0, 1, 2].map { bakeHeroSprite(variant: $0, dusk: 0) }
    private static let nightHeroSprites: [CGImage] = [0, 1, 2].map { bakeHeroSprite(variant: $0, dusk: 1) }

    private static func bakeHeroSprite(variant: Int, dusk: Double) -> CGImage {
        let powder = rgb(of: .powder, dusk: dusk)
        let paper = rgb(of: .paper, dusk: dusk)
        let red = rgb(of: .red, dusk: dusk)
        let fold = rgb(of: .fold, dusk: dusk)
        let bark = rgb(of: .bark, dusk: dusk)
        let linen = rgb(of: .linen, dusk: dusk)
        let air = rgb(of: .air, dusk: dusk)
        let shade = rgb(of: .shade, dusk: dusk)
        var c = GouacheCanvas(minX: -82, minY: -92, maxX: 82, maxY: 92, ppu: 0.62, grainSeed: 907 + variant * 31)

        if variant == 0 {
            // Hand-painted rough gouache Candy Cane
            let body = [
                Point(-53, 0), Point(-50, 33), Point(-30, 51), Point(-3, 50),
                Point(20, 37), Point(36, -66), Point(13, -73), Point(-1, 18),
                Point(-13, 30), Point(-30, 23), Point(-31, -3)
            ]
            c.fillLoop(body, pigment: powder, opacity: 0.98, dryness: 0.48, brushAngle: 0.8, seed: 910)
            let stripes: [[Point]] = [
                [Point(-52, 12), Point(-47, 30), Point(-28, 18), Point(-32, 6)],
                [Point(-32, 49), Point(-16, 51), Point(-12, 27), Point(-24, 26)],
                [Point(6, 46), Point(18, 33), Point(0, 18), Point(-6, 25)]
            ] + (0..<3).map { i in
                let a = Point(2 + Double(i) * 5.2, 3 - Double(i) * 28)
                return [a, a + Point(19, 14), a + Point(21, -1), a + Point(3, -13)]
            }
            for (k, s) in stripes.enumerated() {
                c.fillLoop(s, pigment: red, opacity: 0.96, dryness: 0.50, brushAngle: -0.5, seed: 912 + k)
            }
            c.fillLoop([Point(16, 31), Point(35, -63), Point(24, -69), Point(27, -50)],
                       pigment: bark, opacity: 0.34, dryness: 0.55, seed: 920)
            c.fillLoop([Point(-45, 16), Point(-39, 41), Point(-10, 47), Point(-33, 35)],
                       pigment: air, opacity: 0.72, dryness: 0.58, seed: 921)
        } else if variant == 1 {
            // Hand-painted rough gouache Reindeer
            for s in [-1.0, 1.0] {
                c.fillLoop([
                    Point(9 * s, 27), Point(28 * s, 43), Point(29 * s, 63), Point(39 * s, 65),
                    Point(37 * s, 46), Point(51 * s, 54), Point(53 * s, 43), Point(26 * s, 34), Point(24 * s, 20)
                ], pigment: bark, opacity: 0.96, dryness: 0.48, seed: 930 + Int(s))
                c.fillLoop([Point(26 * s, 16), Point(68 * s, 35), Point(61 * s, 12), Point(35 * s, 5)],
                           pigment: linen, opacity: 0.97, dryness: 0.48, seed: 934 + Int(s))
            }
            c.fillLoop([
                Point(-40, 11), Point(-28, 37), Point(19, 37), Point(42, 18),
                Point(33, -31), Point(0, -48), Point(-31, -35)
            ], pigment: linen, opacity: 0.98, dryness: 0.46, seed: 938)
            c.dabOval(center: Point(-2, -24), rx: 24, ry: 16, pigment: air, opacity: 0.52, dryness: 0.56, seed: 939)
            c.dabOval(center: Point(-17, 4), rx: 5.2, ry: 6.5, pigment: bark, opacity: 0.96, dryness: 0.40, seed: 940)
            c.dabOval(center: Point(15, 5), rx: 5.0, ry: 6.0, pigment: bark, opacity: 0.96, dryness: 0.40, seed: 941)
            c.dabOval(center: Point(-3, -15), rx: 13, ry: 10, pigment: red, opacity: 0.98, dryness: 0.44, seed: 942)
        } else {
            // Hand-painted rough gouache Santa Hat with fuzzy painted wool cuff & pom-pom!
            c.fillLoop([
                Point(-53, -18), Point(-31, 42), Point(-4, 56), Point(51, 38),
                Point(59, 16), Point(22, 28), Point(41, -28)
            ], pigment: red, opacity: 0.98, dryness: 0.48, brushAngle: 0.55, seed: 950)
            c.fillLoop([Point(2, 30), Point(24, 24), Point(37, -21), Point(18, -23)],
                       pigment: fold, opacity: 0.50, dryness: 0.56, seed: 951)
            c.fillLoop([Point(-40, 0), Point(-29, 38), Point(-2, 46), Point(-23, 32)],
                       pigment: linen, opacity: 0.48, dryness: 0.62, seed: 952)
            // Fluffy rough-dabbed white wool cuff and pom-pom!
            c.fillLoop([
                Point(-56, -13), Point(-24, -8), Point(39, -17), Point(41, -42),
                Point(7, -36), Point(-25, -38), Point(-57, -32)
            ], pigment: paper, opacity: 0.98, dryness: 0.58, seed: 953)
            for (k, pt) in [Point(54, 19), Point(49, 27), Point(60, 15),
                            Point(-40, -28), Point(-14, -26), Point(16, -24), Point(32, -26)].enumerated() {
                c.dabOval(center: pt, rx: k < 3 ? 12.5 : 15, ry: k < 3 ? 11.5 : 10,
                          pigment: paper, opacity: 0.96, dryness: 0.64, seed: 955 + k)
            }
            for (k, x) in [-34.0, -16.0, 2.0].enumerated() {
                c.dabOval(center: Point(x, -26), rx: 5.5, ry: 3.0, pigment: shade, opacity: 0.65, dryness: 0.52, seed: 965 + k)
            }
        }
        return c.makeImage()
    }

    private func paintHeroCharm(in canvas: GraphicsContext, anchor: Point, swing: Double,
                                stringDrop: Double, variant: Int,
                                illumination: (value: Double, tint: V3, dir: Point)) {
        let dropUnits = stringDrop * 1000
        var pivot = canvas
        pivot.translateBy(x: anchor.x, y: anchor.y)
        pivot.rotate(by: .radians(swing))
        pivot.scaleBy(x: 0.001, y: 0.001)
        let stringLen = max(16, dropUnits - 38)
        paint(pivot, Self.oval(.zero, 4.5, 4.5), .linen, alpha: 0.80)
        paint(pivot, Self.oval(Point(0, -stringLen * 0.5), 3.0, stringLen * 0.55), .linen, alpha: 0.82)
        pivot.translateBy(x: 0, y: -dropUnits)
        let sprites = dusk > 0.5 ? Self.nightHeroSprites : Self.dayHeroSprites
        let sprite = sprites[max(0, min(2, variant))]
        pivot.draw(Image(decorative: sprite, scale: 1), in: Self.heroRect)
        let v = min(1, max(0, illumination.value))
        let glowAlpha = dusk > 0.03 ? min(0.34, dusk * pow(v, 1.05) * 0.36) : 0.0
        if glowAlpha > 0.03 {
            let ox = illumination.dir.x * 16.0
            let oy = illumination.dir.y * 16.0
            var glowCtx = pivot
            glowCtx.blendMode = .plusLighter
            glowCtx.opacity = glowAlpha
            glowCtx.draw(Image(decorative: Self.lightDabSprite(for: illumination.tint), scale: 1),
                         in: CGRect(x: ox - 44, y: oy - 44, width: 88, height: 88))
        }
    }

    /// Paint real landed snowflakes that either settle into snow tufts or gradually
    /// shrink and melt away right where they touched down. At night, landed flakes
    /// resting near the star or active fairy lights glow brightly in that live light color.
    private func paintSettled(_ settled: [ChristmasSettledFlake], in canvas: GraphicsContext,
                              lights: [(pos: Point, tint: RGB, reach: Double, strength: Double)],
                              filter: (ChristmasSettledFlake) -> Bool) {
        guard !settled.isEmpty else { return }
        var meltSoft = Path(), meltBright = Path()
        var accShade = Path(), accPowder = Path()
        var litSettled: [(pos: Point, rx: Double, ry: Double, color: Color, alpha: Double)] = []
        let basePaperRGB = Self.rgb(of: .paper, dusk: dusk)

        for f in settled where filter(f) && f.alpha > 0.03 {
            let pos = Point(f.x, f.y)
            let size = min(1, max(0, (f.baseRadius - 0.006) / 0.014))
            let baseR = pixel * (0.95 + 0.52 * size + 0.30 * size * size)
            let rx = max(pixel * 0.25, baseR * f.scaleX)
            let ry = max(pixel * 0.20, baseR * f.scaleY)

            if dusk > 0.03 && !lights.isEmpty {
                var totalLit = 0.0
                var rSum = 0.0, gSum = 0.0, bSum = 0.0
                for light in lights {
                    let d = hypot(pos.x - light.pos.x, pos.y - light.pos.y)
                    let reach = light.reach * 1.24
                    let u = d / reach
                    guard u < 1.0 else { continue }
                    let invSq = 1.0 / (1.0 + 11.0 * u * u)
                    let win = (1.0 - u * u) * (1.0 - u * u)
                    let contrib = invSq * win * light.strength * 1.25 * dusk
                    if contrib > 0.015 {
                        totalLit += contrib
                        rSum += light.tint.r * contrib
                        gSum += light.tint.g * contrib
                        bSum += light.tint.b * contrib
                    }
                }
                if totalLit > 0.04 {
                    let blend = min(1.0, totalLit * 1.25)
                    let lr = rSum / totalLit, lg = gSum / totalLit, lb = bSum / totalLit
                    let lift = 0.22 * blend
                    let outR = min(1, basePaperRGB.r + (lr - basePaperRGB.r) * blend + lift)
                    let outG = min(1, basePaperRGB.g + (lg - basePaperRGB.g) * blend + lift)
                    let outB = min(1, basePaperRGB.b + (lb - basePaperRGB.b) * blend + lift * 0.85)
                    let litAlpha = min(1, f.alpha * (f.accumulates ? 0.96 : 0.88))
                    litSettled.append((pos, rx * 1.08, ry * 0.96,
                                       Color(.sRGB, red: outR, green: outG, blue: outB), litAlpha))
                    continue
                }
            }

            if f.accumulates {
                if f.alpha > 0.45 {
                    Self.addOval(&accShade, pos + Point(0, -ry * 0.32), rx * 1.15, ry * 0.78)
                    Self.addOval(&accPowder, pos, rx * 1.05, ry * 0.90)
                } else {
                    Self.addOval(&meltSoft, pos, rx, ry)
                }
            } else {
                if f.alpha >= 0.50 {
                    Self.addOval(&meltBright, pos, rx, ry)
                } else {
                    Self.addOval(&meltSoft, pos, rx * 0.92, ry * 0.85)
                }
            }
        }
        paint(canvas, accShade, .shade, alpha: 0.45)
        paint(canvas, accPowder, .paper, alpha: 0.88)
        paint(canvas, meltSoft, .air, alpha: 0.34)
        paint(canvas, meltBright, .air, alpha: 0.78)
        for lf in litSettled {
            var flakeCtx = canvas
            flakeCtx.translateBy(x: lf.pos.x, y: lf.pos.y)
            flakeCtx.scaleBy(x: lf.rx, y: lf.ry)
            flakeCtx.fill(Self.unitFlakeCircle, with: .color(lf.color.opacity(lf.alpha)))
        }
    }

    // A cold underside, powder body and sunward paint. Overlapping footprints
    // of the same pigment fill together instead of outlining individual beads.
    private struct LooseSnow {
        var sole = Path(), body = Path(), crest = Path()
    }

    private static let floc: [Point] = (0..<18).map { i in
        let a = Double(i) * .pi / 9
        return Point(cos(a), sin(a))
    }

    private static func addClump(_ p: ChristmasSnowParticle, distance: Double, to paint: inout LooseSnow) {
        // A material contour rolls *inside* a squashed tangent/normal frame.
        // Continue using the same grain and outline as the slab leaves the rim.
        let center = Point(p.x, p.y)
        let normal: Point
        if ChristmasGround.isFlat {
            let len = hypot(p.normalX, p.normalY)
            normal = len > 1e-4 ? Point(p.normalX / len, p.normalY / len) : Point(0, 1)
        } else {
            normal = center / max(1e-6, distance)
        }
        let tangent = Point(normal.y, -normal.x)
        let width = p.radius * p.stretch, height = p.radius / p.stretch
        let contact = p.touchingRim ? 1 : min(1, max(0, (p.stretch - 1) * 4))
        let support = distance - height
        // The visible lip below the circle belongs to the peeled cells and
        // rolls up as they travel. A subpixel overlap seals the contact seam.
        let hem = 0.5 * (p.carriedLip + min(0.0026, height * 0.25) * contact)
        let halfDepth = height + hem
        let c = cos(p.rotation), s = sin(p.rotation)
        var sole: [Point] = [], body: [Point] = [], crest: [Point] = []
        sole.reserveCapacity(floc.count)
        body.reserveCapacity(floc.count)
        crest.reserveCapacity(floc.count)
        for (i, direction) in floc.enumerated() {
            let grain = random(Int(truncatingIfNeeded: p.id &* 37) &+ i)
            let scale = 0.70 + 0.60 * grain
            let x = (direction.x * c + direction.y * s) * scale * width
            let v = (direction.y * c - direction.x * s) * scale
            let heel = v + contact * (max(-1.13, min(v, v * 1.82)) - v)
            // Bend the whole footprint, not just its midpoint, onto the rim.
            let bend = ChristmasGround.isFlat ? 0 : contact * (support - sqrt(max(0, support * support - x * x)))
            let along = tangent * x
            let base = center - normal * (bend + hem)
            sole.append(base + along + normal * (halfDepth * heel))
            let pale = heel + 0.26 * max(0, 0.40 - heel)
            let light = heel + (0.57 + 0.12 * grain) * max(0, 0.51 - heel)
            body.append(base + along * 0.97 + normal * (halfDepth * pale))
            crest.append(base + along * 0.89 + normal * (halfDepth * light))
        }
        paint.sole.addPath(loop(sole))
        paint.body.addPath(loop(body))
        paint.crest.addPath(loop(crest))
    }

    private func looseSnow(_ snow: LooseSnow, in canvas: GraphicsContext, alpha: Double) {
        paint(canvas, snow.sole, .shade, alpha: alpha)
        paint(canvas, snow.body, .powder, alpha: alpha)
        paint(canvas, snow.crest, .paper, alpha: alpha)
    }

    private func air(_ particles: [ChristmasSnowParticle], in canvas: GraphicsContext, front: Bool,
                     leftEdge: Double = -1.30, rightEdge: Double = 1.30, cornerRadius: Double = 0.184,
                     lights: [(pos: Point, tint: RGB, reach: Double, strength: Double)] = []) {
        var almostGone = Path(), faint = Path(), clear = Path(), coolEdge = Path()
        var pieces = LooseSnow()
        var litFlakes: [(pos: Point, r: Double, tilt: Double, color: Color, alpha: Double)] = []
        let baseAirRGB = Self.rgb(of: .air, dusk: dusk)

        for p in particles where (p.z >= 0) == front {
            let distance = ChristmasGround.isFlat ? p.y : hypot(p.x, p.y)
            let floorMask: Double
            if ChristmasGround.isFlat && (p.x < leftEdge || p.x > rightEdge) {
                // Clumps spilling around the rounded left/right capsule ends stay visible as they curve down!
                floorMask = 1.0
            } else {
                floorMask = min(1, max(0, (distance - 0.966) * 30))
            }
            var alpha = p.alpha * floorMask
            if !ChristmasGround.isFlat && p.x < -0.32 && p.y > 0.25 && distance < 1.29 { alpha *= cleared(atan2(p.x, p.y)) }
            let edge: Double
            if ChristmasGround.isFlat {
                let leftMargin = p.x - (leftEdge - cornerRadius - 0.22)
                let rightMargin = (rightEdge + cornerRadius + 0.22) - p.x
                let bottomEdge = p.y - (1.0 - cornerRadius * 1.85)
                edge = min(leftMargin, rightMargin, 1.865 - p.y, bottomEdge)
            } else {
                edge = min(1.30 - abs(p.x), 1.865 - p.y, p.y + 1.23)
            }
            alpha *= min(1, max(0, edge / 0.13))
            guard alpha > 0.085 else { continue }
            if p.isClump {
                if alpha > 0.99 {
                    Self.addClump(p, distance: distance, to: &pieces)
                } else {
                    var fading = LooseSnow()
                    Self.addClump(p, distance: distance, to: &fading)
                    looseSnow(fading, in: canvas, alpha: alpha)
                }
                continue
            }
            // Rough, airy dabs (about 1.8–3.4 pt). Unlike the sheared slabs,
            // atmospheric flakes stay light even on a large window.
            let pos = Point(p.x, p.y)
            let size = min(1, max(0, (p.radius - 0.006) / 0.014))
            let r = pixel * (0.91 + 0.48 * size + 0.30 * size * size)

            // At night, snowflakes drifting near the glowing star or lit fairy lamps
            // catch warm inverse-square illumination, brightening as they pass and
            // fading smoothly back to cool night snow as they drift away.
            if dusk > 0.03 && !lights.isEmpty {
                var totalLit = 0.0
                var rSum = 0.0, gSum = 0.0, bSum = 0.0
                for light in lights {
                    let d = hypot(pos.x - light.pos.x, pos.y - light.pos.y)
                    let u = d / light.reach
                    guard u < 1.0 else { continue }
                    let invSq = 1.0 / (1.0 + 15.0 * u * u)
                    let win = (1.0 - u * u) * (1.0 - u * u)
                    let contrib = invSq * win * light.strength * dusk
                    if contrib > 0.015 {
                        totalLit += contrib
                        rSum += light.tint.r * contrib
                        gSum += light.tint.g * contrib
                        bSum += light.tint.b * contrib
                    }
                }
                if totalLit > 0.04 {
                    let blend = min(1.0, totalLit * 1.15)
                    let lr = rSum / totalLit, lg = gSum / totalLit, lb = bSum / totalLit
                    // Warmly shift and brighten the flake toward the light source's color.
                    let outR = min(1, baseAirRGB.r + (lr - baseAirRGB.r) * blend + 0.24 * blend)
                    let outG = min(1, baseAirRGB.g + (lg - baseAirRGB.g) * blend + 0.20 * blend)
                    let outB = min(1, baseAirRGB.b + (lb - baseAirRGB.b) * blend + 0.12 * blend)
                    let litAlpha = min(1, alpha * (0.85 + 0.32 * blend))
                    litFlakes.append((pos, r * (1.0 + 0.14 * blend), sin(p.rotation),
                                      Color(.sRGB, red: outR, green: outG, blue: outB), litAlpha))
                    continue
                }
            }

            if alpha >= 0.64 && dusk < 0.95 {
                Self.addOval(&coolEdge, pos + Point(r * 0.18, -r * 0.35), r * 1.16, r)
            }
            if alpha < 0.28 {
                Self.addOval(&almostGone, pos, r * 0.94, r * 0.82)
            } else if alpha < 0.64 || p.z < -0.30 {
                Self.addOval(&faint, pos, r, r * 0.85)
            } else {
                let tilt = sin(p.rotation)
                Self.addOval(&clear, pos, r * 0.94, r * (0.90 + 0.09 * tilt))
                Self.addOval(&faint, pos + Point(0.56, 0.46 * tilt) * r, r * 0.53, r * 0.54)
                Self.addOval(&almostGone, pos - Point(0.89, 0.51 * tilt) * r, r * 0.46, r * 0.34)
            }
        }
        looseSnow(pieces, in: canvas, alpha: 1)
        paint(canvas, coolEdge, .shade, alpha: (1 - dusk) * 0.61)
        paint(canvas, almostGone, .air, alpha: 0.30)
        paint(canvas, faint, .air, alpha: 0.69)
        paint(canvas, clear, .air, alpha: 0.92)
        for lf in litFlakes {
            var flakeCtx = canvas
            flakeCtx.translateBy(x: lf.pos.x, y: lf.pos.y)
            flakeCtx.scaleBy(x: lf.r * 0.98, y: lf.r * (0.92 + 0.08 * lf.tilt))
            flakeCtx.fill(Self.unitFlakeCircle, with: .color(lf.color.opacity(lf.alpha)))
        }
    }

    private static let unitFlakeCircle = oval(.zero, 1, 1)
}

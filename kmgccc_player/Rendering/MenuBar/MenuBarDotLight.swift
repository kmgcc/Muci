//
//  MenuBarDotLight.swift
//  myPlayer2
//
//  Brightness of the dot in the Nymphaea menu bar mark. Like the LEDs in the app it moves
//  between a few fixed steps, never smoothly.
//

import Foundation

nonisolated enum MenuBarDotLight {
    /// Opacity of each step, dim to full.
    static let opacities: [Float] = [0.18, 0.36, 0.56, 0.78, 1]

    private static let breathPeriod = 4.0

    /// One breath, starting from full: each step with the seconds it is shown. The light
    /// follows a cosine, so it lingers at both ends.
    static let breath: [(step: Int, duration: Double)] = {
        let count = opacities.count
        let crossings = (0...count).map { acos(1 - 2 * Double($0) / Double(count)) / (2 * .pi) * breathPeriod }
        let half = (0..<count).map { crossings[$0 + 1] - crossings[$0] }
        let falling = (1..<count - 1).reversed().map { (step: $0, duration: half[$0]) }
        let rising = (1..<count - 1).map { (step: $0, duration: half[$0]) }
        return [(count - 1, half[count - 1] * 2)] + falling + [(0, half[0] * 2)] + rising
    }()
}

/// Lets the dot follow the beat.
nonisolated struct MenuBarBeatLight {
    private static let attack = 0.035
    private static let release = 0.30
    /// How slowly the quietest and loudest recent levels are forgotten.
    private static let memory = 3.0
    private static let minimumRange = 0.22
    /// Part of a step the level must pass before the light changes, so it never flickers.
    private static let hysteresis = 0.2
    /// Shortest time a step is shown.
    private static let minimumHold = 0.045

    private(set) var step = 0
    private var held = 0.0
    private var envelope = 0.0
    private var low = 0.0
    private var high = 0.0

    mutating func update(levels: [Float], dt: Double) {
        let level = Self.beat(in: levels)
        let time = min(0.1, max(0.004, dt))
        envelope += (level - envelope) * Self.share(time, level > envelope ? Self.attack : Self.release)

        // Measured against the recent range, loud and quiet songs pulse equally deep.
        low = min(envelope, low + (envelope - low) * Self.share(time, Self.memory))
        high = max(envelope, high + (envelope - high) * Self.share(time, Self.memory))
        let range = max(Self.minimumRange, high - low)
        let audible = min(1, high / 0.12)
        let position = min(1, max(0, (envelope - low) / range)) * audible * Double(MenuBarDotLight.opacities.count)

        held += time
        guard held >= Self.minimumHold else { return }
        if position > Double(step + 1) + Self.hysteresis || position < Double(step) - Self.hysteresis {
            held = 0
            step = min(MenuBarDotLight.opacities.count - 1, max(0, Int(position)))
        }
    }

    /// Drums and bass carry the pulse, so the three lowest bands lead.
    private static func beat(in levels: [Float]) -> Double {
        let bands = levels.prefix(3)
        guard !bands.isEmpty else { return 0 }
        return Double(min(1, max(0, bands.reduce(0, +) / Float(bands.count))))
    }

    private static func share(_ time: Double, _ constant: Double) -> Double {
        1 - exp(-time / constant)
    }
}

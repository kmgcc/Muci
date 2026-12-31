//
//  WeightedRandomSampler.swift
//  myPlayer2
//
//  Weighted random sampling for shuffle selection.
//

import Foundation

nonisolated enum WeightedRandomSampler {
    /// Draws up to `count` distinct indices, each in proportion to its weight.
    ///
    /// `acceptance` returns 0...1 for a drawn index given the picks made so far.
    /// Redrawing on rejection is equivalent to multiplying that index's weight,
    /// without rescoring every candidate for every pick.
    static func sample(
        weights: [Double],
        count: Int,
        using generator: inout some RandomNumberGenerator,
        acceptance: (_ index: Int, _ picked: [Int]) -> Double = { _, _ in 1 }
    ) -> [Int] {
        var remaining = weights.map { $0.isFinite && $0 > 0 ? $0 : 0 }
        var picked: [Int] = []

        while picked.count < count {
            let total = remaining.reduce(0, +)
            guard total > 0 else { break }
            var choice: Int?
            // Bounded so a pool made only of near neighbours still yields a song.
            for _ in 0..<maximumDraws {
                guard let index = draw(from: remaining, total: total, using: &generator) else { break }
                choice = index
                if Double.random(in: 0..<1, using: &generator) < acceptance(index, picked) { break }
            }
            guard let choice else { break }
            picked.append(choice)
            remaining[choice] = 0
        }
        return picked
    }

    private static let maximumDraws = 16

    private static func draw(
        from weights: [Double],
        total: Double,
        using generator: inout some RandomNumberGenerator
    ) -> Int? {
        var target = Double.random(in: 0..<total, using: &generator)
        var last: Int?
        for (index, weight) in weights.enumerated() where weight > 0 {
            if target < weight { return index }
            target -= weight
            last = index
        }
        // Rounding can leave a sliver past the final weight.
        return last
    }
}

//
//  OnboardingCharacterArt.swift
//  kmgccc_player
//
//  Patterns set in characters, in one flat color, around a figure that stays
//  as it is.
//

import SwiftUI

/// Rings that spread from a tile. Each cell of the grid holds a whole
/// character and changes in its own time.
struct OnboardingCharacterField: View {
    let time: TimeInterval
    /// The share of cells that have appeared.
    let reveal: Double
    /// Where the rings start, in unit coordinates.
    let center: UnitPoint
    /// Cells this close to the center stay empty for the tile.
    let clearance: CGFloat
    let color: Color

    private static let cell = CGSize(width: 7, height: 10)
    private static let cyclesPerSecond = 0.32
    /// Rows under the title stay empty.
    private static let titleHeight: CGFloat = 112

    var body: some View {
        Canvas(rendersAsynchronously: true) { context, size in
            draw(in: context, size: size)
        }
    }

    private func draw(in context: GraphicsContext, size: CGSize) {
        let cell = Self.cell
        let columns = Int(size.width / cell.width)
        let rows = Int((size.height - Self.titleHeight) / cell.height)
        guard columns > 0, rows > 0 else { return }
        let glyphs = OnboardingCharacterRamp.resolve(size: 10, color: color, in: context)
        let origin = CGPoint(
            x: (size.width - CGFloat(columns) * cell.width + cell.width) / 2,
            y: cell.height
        )
        let middle = CGPoint(x: size.width * center.x, y: size.height * center.y)

        for row in 0..<rows {
            for column in 0..<columns where isRevealed(column: column, row: row) {
                let point = CGPoint(
                    x: origin.x + CGFloat(column) * cell.width,
                    y: origin.y + CGFloat(row) * cell.height
                )
                let x = point.x - middle.x
                let y = point.y - middle.y
                guard max(abs(x), abs(y)) > clearance else { continue }
                let distance = (x * x + y * y).squareRoot()
                let wave = 0.5 + 0.5 * sin(distance * 0.105 - time * Self.cyclesPerSecond * 2 * .pi)
                let brightness = wave * max(0.12, 1 - distance / 300)
                guard let glyph = OnboardingCharacterRamp.glyph(brightness, in: glyphs) else { continue }
                context.draw(glyph, at: point)
            }
        }
    }

    /// Cells appear one by one, in an order that looks scattered.
    private func isRevealed(column: Int, row: Int) -> Bool {
        let order = Double((column * 73 + row * 151 + column * row * 7) % 101) / 101
        return order < reveal
    }
}

/// A record in characters: light sweeps around its grooves. The middle stays
/// empty for a cover.
struct OnboardingCharacterDisc: View {
    let time: TimeInterval
    let color: Color

    /// Radius of the empty middle relative to the outer radius.
    static let innerRatio: CGFloat = 0.47

    var body: some View {
        Canvas(rendersAsynchronously: true) { context, size in
            let glyphs = OnboardingCharacterRamp.resolve(size: 12, color: color, in: context)
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let outer = min(size.width, size.height) / 2 - 6
            let phase = time * 0.5
            var radius = outer * Self.innerRatio
            var ring = 0.0
            while radius <= outer {
                let count = Int(2 * Double.pi * radius / 11)
                for index in 0..<count {
                    let angle = 2 * Double.pi * Double(index) / Double(count) + phase * 0.6
                    let sweep = sin(2 * (angle - phase * 1.7) + ring * 0.35)
                    let groove = sin(ring * 1.9 - phase * 2)
                    let brightness = 0.5 + 0.36 * sweep + 0.14 * groove
                    guard let glyph = OnboardingCharacterRamp.glyph(brightness, in: glyphs) else { continue }
                    context.draw(
                        glyph,
                        at: CGPoint(x: center.x + radius * cos(angle), y: center.y + radius * sin(angle))
                    )
                }
                radius += 14
                ring += 1
            }
        }
    }
}

private enum OnboardingCharacterRamp {
    private static let characters = Array(".:-=+*#%@")

    /// One character by brightness, 0 to 1; the darkest step stays empty.
    static func glyph(_ brightness: Double, in glyphs: [GraphicsContext.ResolvedText]) -> GraphicsContext.ResolvedText? {
        let step = Int((brightness * Double(glyphs.count + 1)).rounded(.down)) - 1
        guard step >= 0 else { return nil }
        return glyphs[min(step, glyphs.count - 1)]
    }

    static func resolve(size: CGFloat, color: Color, in context: GraphicsContext) -> [GraphicsContext.ResolvedText] {
        characters.map {
            context.resolve(
                Text(String($0))
                    .font(.system(size: size,weight: .bold, design: .monospaced))
                    .foregroundStyle(color)
            )
        }
    }
}

//
//  OnboardingCharacterArt.swift
//  kmgccc_player
//
//  Patterns set in characters, in one flat color, around a figure that stays
//  as it is.
//

import SwiftUI

/// Region around a center figure where the character grid stays empty.
nonisolated struct OnboardingCharacterClearance: Sendable {
    private let fill: Path
    private let halo: Path
    private let bounds: CGRect

    init(shape path: Path, margin: CGFloat) {
        self.fill = path
        self.halo = path.strokedPath(StrokeStyle(
            lineWidth: margin * 2,
            lineCap: .round,
            lineJoin: .round
        ))
        self.bounds = self.fill.boundingRect.union(self.halo.boundingRect)
    }

    func contains(_ point: CGPoint) -> Bool {
        guard bounds.contains(point) else { return false }
        return fill.contains(point) || halo.contains(point)
    }
}

/// Rings that spread from a figure. Each cell of the grid holds a whole
/// character and changes in its own time.
struct OnboardingCharacterField: View {
    let time: TimeInterval
    /// The share of cells that have appeared.
    let reveal: Double
    /// Where the rings start, in unit coordinates.
    let center: UnitPoint
    /// Cells inside this region stay empty for the center figure.
    let clearance: OnboardingCharacterClearance
    /// Rotation of the center figure at `time`, in radians.
    let angle: Double
    let color: Color

    private static let cell = CGSize(width: 7, height: 10)
    private static let cyclesPerSecond = 0.32

    var body: some View {
        Canvas(rendersAsynchronously: true) { context, size in
            draw(in: context, size: size)
        }
    }

    private func draw(in context: GraphicsContext, size: CGSize) {
        let cell = Self.cell
        let columns = Int(size.width / cell.width)
        let rows = Int(size.height / cell.height)
        guard columns > 0, rows > 0 else { return }
        let glyphs = OnboardingCharacterRamp.resolve(size: 10, color: color, in: context)
        let origin = CGPoint(
            x: (size.width - CGFloat(columns) * cell.width + cell.width) / 2,
            y: (size.height - CGFloat(rows) * cell.height + cell.height) / 2
        )
        let middle = CGPoint(x: size.width * center.x, y: size.height * center.y)
        let cosAngle = cos(-angle)
        let sinAngle = sin(-angle)

        for row in 0..<rows {
            for column in 0..<columns where isRevealed(column: column, row: row) {
                let point = CGPoint(
                    x: origin.x + CGFloat(column) * cell.width,
                    y: origin.y + CGFloat(row) * cell.height
                )
                let x = point.x - middle.x
                let y = point.y - middle.y
                let local = CGPoint(x: x * cosAngle - y * sinAngle, y: x * sinAngle + y * cosAngle)
                guard !clearance.contains(local) else { continue }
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

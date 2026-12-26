//
//  WhatsNewTrail.swift
//  kmgccc_player
//
//  Lays the announcement out as stops on a path: narrow blocks that alternate
//  between the two sides, joined by dashed lines that look drawn by hand.
//

import SwiftUI

/// The dashed line from one stop to the next. Each is set by eye, to follow
/// the way the reader's eye moves between those two blocks.
struct WhatsNewTrailLine {
    enum Part: Hashable {
        case block, title, picture, action
    }

    /// A place on a part of a stop, in units of its size, moved by some points.
    struct Spot {
        let part: Part
        let unit: UnitPoint
        var offset = CGSize.zero
    }

    let from: Spot
    let to: Spot
    /// Pulls the middle of the line this way; about half of it shows.
    let pull: CGSize
}

private struct WhatsNewPartsKey: PreferenceKey {
    typealias Parts = [WhatsNewTrailLine.Part: Anchor<CGRect>]

    static let defaultValue: [Int: Parts] = [:]

    static func reduce(value: inout [Int: Parts], nextValue: () -> [Int: Parts]) {
        value.merge(nextValue()) { $0.merging($1) { _, new in new } }
    }
}

extension View {
    /// Lets the lines start from or lead to this part of the stop at `index`.
    func whatsNewPart(_ part: WhatsNewTrailLine.Part, of index: Int) -> some View {
        transformAnchorPreference(key: WhatsNewPartsKey.self, value: .bounds) { stops, bounds in
            stops[index, default: [:]][part] = bounds
        }
    }
}

struct WhatsNewTrail<Stop: View>: View {
    /// One entry for each stop: the line that leaves it.
    let lines: [WhatsNewTrailLine?]
    let lineColor: Color
    @ViewBuilder let stop: (Int) -> Stop

    private static var stopWidth: CGFloat { 296 }
    private static var spacing: CGFloat { 72 }

    var body: some View {
        VStack(spacing: Self.spacing) {
            ForEach(lines.indices, id: \.self) { index in
                stop(index)
                    .frame(width: Self.stopWidth, alignment: .leading)
                    .whatsNewPart(.block, of: index)
                    .frame(maxWidth: .infinity, alignment: index.isMultiple(of: 2) ? .leading : .trailing)
            }
        }
        .backgroundPreferenceValue(WhatsNewPartsKey.self) { stops in
            GeometryReader { geometry in
                ForEach(lines.indices, id: \.self) { index in
                    if let line = lines[index],
                       let from = stops[index]?[line.from.part],
                       let to = stops[index + 1]?[line.to.part] {
                        let drawing = HandDrawnLine(
                            from: line.from.point(in: geometry[from]), to: line.to.point(in: geometry[to]),
                            pull: line.pull, seed: Double(index)
                        )
                        // Exception to the no-stroke rule: this line is the drawing, not an outline.
                        drawing.path
                            .stroke(lineColor, style: StrokeStyle(lineWidth: 1.6, lineCap: .round, dash: drawing.dash))
                    }
                }
            }
            .accessibilityHidden(true)
        }
    }
}

private extension WhatsNewTrailLine.Spot {
    func point(in rect: CGRect) -> CGPoint {
        CGPoint(
            x: rect.minX + rect.width * unit.x + offset.width,
            y: rect.minY + rect.height * unit.y + offset.height
        )
    }
}

private struct HandDrawnLine {
    let path: Path
    /// Fitted to the length, so that the line ends on a whole dash.
    let dash: [CGFloat]

    /// An arc with an unsteady hand: it strays a point or two from the exact
    /// curve and its tips turn slightly the other way, but it has no corners.
    init(from start: CGPoint, to end: CGPoint, pull: CGSize, seed: Double) {
        let control = CGPoint(x: (start.x + end.x) / 2 + pull.width, y: (start.y + end.y) / 2 + pull.height)
        let length = max(1, hypot(pull.width, pull.height))
        let outward = CGVector(dx: pull.width / length, dy: pull.height / length)
        let steps = 14
        let points = (0...steps).map { step in
            let t = Double(step) / Double(steps), rest = 1 - t
            let wobble = 0.9 * sin(t * 6 + seed * 2.1) + 0.3 * sin(t * 11 + seed * 3.7)
            let tips = 1.5 * (exp(-pow(t / 0.16, 2)) + exp(-pow(rest / 0.16, 2)))
            let stray = wobble * sin(.pi * t) + tips
            return CGPoint(
                x: rest * rest * start.x + 2 * rest * t * control.x + t * t * end.x + outward.dx * stray,
                y: rest * rest * start.y + 2 * rest * t * control.y + t * t * end.y + outward.dy * stray
            )
        }
        // Catmull-Rom through the points keeps the line smooth.
        var path = Path()
        path.move(to: points[0])
        for index in 0..<steps {
            let before = points[max(0, index - 1)], here = points[index]
            let next = points[index + 1], after = points[min(steps, index + 2)]
            path.addCurve(
                to: next,
                control1: CGPoint(x: here.x + (next.x - before.x) / 6, y: here.y + (next.y - before.y) / 6),
                control2: CGPoint(x: next.x - (after.x - here.x) / 6, y: next.y - (after.y - here.y) / 6)
            )
        }
        self.path = path

        let drawnLength = zip(points, points.dropFirst()).reduce(0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
        let mark: CGFloat = 5, gap: CGFloat = 7
        let gaps = max(1, ((drawnLength - mark) / (mark + gap)).rounded())
        dash = [mark, max(1, (drawnLength - mark) / gaps - mark)]
    }
}

import SwiftUI

nonisolated enum SkinLayoutAxis: Sendable {
    case horizontal
    case vertical
}

nonisolated enum SkinFlexAlign: Sendable {
    case start
    case center
    case end
    case stretch

    init(_ raw: String) {
        switch raw {
        case "start", "leading", "top": self = .start
        case "end", "trailing", "bottom": self = .end
        case "stretch": self = .stretch
        default: self = .center
        }
    }

    var horizontal: HorizontalAlignment {
        switch self {
        case .start: .leading
        case .end: .trailing
        default: .center
        }
    }

    var vertical: VerticalAlignment {
        switch self {
        case .start: .top
        case .end: .bottom
        default: .center
        }
    }
}

nonisolated enum SkinFlexJustify: Sendable {
    case start
    case center
    case end
    case between
    case around
    case evenly

    init?(_ raw: String) {
        switch raw {
        case "start", "leading", "top": self = .start
        case "center": self = .center
        case "end", "trailing", "bottom": self = .end
        case "between": self = .between
        case "around": self = .around
        case "evenly": self = .evenly
        default: return nil
        }
    }
}

nonisolated struct SkinFlexWeightKey: LayoutValueKey {
    static let defaultValue: CGFloat = 0
}

/// Flex and wrapping flow layout for Scene v2 `row`, `column`, and `stack`.
/// Enabled only when `wrap`, `justify`, `align: "stretch"`, or child `frame.flex` is used;
/// plain containers stay on SwiftUI's `HStack`/`VStack` fast path.
struct SkinFlowLayout: Layout {
    let axis: SkinLayoutAxis
    let spacing: CGFloat
    let lineSpacing: CGFloat
    let align: SkinFlexAlign
    let justify: SkinFlexJustify
    let wrap: Bool

    private struct Item {
        let index: Int
        let flex: CGFloat
        var naturalMain: CGFloat
        var placedMain: CGFloat
        var placedCross: CGFloat
    }

    private struct Line {
        var items: [Item]
        var totalFlex: CGFloat
        var totalMain: CGFloat
        var crossSize: CGFloat
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let mainLimit = finiteLimit(main(of: proposal))
        let crossLimit = finiteLimit(cross(of: proposal))
        let result = arrange(subviews: subviews, mainLimit: mainLimit, crossLimit: crossLimit)
        let maxLineMain = result.lines.map(\.totalMain).max() ?? 0
        let totalCross = result.lines.reduce(0) { $0 + $1.crossSize }
            + lineSpacing * CGFloat(max(0, result.lines.count - 1))
        let finalMain: CGFloat = if let mainLimit, justify != .start || result.hasFlex {
            mainLimit
        } else {
            maxLineMain
        }
        // Vertical stretch columns fill their container width, while horizontal stretch rows
        // hug their tallest item unless given an explicit height.
        let finalCross: CGFloat = if axis == .vertical, !wrap, align == .stretch, let crossLimit {
            max(totalCross, crossLimit)
        } else {
            totalCross
        }
        return size(main: finalMain, cross: finalCross)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        let availableMain = max(0, main(of: bounds.size))
        let availableCross = max(0, cross(of: bounds.size))
        let mainLimit = availableMain.isFinite ? availableMain : nil
        let crossLimit = availableCross.isFinite ? availableCross : nil
        let result = arrange(subviews: subviews, mainLimit: mainLimit, crossLimit: crossLimit)

        var crossCursor: CGFloat = 0
        for line in result.lines {
            let lineCross = (!wrap && result.lines.count == 1) ? max(line.crossSize, availableCross) : line.crossSize
            let count = line.items.count
            let itemsMain = line.items.reduce(0) { $0 + $1.placedMain }
            let baseGapTotal = spacing * CGFloat(max(0, count - 1))
            let freeSpace = line.totalFlex > 0 ? 0 : max(0, availableMain - itemsMain - baseGapTotal)

            let startOffset: CGFloat
            let stepGap: CGFloat
            switch justify {
            case .start:
                startOffset = 0
                stepGap = spacing
            case .center:
                startOffset = freeSpace / 2
                stepGap = spacing
            case .end:
                startOffset = freeSpace
                stepGap = spacing
            case .between:
                startOffset = 0
                stepGap = count > 1 ? spacing + freeSpace / CGFloat(count - 1) : spacing
            case .around:
                let extra = count > 0 ? freeSpace / CGFloat(count) : 0
                startOffset = extra / 2
                stepGap = spacing + extra
            case .evenly:
                let extra = freeSpace / CGFloat(count + 1)
                startOffset = extra
                stepGap = spacing + extra
            }

            var mainCursor = startOffset
            for item in line.items {
                let itemCross: CGFloat
                let crossOffset: CGFloat
                switch align {
                case .start:
                    itemCross = item.placedCross
                    crossOffset = 0
                case .center:
                    itemCross = item.placedCross
                    crossOffset = (lineCross - item.placedCross) / 2
                case .end:
                    itemCross = item.placedCross
                    crossOffset = lineCross - item.placedCross
                case .stretch:
                    itemCross = lineCross
                    crossOffset = 0
                }
                let localOrigin = point(main: mainCursor, cross: crossOffset + crossCursor)
                subviews[item.index].place(
                    at: CGPoint(x: bounds.minX + localOrigin.x, y: bounds.minY + localOrigin.y),
                    anchor: .topLeading,
                    proposal: proposed(main: item.placedMain, cross: itemCross)
                )
                mainCursor += item.placedMain + stepGap
            }
            crossCursor += lineCross + lineSpacing
        }
    }

    private func arrange(subviews: Subviews, mainLimit: CGFloat?, crossLimit: CGFloat?) -> (lines: [Line], hasFlex: Bool) {
        let tolerance: CGFloat = 0.001
        // Avoid passing the container's finite cross limit when children carry maxHeight/maxWidth(.infinity)
        // for stretch on a row or a wrapped column, which would otherwise inflate each line to the viewport.
        let measureCross: CGFloat? = (align == .stretch && (axis == .horizontal || wrap)) ? nil : crossLimit
        var items: [Item] = []
        items.reserveCapacity(subviews.count)
        var hasFlex = false

        for index in subviews.indices {
            let rawFlex = subviews[index][SkinFlexWeightKey.self]
            let flex = rawFlex.isFinite && rawFlex > 0 ? rawFlex : 0
            if flex > 0 { hasFlex = true }

            let measured: CGSize
            if wrap {
                if flex > 0 {
                    // Measure flex items at their natural basis so maxWidth(.infinity) does not
                    // force each item onto its own line before space distribution.
                    let natural = subviews[index].sizeThatFits(proposed(main: nil, cross: measureCross))
                    if let mainLimit, main(of: natural) > mainLimit {
                        measured = subviews[index].sizeThatFits(proposed(main: mainLimit, cross: measureCross))
                    } else {
                        measured = natural
                    }
                } else {
                    measured = subviews[index].sizeThatFits(proposed(main: mainLimit, cross: measureCross))
                }
            } else {
                measured = subviews[index].sizeThatFits(proposed(main: nil, cross: measureCross))
            }

            let fittedMain = max(0, main(of: measured))
            let fittedCross = max(0, cross(of: measured))
            items.append(Item(index: index, flex: flex, naturalMain: fittedMain, placedMain: fittedMain, placedCross: fittedCross))
        }

        var lines: [Line] = []
        if wrap, let mainLimit {
            var current: [Item] = []
            var currentMain: CGFloat = 0
            for item in items {
                let candidate = current.isEmpty ? item.naturalMain : currentMain + spacing + item.naturalMain
                if !current.isEmpty, candidate > mainLimit + tolerance {
                    lines.append(makeLine(current))
                    current = [item]
                    currentMain = item.naturalMain
                } else {
                    current.append(item)
                    currentMain = candidate
                }
            }
            if !current.isEmpty { lines.append(makeLine(current)) }
        } else {
            lines = [makeLine(items)]
        }

        if let mainLimit {
            for lineIndex in lines.indices {
                var lineItems = lines[lineIndex].items
                let gapTotal = spacing * CGFloat(max(0, lineItems.count - 1))
                let totalFlex = lineItems.reduce(0) { $0 + $1.flex }
                if totalFlex > 0 {
                    let fixedMain = lineItems.reduce(0) { $0 + ($1.flex > 0 ? 0 : $1.naturalMain) }
                    let remaining = max(0, mainLimit - fixedMain - gapTotal)
                    for itemIndex in lineItems.indices where lineItems[itemIndex].flex > 0 {
                        let share = remaining * (lineItems[itemIndex].flex / totalFlex)
                        let fitted = subviews[lineItems[itemIndex].index].sizeThatFits(proposed(main: share, cross: measureCross))
                        lineItems[itemIndex].placedMain = share
                        lineItems[itemIndex].placedCross = max(0, cross(of: fitted))
                    }
                    lines[lineIndex] = makeLine(lineItems)
                } else if !wrap {
                    let naturalSum = lineItems.reduce(0) { $0 + $1.naturalMain }
                    if naturalSum + gapTotal > mainLimit + tolerance {
                        var remainingBudget = max(0, mainLimit - gapTotal)
                        var unresolved = Array(lineItems.indices)
                        while !unresolved.isEmpty {
                            let fair = remainingBudget / CGFloat(unresolved.count)
                            let fitting = unresolved.filter { lineItems[$0].naturalMain <= fair }
                            if fitting.isEmpty { break }
                            for idx in fitting {
                                remainingBudget = max(0, remainingBudget - lineItems[idx].naturalMain)
                            }
                            unresolved.removeAll { lineItems[$0].naturalMain <= fair }
                        }
                        if !unresolved.isEmpty {
                            let share = remainingBudget / CGFloat(unresolved.count)
                            for idx in unresolved {
                                let fitted = subviews[lineItems[idx].index].sizeThatFits(proposed(main: share, cross: measureCross))
                                lineItems[idx].placedMain = min(lineItems[idx].naturalMain, max(0, main(of: fitted)))
                                lineItems[idx].placedCross = max(0, cross(of: fitted))
                            }
                            lines[lineIndex] = makeLine(lineItems)
                        }
                    }
                }
            }
        }

        return (lines, hasFlex)
    }

    private func makeLine(_ items: [Item]) -> Line {
        let gapTotal = spacing * CGFloat(max(0, items.count - 1))
        let totalMain = items.reduce(0) { $0 + $1.placedMain } + gapTotal
        let totalFlex = items.reduce(0) { $0 + $1.flex }
        let crossSize = items.map(\.placedCross).max() ?? 0
        return Line(items: items, totalFlex: totalFlex, totalMain: totalMain, crossSize: crossSize)
    }

    private func finiteLimit(_ value: CGFloat?) -> CGFloat? {
        guard let value, value.isFinite else { return nil }
        return max(0, value)
    }

    private func main(of proposal: ProposedViewSize) -> CGFloat? {
        axis == .horizontal ? proposal.width : proposal.height
    }

    private func cross(of proposal: ProposedViewSize) -> CGFloat? {
        axis == .horizontal ? proposal.height : proposal.width
    }

    private func main(of size: CGSize) -> CGFloat {
        axis == .horizontal ? size.width : size.height
    }

    private func cross(of size: CGSize) -> CGFloat {
        axis == .horizontal ? size.height : size.width
    }

    private func size(main: CGFloat, cross: CGFloat) -> CGSize {
        axis == .horizontal ? CGSize(width: main, height: cross) : CGSize(width: cross, height: main)
    }

    private func point(main: CGFloat, cross: CGFloat) -> CGPoint {
        axis == .horizontal ? CGPoint(x: main, y: cross) : CGPoint(x: cross, y: main)
    }

    private func proposed(main: CGFloat?, cross: CGFloat?) -> ProposedViewSize {
        axis == .horizontal ? ProposedViewSize(width: main, height: cross) : ProposedViewSize(width: cross, height: main)
    }
}

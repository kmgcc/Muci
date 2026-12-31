//
//  SkinComponentConfiguration+Values.swift
//  kmgccc_player
//
//  Reads the values a scene gives a component.
//

import MelismaControls
import MuciColor
import MuciInterface
import SwiftUI

extension SkinComponentConfiguration {
    public func boolean(_ key: String, fallback: Bool) -> Bool {
        if case .boolean(let value) = values[key] { return value }
        return fallback
    }

    public func number(_ key: String, fallback: Double) -> Double {
        if case .number(let value) = values[key] { return value }
        return fallback
    }

    public func text(_ key: String, fallback: String = "") -> String {
        if case .text(let value) = values[key] { return value }
        return fallback
    }

    public func color(_ key: String, fallback: Color) -> Color {
        if case .text(let color) = values[key], let value = OKLCHColor(named: color) { return value.swiftUIColor }
        return fallback
    }

    /// The App's animated media controls, sized by `size` (hit target) and `symbolSize`.
    public func mediaControlMetrics(navigation: Bool) -> ControlMetrics {
        let compact = ControlMetrics.compact
        let size = number("size", fallback: compact.hitSize)
        let scale = size / compact.hitSize
        return ControlMetrics(
            hitSize: size,
            playSymbolSize: number("symbolSize", fallback: compact.playSymbolSize * scale),
            skipSymbolSize: number(navigation ? "symbolSize" : "navSymbolSize", fallback: compact.skipSymbolSize * scale)
        )
    }

    public func color(fallback: Color) -> Color {
        if case .text(let color) = values["color"], let value = OKLCHColor(named: color) { return value.swiftUIColor }
        guard case .number(let red) = values["red"],
              case .number(let green) = values["green"],
              case .number(let blue) = values["blue"] else { return fallback }
        return Color(.displayP3, red: red, green: green, blue: blue, opacity: number("opacity", fallback: 1))
    }
}

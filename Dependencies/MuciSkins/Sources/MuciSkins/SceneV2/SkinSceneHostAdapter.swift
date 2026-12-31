import AppKit
import MuciColor
import SwiftUI

/// Everything a scene takes from the App that hosts it. The engine names no App service: the
/// host installs its adapter on the scene's environment, and a scene without one (previews,
/// author tools) runs on whatever its caller feeds `SkinSceneData` directly.
public protocol SkinSceneHostAdapter {
    /// An invisible view that keeps `request.data` current from the host's own sources.
    func feeds(_ request: SkinSceneFeedRequest) -> AnyView
    /// `adaptive: true` on a node: chooses ink for what lies beneath it and writes it to `reading`.
    func adaptive(_ node: AnyView, reading: Binding<SkinBackdropReading?>) -> AnyView
    /// `artwork` with a `track`: that track's artwork, wherever it is in the library.
    func trackArtwork(id: UUID, fills: Bool) -> AnyView
}

public struct SkinSceneFeedRequest {
    public let data: SkinSceneData
    public let program: SkinSceneProgram
    public let snapshot: SkinSceneSnapshot
    public let viewport: SkinViewport
    public let parameters: [String: SkinParameterValue]
}

/// The coordinate space a scene's nodes measure themselves in.
enum SkinSceneSpace {
    nonisolated static let name = "skinScene"
}

/// The ink an adaptive node chose for what lies beneath it.
public struct SkinBackdropReading: Equatable {
    public let usesDarkForeground: Bool
    public let primaryColor: NSColor
    public let secondaryColor: NSColor

    public nonisolated init(usesDarkForeground: Bool, primaryColor: NSColor, secondaryColor: NSColor) {
        self.usesDarkForeground = usesDarkForeground
        self.primaryColor = primaryColor
        self.secondaryColor = secondaryColor
    }
    var primary: Color { Color(nsColor: primaryColor) }
    var secondary: Color { Color(nsColor: secondaryColor) }

    var value: SkinValue {
        let foreground = OKLCHColor(primaryColor)
        return .record([
            "backdrop": .text(usesDarkForeground ? "light" : "dark"),
            "foreground": .color(foreground),
            "secondaryForeground": .color(OKLCHColor(secondaryColor)),
            "surface": .color(foreground.withAlpha(0.07)),
            "surfaceHover": .color(foreground.withAlpha(0.14)),
        ])
    }
}

extension EnvironmentValues {
    /// Dormant nodes stay mounted for their transition but contribute no static layers.
    @Entry var skinBackdropHidden = false
    @Entry public var skinSceneHost: (any SkinSceneHostAdapter)?
    @Entry public var skinBackdropReading: SkinBackdropReading?
}

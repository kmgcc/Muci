import SwiftUI

/// Authors may provide these operations using official components or their own controls.
/// Only recovery operations missing from a fullscreen scene receive host affordances.
public enum SkinSceneControl: String, Hashable {
    case playPause, previous, next, lyricsToggle, fullscreen, quickPanel
    /// The scene draws the queue from `queue.items`, so the host keeps its own panel closed.
    case queue
}

public struct SkinSceneControlsKey: PreferenceKey {
    public static var defaultValue: Set<SkinSceneControl> = []
    public static func reduce(value: inout Set<SkinSceneControl>, nextValue: () -> Set<SkinSceneControl>) {
        value.formUnion(nextValue())
    }
}

extension View {
    public func skinProvidesControls(_ controls: Set<SkinSceneControl>) -> some View {
        preference(key: SkinSceneControlsKey.self, value: controls)
    }
}

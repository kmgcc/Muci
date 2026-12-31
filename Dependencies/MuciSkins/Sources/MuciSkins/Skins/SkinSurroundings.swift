//
//  SkinSurroundings.swift
//  kmgccc_player
//
//  What the skins ask of the App around them.
//

import Foundation

/// Set once at launch, before the first skin is read.
public struct SkinSurroundings {
    /// Adds the components that need the App's own windows, menus and controls.
    var registerComponents: (SkinComponentCatalog) -> Void
    /// The chosen skin or its visualizer changed.
    var selectionChanged: () -> Void
    /// The App ran on this Mac before this version.
    var isUpgradedInstall: () -> Bool

    public init(
        registerComponents: @escaping (SkinComponentCatalog) -> Void,
        selectionChanged: @escaping () -> Void,
        isUpgradedInstall: @escaping () -> Bool
    ) {
        self.registerComponents = registerComponents
        self.selectionChanged = selectionChanged
        self.isUpgradedInstall = isUpgradedInstall
    }

    public static var current: SkinSurroundings {
        get {
            guard let installed else { preconditionFailure("The skins were used before their surroundings were set") }
            return installed
        }
        set { installed = newValue }
    }
    private static var installed: SkinSurroundings?
}

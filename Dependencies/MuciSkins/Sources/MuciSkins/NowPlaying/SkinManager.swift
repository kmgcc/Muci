//
//  SkinManager.swift
//  myPlayer2
//
//  kmgccc_player - Now Playing Skin Manager
//

import MuciModels
import SwiftUI

@Observable
@MainActor
public final class SkinManager {
    public let catalog: SkinCatalog

    public init(catalog: SkinCatalog = SkinRegistry.catalog) {
        self.catalog = catalog
    }

    var selectedSkinID: String {
        get { resolveSkinID(AppSettings.shared.selectedNowPlayingSkinID) }
        set { AppSettings.shared.selectedNowPlayingSkinID = resolveSkinID(newValue) }
    }

    var selectedSkin: any NowPlayingSkin {
        skin(for: selectedSkinID)
    }

    public func skin(for id: String) -> any NowPlayingSkin {
        catalog.registeredSkin(for: resolveSkinID(id))
            ?? SkinRegistry.skin(for: SkinRegistry.defaultSkinID)
    }

    public func removePackage(_ skinID: String, settings: AppSettings) throws {
        let windowSelected = settings.selectedNowPlayingSkinID == skinID
        let fullscreenSelected = settings.fullscreen.skinID == skinID
        try catalog.packages.removePackage(skinID)
        // An imported or shipped package with the same ID may take its place; the selection then stays.
        guard catalog.registeredSkin(for: skinID) == nil else { return }
        if windowSelected { settings.selectedNowPlayingSkinID = SkinRegistry.defaultSkinID }
        if fullscreenSelected { settings.fullscreen.setSkinID(SkinRegistry.defaultFullscreenSkinID) }
    }

    private func resolveSkinID(_ id: String) -> String {
        if catalog.skins(for: .window).contains(where: { $0.id == id }) {
            return id
        }
        return SkinRegistry.defaultSkinID
    }
}

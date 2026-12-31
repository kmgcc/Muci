//
//  SkinRegistry.swift
//  myPlayer2
//
//  kmgccc_player - Now Playing Skin Registry
//

import Foundation
import PlayerAutomationProtocol
import SwiftUI

public struct SkinOption: Identifiable {
    public let id: String
    public let name: String
    let detail: String
    let systemImage: String
    /// Imported or linked packages, which carry package actions on their cards.
    public let isCustomPackage: Bool
    /// What the author put on the card's side strip; nil draws no strip.
    public let sidebar: SkinCardSidebarText?

    init(_ skin: any NowPlayingSkin) {
        id = skin.id
        name = skin.name
        detail = skin.detail
        systemImage = skin.systemImage
        let package = skin as? PackagedSkin
        isCustomPackage = package?.isExportable == true
        sidebar = package.flatMap { SkinCardSidebarText(manifest: $0.manifest) }
    }
}

/// The resolved text of a card's side strip.
public struct SkinCardSidebarText: Equatable {
    public let label: String?
    public let author: String?

    init?(manifest: SkinPackageManifest) {
        guard let sidebar = manifest.sidebar, sidebar.visible else { return nil }
        func trimmed(_ text: String?) -> String? {
            guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            return text
        }
        label = trimmed(sidebar.label)
        if sidebar.showsAuthor, let name = trimmed(manifest.author) {
            author = sidebar.showsAuthorPrefix ? SkinCardSidebar.authorPrefix + name : name
        } else {
            author = nil
        }
        guard label != nil || author != nil else { return nil }
    }
}

public enum SkinRegistry {

    /// Keep every custom skin entry point on the same temporary release gate.
    public static let customizationEnabled = SkinCustomizationAvailability.isEnabled

    public static let catalog: SkinCatalog = {
        let renderers: [any NowPlayingSkin] = [
            ClassicLEDSkin(), AppleStyleSkin(), RotatingCoverSkin(),
            KmgcccCassetteSkin(), FullscreenCoverGradientBlurSkin(),
        ]
        let catalog = SkinCatalog(skins: [])
        SkinSurroundings.current.registerComponents(catalog.components)
        for renderer in renderers {
            catalog.registerBundled(renderer)
        }
        catalog.packages.loadShipped()
        if customizationEnabled {
            catalog.packages.loadInstalled()
            catalog.developmentDirectories.restore()
        }
        #if DEBUG
        if customizationEnabled && CommandLine.arguments.contains("--skin-development-example") {
            catalog.register(MinimalSkinExample())
            SkinDevelopmentScenes.packages(in: catalog).forEach { catalog.register($0) }
        }
        #endif
        return catalog
    }()

    static var skins: [any NowPlayingSkin] { catalog.skins }

    public static func registeredDescriptor(for id: String) -> SkinDescriptor? {
        catalog.registeredSkin(for: id)?.descriptor
    }

    public static func descriptor(for id: String) -> SkinDescriptor {
        skin(for: id).descriptor
    }

    public static func releaseCachedResources() async {
        for skin in skins {
            await skin.releaseCachedResources()
        }
    }

    @MainActor
    public static func releaseInactiveCachedResources() async {
        for skin in skins {
            // A scene may borrow another skin's artwork/background component.
            // Catalogue-wide retirement waits until every skin host has left.
            guard SkinSession.activeSkinIDs.isEmpty else { return }
            await skin.releaseCachedResources()
        }
    }

    public static let defaultSkinID: String = "kmgccc.cassette"

    /// Built-in skin that recovery falls back to: a failed or removed package
    /// must land on something that always renders.
    public static let defaultFullscreenSkinID: String = "kmgccc.cassette"

    /// Fullscreen skin of an installation that never chose one.
    static let newInstallFullscreenSkinID: String = "user.zichao"

    public static var fullscreenSkins: [any NowPlayingSkin] {
        catalog.skins(for: .fullscreen)
    }

    static var nowPlayingSkins: [any NowPlayingSkin] {
        catalog.skins(for: .window)
    }

    public static func skin(for id: String) -> any NowPlayingSkin {
        let resolvedID = SkinRoutePolicy.resolvedID(
            requestedID: id,
            availableIDs: skins.map(\.id),
            defaultID: defaultSkinID,
            fallbackID: ClassicLEDSkin.id
        )
        return skins.first(where: { $0.id == resolvedID }) ?? ClassicLEDSkin()
    }

    public static func fullscreenSkin(for id: String) -> any NowPlayingSkin {
        let fallbackID = ClassicLEDSkin.id
        let resolvedID = SkinRoutePolicy.resolvedID(
            requestedID: id,
            availableIDs: fullscreenSkins.map(\.id),
            defaultID: fallbackID,
            fallbackID: fallbackID
        )
        return fullscreenSkins.first { $0.id == resolvedID } ?? ClassicLEDSkin()
    }

    static var options: [SkinOption] {
        skins.map(SkinOption.init)
    }

    public static var fullscreenOptions: [SkinOption] {
        fullscreenSkins.enumerated().sorted { lhs, rhs in
            let leftOrder = lhs.element.descriptor.fullscreenOrder
            let rightOrder = rhs.element.descriptor.fullscreenOrder
            return leftOrder == rightOrder ? lhs.offset < rhs.offset : leftOrder < rightOrder
        }.map { SkinOption($0.element) }
    }

    public static var nowPlayingOptions: [SkinOption] {
        nowPlayingSkins.map(SkinOption.init)
    }
}

//
//  SkinRegistry.swift
//  myPlayer2
//
//  kmgccc_player - Now Playing Skin Registry
//

import Foundation
import PlayerAutomationProtocol
import SwiftUI

struct SkinOption: Identifiable {
    let id: String
    let name: String
    let detail: String
    let systemImage: String
    /// Imported or linked packages, which carry package actions on their cards.
    let isCustomPackage: Bool
    /// What the author put on the card's side strip; nil draws no strip.
    let sidebar: SkinCardSidebarText?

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
struct SkinCardSidebarText: Equatable {
    let label: String?
    let author: String?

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

enum SkinRegistry {

    /// Keep every custom skin entry point on the same temporary release gate.
    static let customizationEnabled = SkinCustomizationAvailability.isEnabled

    static let catalog: SkinCatalog = {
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

    static func registeredDescriptor(for id: String) -> SkinDescriptor? {
        catalog.registeredSkin(for: id)?.descriptor
    }

    static func descriptor(for id: String) -> SkinDescriptor {
        skin(for: id).descriptor
    }

    static func releaseCachedResources() async {
        for skin in skins {
            await skin.releaseCachedResources()
        }
    }

    @MainActor
    static func releaseInactiveCachedResources() async {
        for skin in skins {
            // A scene may borrow another skin's artwork/background component.
            // Catalogue-wide retirement waits until every skin host has left.
            guard SkinSession.activeSkinIDs.isEmpty else { return }
            await skin.releaseCachedResources()
        }
    }

    static let defaultSkinID: String = "kmgccc.cassette"

    /// Built-in skin that recovery falls back to: a failed or removed package
    /// must land on something that always renders.
    static let defaultFullscreenSkinID: String = "kmgccc.cassette"

    /// Fullscreen skin of an installation that never chose one.
    static let newInstallFullscreenSkinID: String = "user.zichao"

    static var fullscreenSkins: [any NowPlayingSkin] {
        catalog.skins(for: .fullscreen)
    }

    static var nowPlayingSkins: [any NowPlayingSkin] {
        catalog.skins(for: .window)
    }

    static func skin(for id: String) -> any NowPlayingSkin {
        let resolvedID = SkinRoutePolicy.resolvedID(
            requestedID: id,
            availableIDs: skins.map(\.id),
            defaultID: defaultSkinID,
            fallbackID: ClassicLEDSkin.id
        )
        return skins.first(where: { $0.id == resolvedID }) ?? ClassicLEDSkin()
    }

    static func fullscreenSkin(for id: String) -> any NowPlayingSkin {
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

    static var fullscreenOptions: [SkinOption] {
        fullscreenSkins.enumerated().sorted { lhs, rhs in
            let leftOrder = lhs.element.descriptor.fullscreenOrder
            let rightOrder = rhs.element.descriptor.fullscreenOrder
            return leftOrder == rightOrder ? lhs.offset < rhs.offset : leftOrder < rightOrder
        }.map { SkinOption($0.element) }
    }

    static var nowPlayingOptions: [SkinOption] {
        nowPlayingSkins.map(SkinOption.init)
    }
}

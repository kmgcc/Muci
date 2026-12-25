//
//  WhatsNewController.swift
//  kmgccc_player
//
//  Puts the release announcement on the main window.
//

import Observation
import SwiftUI

@MainActor
@Observable
final class WhatsNewController {
    private static let modalID = "whatsNew"

    let announcement: WhatsNewAnnouncement

    /// The card has made room for the page it opened. The sidebar offers to
    /// bring it back. Until the user closes it for good it stays unseen, so it
    /// also returns at the next launch.
    private(set) var isSetAside = false

    /// The announcement came up while an old library still waited to be upgraded.
    @ObservationIgnored private var waitsForLibrary = false
    @ObservationIgnored private unowned let appSession: AppSessionHost
    @ObservationIgnored private let coordinator: AppPromptCoordinator
    @ObservationIgnored private let modalPresenter: MainWindowModalPresenter

    init(
        appSession: AppSessionHost,
        coordinator: AppPromptCoordinator,
        announcement: WhatsNewAnnouncement = .current,
        modalPresenter: MainWindowModalPresenter = .shared
    ) {
        self.appSession = appSession
        self.coordinator = coordinator
        self.announcement = announcement
        self.modalPresenter = modalPresenter
    }

    func isAvailable(_ action: WhatsNewAction) -> Bool {
        switch action {
        case .tryMenuBarPlayer: AppSettings.shared.menuBarEnabled
        case .openSettings: true
        // A library that keeps its own files has no sources page.
        case .showMusicSources: appSession.storeSession?.isManaged == false
        }
    }

    // MARK: - Presentation

    /// Asks for the announcement this install has not seen.
    func requestIfNeeded() {
        guard WhatsNewConfig.shouldShowWhatsNew() else { return }
        request(isUserInitiated: false)
    }

    /// Shows the announcement that waited for the upgrade, once its card closes.
    func libraryDidOpen() {
        guard waitsForLibrary else { return }
        waitsForLibrary = false
        requestIfNeeded()
    }

    /// Brings back the card that was set aside.
    func reopen() {
        request(isUserInitiated: true)
    }

    #if DEBUG
    func previewForDebugging() {
        request(isUserInitiated: true)
    }
    #endif

    private func request(isUserInitiated: Bool) {
        coordinator.submit(AppPromptRequest(
            id: .whatsNew, tier: .release, isUserInitiated: isUserInitiated
        ) { [weak self] in
            self?.present(isUserInitiated: isUserInitiated) ?? false
        })
    }

    /// At launch this runs before the main window exists; the card then waits
    /// for the window. In fullscreen it stays unseen until the next launch.
    ///
    /// The upgrade card goes first by its tier. Closed without an upgrade, it
    /// leaves no library to introduce, so the announcement keeps waiting.
    private func present(isUserInitiated: Bool) -> Bool {
        if !isUserInitiated, appSession.awaitsLibraryUpgrade {
            waitsForLibrary = true
            return false
        }
        guard !modalPresenter.isPresenting,
              !FullscreenWindowManager.shared.usesFullscreenPlayerUI else { return false }
        isSetAside = false
        modalPresenter.present(MainWindowModal(
            id: Self.modalID,
            content: AnyView(WhatsNewView(controller: self)),
            onDefaultAction: { [weak self] in self?.close() }
        ))
        return true
    }

    /// Closes the announcement for good, on the window or set aside.
    func close() {
        WhatsNewConfig.markAsSeen()
        isSetAside = false
        takeDownCard()
    }

    private func setAside() {
        isSetAside = true
        AppKitMainSplitWindowController.setSidebarVisible(true)
        takeDownCard()
    }

    private func takeDownCard() {
        modalPresenter.dismiss(id: Self.modalID)
        coordinator.finish(.whatsNew)
    }

    func perform(_ action: WhatsNewAction) {
        switch action {
        case .tryMenuBarPlayer:
            AppDelegate.shared?.menuBarController.openPopover()
        case .openSettings(let category, let anchor):
            appSession.uiState.requestSettingsNavigation(category: category, anchor: anchor)
        case .showMusicSources:
            setAside()
            appSession.storeSession?.browse?.push(.folders)
            appSession.uiState.showLibrary()
        }
    }
}

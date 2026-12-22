//
//  LibraryUpgradeFlow.swift
//  kmgccc_player
//
//  Puts the upgrade card on the main window: at launch when only an old
//  library is there, and when the user asks for it.
//

import Foundation
import MuciLibraryStore
import Observation
import SwiftUI

@MainActor
@Observable
final class LibraryUpgradeFlow {
    private static let modalID = "libraryUpgrade"

    let migration: LibraryMigrationController
    /// Counts requests, so that the Settings sheet can step aside.
    private(set) var requestCount = 0

    @ObservationIgnored private let libraries: LibraryManager
    @ObservationIgnored private let coordinator: AppPromptCoordinator
    @ObservationIgnored private let modalPresenter: MainWindowModalPresenter

    init(libraries: LibraryManager, coordinator: AppPromptCoordinator, modalPresenter: MainWindowModalPresenter = .shared) {
        self.libraries = libraries
        self.coordinator = coordinator
        self.modalPresenter = modalPresenter
        migration = LibraryMigrationController(libraries: libraries)
    }

    /// The given library, else the one whose upgrade stopped midway, else the
    /// first that waits. It appears once nothing else is asking for attention.
    func request(_ library: LegacyLibrary? = nil) {
        let waiting = migration.waiting
        guard let library = library ?? waiting.first(where: { $0.started != nil }) ?? waiting.first else { return }
        requestCount += 1
        migration.select(library)
        coordinator.submit(AppPromptRequest(id: .libraryUpgrade, tier: .blocking) { [weak self] in self?.present() ?? false })
    }

    /// For a folder someone opened. False while another card is up, such as
    /// the onboarding.
    func request(at url: URL) -> Bool {
        guard !modalPresenter.isPresenting, !migration.isRunning else { return false }
        Task {
            guard let library = await libraries.legacyLibrary(at: url) else { return }
            request(library)
        }
        return true
    }

    private func present() -> Bool {
        guard !modalPresenter.isPresenting, !FullscreenWindowManager.shared.usesFullscreenPlayerUI else { return false }
        modalPresenter.present(MainWindowModal(
            id: Self.modalID,
            content: AnyView(LibraryUpgradeView(migration: migration, onClose: { [weak self] in self?.close() })),
            onDefaultAction: { [weak self] in self?.performPrimaryAction() }
        ))
        return true
    }

    func close() {
        guard !migration.isRunning else { return }
        modalPresenter.dismiss(id: Self.modalID)
        coordinator.finish(.libraryUpgrade)
    }

    /// Return: what the filled button does.
    func performPrimaryAction() {
        switch migration.phase {
        case .ready(let assessment):
            if assessment.canStart { migration.start() } else { migration.check() }
        case .paused: migration.start()
        case .failed(let failure):
            if failure.canGoOn { migration.start() } else { close() }
        case .finished: close()
        case .checking, .running, .stopping, .opening: break
        }
    }
}

extension LibraryMigrationController.Failure {
    /// A result that is not right stays wrong however often it is checked.
    var canGoOn: Bool {
        if case .notVerified = self { return false }
        return true
    }
}

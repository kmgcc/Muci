//
//  OnboardingController.swift
//  kmgccc_player
//
//  Decides when the onboarding appears, and what follows it.
//

import Foundation
import MuciModels
import MuciPlayer
import Observation
import SwiftUI

@MainActor
@Observable
final class OnboardingController {
    private enum Keys {
        /// Set from the first presentation until the onboarding ends, so one
        /// interrupted by quitting the App resumes at the next launch.
        static let pending = "kmgccc_player.onboarding.pending"
    }

    private static let modalID = "onboarding"
    private static let invitationModalID = "onboarding.firstTrack"
    private static let invitationCheckInterval: Duration = .seconds(5)

    /// Counts requests from Settings, so its sheet can step aside.
    private(set) var revisitRequestCount = 0

    @ObservationIgnored private unowned let appSession: AppSessionHost
    @ObservationIgnored private let modalPresenter: MainWindowModalPresenter
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var model: OnboardingModel?
    @ObservationIgnored private var invitationTask: Task<Void, Never>?
    @ObservationIgnored private var firstReadyTrack: Track?

    init(
        appSession: AppSessionHost,
        modalPresenter: MainWindowModalPresenter = .shared,
        defaults: UserDefaults = PromptDefaults.store
    ) {
        self.appSession = appSession
        self.modalPresenter = modalPresenter
        self.defaults = defaults
    }

    #if DEBUG
    var debugModel: OnboardingModel? { model }
    #endif

    private var coordinator: AppPromptCoordinator { appSession.promptCoordinator }

    /// The first launch of a fresh install, or one whose onboarding was interrupted.
    var ownsFirstLaunch: Bool {
        defaults.bool(forKey: Keys.pending) || WhatsNewConfig.shouldShowWelcome
    }

    func requestFirstLaunch() {
        defaults.set(true, forKey: Keys.pending)
        request(isFirstLaunch: true)
    }

    /// Runs the onboarding again. It waits until Settings has closed.
    func requestRevisit() {
        revisitRequestCount += 1
        request(isFirstLaunch: false)
    }

    private func request(isFirstLaunch: Bool) {
        coordinator.submit(AppPromptRequest(
            id: .onboarding, tier: .blocking, isUserInitiated: !isFirstLaunch
        ) { [weak self] in
            self?.present(isFirstLaunch: isFirstLaunch) ?? false
        })
    }

    private func present(isFirstLaunch: Bool) -> Bool {
        guard model == nil, !FullscreenWindowManager.shared.usesFullscreenPlayerUI else { return false }
        invitationTask?.cancel()
        let model = OnboardingModel(
            appSession: appSession,
            isFirstLaunch: isFirstLaunch,
            onFinish: { [weak self] entersFullscreen in
                self?.finish(isFirstLaunch: isFirstLaunch, entersFullscreen: entersFullscreen)
            }
        )
        self.model = model
        modalPresenter.present(MainWindowModal(
            id: Self.modalID,
            content: AnyView(OnboardingView(model: model)),
            backdrop: AnyView(OnboardingBackdrop(model: model)),
            onDefaultAction: { model.performPrimaryAction() }
        ))
        return true
    }

    private func finish(isFirstLaunch: Bool, entersFullscreen: Bool) {
        guard let model else { return }
        self.model = nil
        if isFirstLaunch {
            defaults.removeObject(forKey: Keys.pending)
            WhatsNewConfig.markAsSeen()
        }
        // The toolbar returns first: attaching it would end a fullscreen entry.
        modalPresenter.dismiss(id: Self.modalID)
        if entersFullscreen {
            FullscreenWindowManager.shared.showFullscreenPlayerInWindow()
        } else if model.expectsLibraryTracks, model.chosenTrackID == nil {
            inviteToFirstTrack()
        }
        coordinator.finish(.onboarding)
        Task { [appSession] in
            _ = await appSession.ensureLibraryForOnboarding(handsOverOnFailure: true)
            appSession.offerLibraryUpgradeIfNeeded()
        }
    }

    // MARK: - First track invitation

    /// For users who left before their first song was ready: a card offers it
    /// once lyrics have arrived.
    private func inviteToFirstTrack() {
        invitationTask?.cancel()
        guard !coordinator.holdsBackUnsolicitedPrompts else { return }
        invitationTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.invitationCheckInterval)
                guard !Task.isCancelled, let self else { return }
                // The user got there alone.
                guard !FullscreenWindowManager.shared.usesFullscreenPlayerUI else { return }
                guard let session = self.appSession.storeSession,
                      let track = await OnboardingModel.readyTracks(in: session, includesTracksWithoutLyrics: false).first else { continue }
                guard !Task.isCancelled else { return }
                self.firstReadyTrack = track
                if self.coordinator.isActive(.onboardingFirstTrack) { return }
                self.coordinator.submit(AppPromptRequest(id: .onboardingFirstTrack, tier: .discovery) { [weak self] in
                    self?.presentInvitation() ?? false
                })
            }
        }
    }

    private func presentInvitation() -> Bool {
        guard let window = AppKitMainSplitWindowController.mainWindow,
              window.isVisible, !window.isMiniaturized, window.attachedSheet == nil,
              !modalPresenter.isPresenting,
              !FullscreenWindowManager.shared.usesFullscreenPlayerUI,
              firstReadyTrack != nil else { return false }
        invitationTask?.cancel()
        let card = FeatureDiscoveryCardView(
            copy: FeatureDiscoveryCopy(
                featureName: "播放你的第一首歌",
                badgeForUpgradedUsers: "已准备好",
                badgeForNewUsers: "已准备好",
                body: "歌曲与歌词已经准备好，在全屏中欣赏它的词与画面。",
                primaryButtonTitle: "进入全屏播放",
                secondaryButtonTitle: "稍后"
            ),
            cohort: .newInstall,
            preview: FeatureDiscoveryCatalog.zichaoSkin.preview,
            onPrimary: { [weak self] in self?.closeInvitation(plays: true) },
            onSecondary: { [weak self] in self?.closeInvitation(plays: false) }
        )
        modalPresenter.present(MainWindowModal(
            id: Self.invitationModalID,
            content: AnyView(card),
            onDefaultAction: { [weak self] in self?.closeInvitation(plays: true) }
        ))
        return true
    }

    private func closeInvitation(plays: Bool) {
        modalPresenter.dismiss(id: Self.invitationModalID)
        if plays, let playbackCoordinator = appSession.playbackCoordinator {
            let presentation = playbackCoordinator.presentation
            if !presentation.hasTrack || !presentation.isPlaying, let track = firstReadyTrack {
                playbackCoordinator.playTracks([track])
            }
            FullscreenWindowManager.shared.showFullscreenPlayerInWindow()
        }
        coordinator.finish(.onboardingFirstTrack)
    }
}

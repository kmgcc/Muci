//
//  MenuBarAudioListener.swift
//  myPlayer2
//
//  Decides when a menu bar identifier listens to the music and when it may show it.
//  Shared by the identifiers that light up with the sound.
//

import Foundation
import MuciAudio

@MainActor
final class MenuBarAudioListener {
    struct Conditions: Equatable {
        var isVisible = false
        var isEnabled = false
        var isPlaying = false
        var isExternal = false
        /// The user has turned on capture of other players' audio.
        var externalCaptureEnabled = false
        /// Captured audio is arriving.
        var hasLiveExternalAudio = false
    }

    /// Spectrum levels (0...1), low to high. Called only while `isLive`.
    var onLevels: (([Float]) -> Void)?
    var onLiveChanged: ((Bool) -> Void)?
    private(set) var isLive = false

    var conditions = Conditions() {
        didSet { if conditions != oldValue { reconcile() } }
    }

    var isInWindow = false {
        didSet { if isInWindow != oldValue { reconcile() } }
    }

    private let service = AudioVisualizationService.shared
    private var consumerID: UUID?

    isolated deinit {
        if let consumerID { service.removeConsumer(consumerID) }
    }

    func stop() {
        conditions = Conditions()
    }

    private func reconcile() {
        // Listening is what makes external capture start, so it must not wait for live audio.
        let shouldListen = isInWindow && conditions.isVisible && conditions.isEnabled
            && conditions.isPlaying
            && (!conditions.isExternal || conditions.externalCaptureEnabled)
        if shouldListen {
            if consumerID == nil {
                consumerID = service.addConsumer { [weak self] levels in
                    guard let self, self.isLive else { return }
                    self.onLevels?(levels)
                }
            }
        } else if let consumerID {
            service.removeConsumer(consumerID)
            self.consumerID = nil
        }

        let live = shouldListen && (!conditions.isExternal || conditions.hasLiveExternalAudio)
        guard live != isLive else { return }
        isLive = live
        onLiveChanged?(live)
    }
}

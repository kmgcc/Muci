import Foundation
import MuciAudio
import MuciModels
import Observation
import os

@Observable
@MainActor
final class SkinAudioFeed {
    public enum Availability {
        /// No live lease. Pause keeps its last frame; hidden scenes clear it.
        case inactive
        /// Local PCM is being sampled for this visible, playing scene.
        case localAudio
        /// External player PCM is being captured via Core Audio Process Tap.
        case externalAudio
        /// The visible scene uses an external source without live PCM capture.
        case externalAudioUnavailable

        var isLiveAudio: Bool {
            self == .localAudio || self == .externalAudio
        }
    }

    private struct PendingFrameState {
        var frame: AudioAnalysisData?
        var generation: UInt64 = 0
        var scheduled: Bool = false
    }

    private(set) var frame: AudioAnalysisData?
    private(set) var availability = Availability.inactive
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var consumerID: UUID?
    @ObservationIgnored private var visibilityLeaseID: UUID?
    @ObservationIgnored private var provider: LEDMeterServiceProvider?
    @ObservationIgnored private let mailbox = OSAllocatedUnfairLock(initialState: PendingFrameState())

    func update(provider: LEDMeterServiceProvider, source: PlaybackSource, active: Bool, isPlaying: Bool) {
        let hasExternalLive = source.isExternal && provider.usesLiveExternalAudio
        let next: Availability
        if !active {
            next = .inactive
        } else if source == .local {
            next = isPlaying ? .localAudio : .inactive
        } else if hasExternalLive {
            next = isPlaying ? .externalAudio : .inactive
        } else {
            next = .externalAudioUnavailable
        }

        if active && source.isExternal {
            if visibilityLeaseID == nil {
                visibilityLeaseID = AudioVisualizationVisibilityRegistry.shared.acquire(.skinAudio)
            }
        } else if let visibilityLeaseID {
            AudioVisualizationVisibilityRegistry.shared.release(visibilityLeaseID)
            self.visibilityLeaseID = nil
        }

        let keepsPausedFrame = active && !isPlaying && (source == .local || hasExternalLive)
        guard next != availability else {
            if next == .inactive && !keepsPausedFrame { frame = nil }
            return
        }
        releaseConsumer(clearFrame: !keepsPausedFrame, keepVisibilityLease: active && source.isExternal)
        availability = next
        guard next.isLiveAudio else { return }
        self.provider = provider
        provider.acquireSession()
        let expectedGeneration = generation
        let mailbox = self.mailbox
        consumerID = AudioAnalysisHub.shared.addConsumer { [weak self, mailbox] incoming in
            let shouldSchedule = mailbox.withLock { state -> Bool in
                state.frame = incoming
                state.generation = expectedGeneration
                if state.scheduled { return false }
                state.scheduled = true
                return true
            }
            guard shouldSchedule else {
                AudioPipelineLatencyTracker.shared.recordCoalescedFrame()
                return
            }
            Task { @MainActor [weak self, mailbox] in
                guard let self else { return }
                let drained = mailbox.withLock { state -> (frame: AudioAnalysisData?, generation: UInt64) in
                    let snapshot = (state.frame, state.generation)
                    state.scheduled = false
                    return snapshot
                }
                guard self.availability.isLiveAudio,
                      self.generation == drained.generation,
                      let nextFrame = drained.frame else { return }
                self.receive(nextFrame)
            }
        }
    }

    /// Apply a frame from the active Hub subscription.
    func receive(_ frame: AudioAnalysisData) {
        guard availability.isLiveAudio else { return }
        self.frame = frame
        AudioPipelineLatencyTracker.shared.recordRenderConsumed(stamp: frame.timingStamp)
    }

    func stop() {
        releaseConsumer(clearFrame: true, keepVisibilityLease: false)
        availability = .inactive
    }

    private func releaseConsumer(clearFrame: Bool, keepVisibilityLease: Bool) {
        generation &+= 1
        if let consumerID { AudioAnalysisHub.shared.removeConsumer(consumerID) }
        consumerID = nil
        provider?.releaseSession()
        provider = nil
        if !keepVisibilityLease, let visibilityLeaseID {
            AudioVisualizationVisibilityRegistry.shared.release(visibilityLeaseID)
            self.visibilityLeaseID = nil
        }
        if clearFrame { frame = nil }
    }
}

struct SkinAudioData {
    let frame: AudioAnalysisData?
    let availability: SkinAudioFeed.Availability
}

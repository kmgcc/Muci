import SwiftUI

/// The App's side of a skin scene: data feeds from its services, the backdrop readability
/// map, and library artwork. `SkinSceneHost` installs it; the engine sees only the protocol.
struct SkinSceneAppHost: SkinSceneHostAdapter {
    func feeds(_ request: SkinSceneFeedRequest) -> AnyView {
        AnyView(SkinSceneFeeds(data: request.data, program: request.program, snapshot: request.snapshot,
                               viewport: request.viewport, parameters: request.parameters))
    }

    func backdrop(_ scene: AnyView, snapshot: SkinSceneSnapshot, size: CGSize, enabled: Bool) -> AnyView {
        AnyView(SkinSceneBackdropRoot(content: scene, snapshot: snapshot, size: size, enabled: enabled))
    }

    func adaptive(_ node: AnyView, reading: Binding<SkinBackdropReading?>) -> AnyView {
        AnyView(node.modifier(SkinAdaptiveBackdropProbe(reading: reading)))
    }

    func trackArtwork(id: UUID, fills: Bool) -> AnyView {
        AnyView(SkinQueueTrackArtwork(trackID: id, fills: fills))
    }
}

/// A lease on the shared analysis Hub and LED provider. A scene holds at most one, only while
/// a visible node reads audio and live audio (local or captured external) is running.
@MainActor
final class SkinSceneAudioLease {
    private var consumerID: UUID?
    private var ledConsumerID: UUID?
    private var visibilityLeaseID: UUID?
    private var provider: LEDMeterServiceProvider?
    private var generation: UInt64 = 0

    func update(_ audio: SkinSceneAudio, provider: LEDMeterServiceProvider, source: PlaybackSource,
                active: Bool, isPlaying: Bool, usesLED: Bool) {
        let hasExternalLive = source.isExternal && provider.usesLiveExternalAudio
        let next: SkinSceneAudio.Availability
        if !active {
            next = .inactive
        } else if source == .local {
            next = isPlaying ? .localAudio : .inactive
        } else if hasExternalLive {
            next = isPlaying ? .externalAudio : .inactive
        } else {
            next = .externalAudioUnavailable
        }

        // Hold a visibility lease whenever an active scene reads audio in external
        // mode so ExternalAudioCaptureCoordinator knows a surface needs live PCM.
        if active && source.isExternal {
            if visibilityLeaseID == nil {
                visibilityLeaseID = AudioVisualizationVisibilityRegistry.shared.acquire(.skinAudio)
            }
        } else if let visibilityLeaseID {
            AudioVisualizationVisibilityRegistry.shared.release(visibilityLeaseID)
            self.visibilityLeaseID = nil
        }

        let keepsPausedFrame = active && !isPlaying && (source == .local || hasExternalLive)
        guard next != audio.availability || (next.isLiveAudio && usesLED != (ledConsumerID != nil)) else { return }
        release(audio, clear: !keepsPausedFrame, keepVisibilityLease: active && source.isExternal)
        audio.availability = next
        guard next.isLiveAudio else { return }
        self.provider = provider
        provider.acquireSession()
        let expected = generation
        // Keep a lightweight hub consumer registration purely to express active
        // demand; `SkinSceneAudio.pullLatestFromHubIfNeeded()` reads the newest
        // frame directly on Metal / display-link render ticks with zero Task backlog.
        consumerID = AudioAnalysisHub.shared.addConsumer { _ in }
        audio.pullLatestFromHubIfNeeded()
        if usesLED {
            ledConsumerID = provider.addFrameConsumer { [weak self, weak audio] metrics, _ in
                guard let self, let audio, self.generation == expected else { return }
                audio.receiveMeter(level: Double(metrics.level), leds: metrics.leds.map(Double.init))
            }
        }
    }

    func stop(_ audio: SkinSceneAudio) {
        release(audio, clear: true, keepVisibilityLease: false)
        audio.availability = .inactive
    }

    private func release(_ audio: SkinSceneAudio, clear: Bool, keepVisibilityLease: Bool) {
        generation &+= 1
        if let consumerID { AudioAnalysisHub.shared.removeConsumer(consumerID) }
        if let ledConsumerID { provider?.removeFrameConsumer(ledConsumerID) }
        consumerID = nil
        ledConsumerID = nil
        provider?.releaseSession()
        provider = nil
        if !keepVisibilityLease, let visibilityLeaseID {
            AudioVisualizationVisibilityRegistry.shared.release(visibilityLeaseID)
            self.visibilityLeaseID = nil
        }
        if clear { audio.clear() }
    }
}

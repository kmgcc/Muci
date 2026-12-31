//
//  DebugLaunchScenario.swift
//  kmgccc_player
//

import AppKit
import MuciFoundation
import MuciInterface
import MuciLibraryStore
import MuciModels
import MuciPlayer
import MuciSkins

nonisolated enum DebugLaunchScenarioPolicy {
    static func allowsScenario(isDebugBuild: Bool, environment: [String: String]) -> Bool {
        isDebugBuild || environment["KMGCCC_DEBUG_UI_HOOKS"] == "1"
    }
}

struct DebugLaunchScenario {
    enum LibrarySelectionMode: String {
        case allSongs
        case firstPlaylist
        case largestPlaylist
        case smallestPlaylist
    }

    let trackID: UUID?
    let fullscreenSkinID: String?
    let showFullscreen: Bool
    let showEmbeddedFullscreen: Bool
    let quitAfterSeconds: TimeInterval?
    let autoNextInterval: TimeInterval?
    let autoNextCount: Int?
    let librarySelectionMode: LibrarySelectionMode?
    let forceLyricsVisible: Bool
    let resizePulseCount: Int?
    let resizePulseInterval: TimeInterval?

    var isEnabled: Bool {
        trackID != nil
            || fullscreenSkinID != nil
            || showFullscreen
            || showEmbeddedFullscreen
            || quitAfterSeconds != nil
            || autoNextInterval != nil
            || autoNextCount != nil
            || librarySelectionMode != nil
            || forceLyricsVisible
            || resizePulseCount != nil
    }

    static var current: DebugLaunchScenario? {
        let environment = ProcessInfo.processInfo.environment
#if DEBUG
        let isDebugBuild = true
#else
        let isDebugBuild = false
#endif
        guard DebugLaunchScenarioPolicy.allowsScenario(isDebugBuild: isDebugBuild, environment: environment) else {
            return nil
        }
        let trackID = environment["KMGCCC_DEBUG_PROOF_TRACK_ID"].flatMap(UUID.init(uuidString:))
        let fullscreenSkinID = environment["KMGCCC_DEBUG_PROOF_FULLSCREEN_SKIN"]?
            .trimmingCharacters(in: .whitespaces)
            .nilIfEmpty
        let showFullscreen = environment["KMGCCC_DEBUG_PROOF_SHOW_FULLSCREEN"].map {
            ["1", "true", "yes", "on"].contains($0.lowercased())
        } ?? false
        let showEmbeddedFullscreen = environment["KMGCCC_DEBUG_PROOF_SHOW_EMBEDDED_FULLSCREEN"].map {
            ["1", "true", "yes", "on"].contains($0.lowercased())
        } ?? false
        let quitAfterSeconds = environment["KMGCCC_DEBUG_PROOF_QUIT_AFTER_SECONDS"].flatMap {
            Double($0)
        }
        let autoNextInterval = environment["KMGCCC_DEBUG_PROOF_AUTO_NEXT_INTERVAL"].flatMap {
            Double($0)
        }
        let autoNextCount = environment["KMGCCC_DEBUG_PROOF_AUTO_NEXT_COUNT"].flatMap {
            Int($0)
        }
        let librarySelectionMode = environment["KMGCCC_DEBUG_PROOF_LIBRARY_SELECTION"]
            .flatMap { LibrarySelectionMode(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let forceLyricsVisible = environment["KMGCCC_DEBUG_PROOF_SHOW_LYRICS"].map {
            ["1", "true", "yes", "on"].contains($0.lowercased())
        } ?? (librarySelectionMode != nil)
        let resizePulseCount = environment["KMGCCC_DEBUG_PROOF_RESIZE_PULSES"].flatMap(Int.init)
        let resizePulseInterval = environment["KMGCCC_DEBUG_PROOF_RESIZE_INTERVAL"].flatMap(Double.init)

        let scenario = DebugLaunchScenario(
            trackID: trackID,
            fullscreenSkinID: fullscreenSkinID,
            showFullscreen: showFullscreen,
            showEmbeddedFullscreen: showEmbeddedFullscreen,
            quitAfterSeconds: quitAfterSeconds,
            autoNextInterval: autoNextInterval,
            autoNextCount: autoNextCount,
            librarySelectionMode: librarySelectionMode,
            forceLyricsVisible: forceLyricsVisible,
            resizePulseCount: resizePulseCount,
            resizePulseInterval: resizePulseInterval
        )
        return scenario.isEnabled ? scenario : nil
    }
}

nonisolated extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}

/// Plays, opens fullscreen and quits as the environment asks, for captures
/// and measurements.
@MainActor
struct DebugLaunchRunner {
    let scenario: DebugLaunchScenario
    let session: StoreLibrarySession
    let uiState: UIStateViewModel

    func run() async {
        guard let playback = session.playback else { return }
        let playerVM = playback.playerViewModel
        Log.debug("DebugLaunch scenario: \(scenario)", category: .ui)
        if let fullscreenSkinID = scenario.fullscreenSkinID { AppSettings.shared.selectedFullscreenSkinID = fullscreenSkinID }
        if scenario.forceLyricsVisible { uiState.lyricsVisible = true }

        if let mode = scenario.librarySelectionMode {
            uiState.showLibrary()
            AppSettings.shared.shuffleEnabled = false
            guard let playlist = await playlist(for: mode), let tracks = try? await session.tracks(in: .playlist(playlist.id)), !tracks.isEmpty else {
                Log.warning("DebugLaunch: no non-empty playlist available for queue seed", category: .ui)
                scheduleDebugTerminationIfNeeded(after: scenario.quitAfterSeconds)
                return
            }
            session.browse?.select(mode == .allSongs ? .allSongs : .playlist(playlist.id))
            let start = scenario.trackID.flatMap { id in tracks.firstIndex { $0.id == id } } ?? 0
            try? await Task.sleep(nanoseconds: 350_000_000)
            playerVM.playTracks(tracks, startingAt: start)
            Log.info("DebugLaunch: library page=\(mode.rawValue), queueCount=\(tracks.count), startIndex=\(start)", category: .ui)
        } else if let trackID = scenario.trackID {
            guard let track = try? await playback.tracks([trackID.uuidString], session: session).first else {
                Log.warning("DebugLaunch: track not found: \(trackID.uuidString)", category: .ui)
                scheduleDebugTerminationIfNeeded(after: scenario.quitAfterSeconds)
                return
            }
            uiState.showNowPlaying()
            playerVM.play(track: track)
        }

        let openDelay: TimeInterval = scenario.trackID == nil ? 0.25 : 0.9
        if scenario.showFullscreen {
            DispatchQueue.main.asyncAfter(deadline: .now() + openDelay) { FullscreenWindowManager.shared.showFullscreenWindow() }
        }
        if scenario.showEmbeddedFullscreen {
            DispatchQueue.main.asyncAfter(deadline: .now() + openDelay) { FullscreenWindowManager.shared.showFullscreenPlayerInWindow() }
        }
        scheduleDebugAutoNextIfNeeded(scenario: scenario, playerVM: playerVM)
        scheduleDebugResizeIfNeeded(scenario: scenario, browse: session.browse, playerVM: playerVM)
        scheduleDebugTerminationIfNeeded(after: scenario.quitAfterSeconds)
    }

    private func playlist(for mode: DebugLaunchScenario.LibrarySelectionMode) async -> PlaylistRow? {
        let filled = ((try? await session.read { try $0.playlists(sortedBy: .custom, ascending: true).value }) ?? []).filter { $0.trackCount > 0 }
        return switch mode {
        case .allSongs, .firstPlaylist: filled.first
        case .largestPlaylist: filled.max { $0.trackCount < $1.trackCount }
        case .smallestPlaylist: filled.min { $0.trackCount < $1.trackCount }
        }
    }

    private func scheduleDebugAutoNextIfNeeded(
        scenario: DebugLaunchScenario,
        playerVM: PlayerViewModel
    ) {
        guard let autoNextCount = scenario.autoNextCount, autoNextCount > 0 else { return }

        let interval = max(scenario.autoNextInterval ?? 1.5, 0.25)
        let startDelay: TimeInterval = scenario.showFullscreen
            ? (scenario.trackID == nil ? 1.0 : 1.8)
            : (scenario.trackID == nil ? 0.6 : 1.0)

        for step in 0..<autoNextCount {
            let fireDelay = startDelay + (Double(step) * interval)
            DispatchQueue.main.asyncAfter(deadline: .now() + fireDelay) {
                Log.info(
                    "DebugLaunch: auto next \(step + 1)/\(autoNextCount), interval=\(interval)",
                    category: .ui
                )
                playerVM.next()
            }
        }
    }

    private func scheduleDebugTerminationIfNeeded(after seconds: TimeInterval?) {
        guard DebugLaunchScenario.current != nil,
              let seconds, seconds.isFinite, seconds > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            Log.debug("DebugLaunch: terminating app after \(seconds)s", category: .ui)
            NSApp.terminate(nil)
        }
    }

    private func scheduleDebugResizeIfNeeded(
        scenario: DebugLaunchScenario,
        browse: LibraryBrowseModel?,
        playerVM: PlayerViewModel
    ) {
        guard let resizePulseCount = scenario.resizePulseCount, resizePulseCount > 0 else { return }

        let interval = max(scenario.resizePulseInterval ?? 0.11, 0.04)
        let startDelay: TimeInterval = 1.0

        DispatchQueue.main.asyncAfter(deadline: .now() + startDelay) {
            guard let window = NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first else { return }

            let (selectionLabel, hasHeader) = switch browse?.selection {
            case .home, nil: ("home", false)
            case .allSongs: ("allSongs", false)
            case .folders: ("folders", false)
            case .allPlaylists: ("allPlaylists", false)
            case .allAlbums: ("allAlbums", false)
            case .allArtists: ("allArtists", false)
            case .playlist(let id): ("playlist:\(id)", true)
            case .artist(let id): ("artist:\(id)", true)
            case .album(let id): ("album:\(id)", true)
            }

            _ = LyricsRuntimeProfile.beginSession(
                trigger: "windowResize",
                selection: selectionLabel,
                hasHeader: hasHeader,
                contentMode: "library",
                trackID: playerVM.currentTrack?.id,
                trackTitle: playerVM.currentTrack?.title
            )
            LyricsRuntimeProfile.setMetadata("resize.pulse.count", value: "\(resizePulseCount)")
            LyricsRuntimeProfile.setMetadata(
                "resize.pulse.intervalMs",
                value: "\(Int((interval * 1000).rounded()))"
            )

            let originalFrame = window.frame
            let widthDelta = min(max(originalFrame.width * 0.16, 160), 280)
            let heightDelta = min(max(originalFrame.height * 0.08, 48), 120)

            for step in 0..<resizePulseCount {
                let isExpanded = step.isMultiple(of: 2)
                let targetSize = NSSize(
                    width: max(980, originalFrame.width + (isExpanded ? widthDelta : -widthDelta)),
                    height: max(620, originalFrame.height + (isExpanded ? heightDelta : -heightDelta))
                )
                let origin = NSPoint(
                    x: originalFrame.maxX - targetSize.width,
                    y: originalFrame.maxY - targetSize.height
                )
                let targetFrame = NSRect(origin: origin, size: targetSize)

                DispatchQueue.main.asyncAfter(deadline: .now() + (Double(step) * interval)) {
                    window.setFrame(targetFrame, display: true)
                }
            }

            DispatchQueue.main.asyncAfter(
                deadline: .now() + (Double(resizePulseCount) * interval) + 0.08
            ) {
                window.setFrame(originalFrame, display: true)
            }
        }
    }
}

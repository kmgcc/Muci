//
//  StoreLibraryPanes.swift
//  kmgccc_player
//
//  Main-window panes for a v2 library session (phase 4a). The pages move
//  here one by one; until then the content pane shows what was opened.
//

import MuciLibraryStore
import SwiftUI

struct StoreLibrarySidebarPane: View {
    let session: StoreLibrarySession

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(session.info?.displayName ?? "资料库")
                .font(.headline)
            Text(session.info?.mode == "managed" ? "托管资料库" : "原位资料库")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// Shows the page the browse model selects. Pages that have not moved
/// to the v2 session yet show the library overview.
struct StoreLibraryContentPane: View {
    let session: StoreLibrarySession

    var body: some View {
        Group {
            if let browse = session.browse, let collections = session.collections {
                page(browse: browse, collections: collections)
            } else {
                StoreLibraryOverviewPane(session: session)
            }
        }
        .storeLibraryEnvironment(session)
    }

    @ViewBuilder
    private func page(browse: LibraryBrowseModel, collections: LibraryCollectionsModel) -> some View {
        switch browse.selection {
        case .allSongs, .playlist, .album, .artist:
            StoreTrackListView(session: session, browse: browse, selection: browse.selection)
        case .allAlbums:
            StoreCollectionListView(session: session, browse: browse, collections: collections, kind: .albums)
        case .allArtists:
            StoreCollectionListView(session: session, browse: browse, collections: collections, kind: .artists)
        case .allPlaylists:
            StoreCollectionListView(session: session, browse: browse, collections: collections, kind: .playlists)
        case .folders:
            StoreFolderView(session: session, browse: browse)
        case .home:
            StoreLibraryOverviewPane(session: session)
        }
    }
}

private struct StoreLibraryOverviewPane: View {
    let session: StoreLibrarySession
    @State private var overview = LiveQueryModel<StoreLibraryOverview>()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(session.info?.displayName ?? "资料库")
                .font(.largeTitle.weight(.semibold))
            if let value = overview.value {
                Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 8) {
                    GridRow { Text("歌曲"); Text("\(value.tracks) 首") }
                    GridRow { Text("总时长"); Text(Self.duration(value.durationMs)) }
                    GridRow { Text("专辑"); Text("\(value.albums) 张") }
                    GridRow { Text("艺人"); Text("\(value.artists) 位") }
                    GridRow { Text("歌单"); Text("\(value.playlists) 个") }
                }
                .monospacedDigit()
                if let playback = session.playback {
                    StorePlaybackStrip(session: session, playback: playback, coordinator: playback.playbackCoordinator)
                        .padding(.top, 12)
                }
            } else if let failure = overview.failure {
                Text("读取失败：\(failure)").foregroundStyle(.secondary)
            } else {
                ProgressView()
            }
            Spacer()
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { start() }
        .onChange(of: session.generation) { start() }
        .onDisappear { overview.stop() }
    }

    /// Counts are an aggregate: a burst of writes costs one query a second.
    private func start() {
        overview.start(session: session,
                       dependency: ChangeDependency(membership: .all, collections: [.albums, .artists, .playlists]),
                       debounce: .seconds(1)) { store in
            let counts = try store.counts(scope: .all)
            let albums = try store.albums(sortedBy: .title, ascending: true)
            let artists = try store.artists(sortedBy: .name, ascending: true)
            let playlists = try store.playlists(sortedBy: .name, ascending: true)
            let value = StoreLibraryOverview(tracks: counts.value.count, durationMs: counts.value.durationMs,
                                             albums: albums.value.count, artists: artists.value.count,
                                             playlists: playlists.value.count)
            // Separate reads: claim only the oldest sequence they all include.
            return Snapshot(value: value, seq: min(counts.seq, albums.seq, artists.seq, playlists.seq))
        }
    }

    private static func duration(_ ms: Int64) -> String {
        let minutes = ms / 60_000
        return minutes >= 60 ? "\(minutes / 60) 小时 \(minutes % 60) 分钟" : "\(minutes) 分钟"
    }
}

private struct StoreLibraryOverview: Sendable {
    var tracks: Int
    var durationMs: Int64
    var albums: Int
    var artists: Int
    var playlists: Int
}

/// Playback check for phase 4a until the song pages arrive: the whole
/// library in title order, played in order or shuffled, with the mini
/// player's transport controls.
private struct StorePlaybackStrip: View {
    let session: StoreLibrarySession
    let playback: StorePlaybackStack
    let coordinator: PlaybackCoordinator
    @State private var isLoading = false
    @State private var failure: String?

    var body: some View {
        let presentation = coordinator.presentation
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Button("播放全部") { play(shuffled: false) }
                Button("随机播放") { play(shuffled: true) }
                if isLoading { ProgressView().controlSize(.small) }
            }
            .disabled(isLoading)
            if presentation.hasTrack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(presentation.title).font(.headline)
                    Text(presentation.artist).font(.subheadline).foregroundStyle(.secondary)
                }
                PlaybackTransportControls(
                    isPlaying: presentation.isPlaying,
                    isEnabled: presentation.isControlEnabled,
                    hasTrack: presentation.hasTrack,
                    metrics: .windowMiniPlayer,
                    color: ThemeStore.shared.accentColor,
                    disabledColor: Color.secondary.opacity(0.5),
                    previous: { coordinator.previous() },
                    playPause: { coordinator.playPause() },
                    next: { coordinator.next() }
                )
            }
            if let failure { Text(failure).foregroundStyle(.secondary) }
        }
    }

    private func play(shuffled: Bool) {
        isLoading = true
        failure = nil
        Task {
            defer { isLoading = false }
            do {
                let ids = try await session.read { try $0.trackIDs(scope: .all, sort: .title).value }
                let tracks = try await playback.tracks(ids, session: session)
                guard !tracks.isEmpty else { failure = "没有可以播放的歌曲"; return }
                Log.info("[StoreSession] queue \(tracks.count) of \(ids.count) track(s) shuffled=\(shuffled)", category: .audio)
                if shuffled {
                    coordinator.playRandomTracks(tracks)
                } else {
                    coordinator.playTracks(tracks, startPolicy: .forceSequentialTemporary)
                }
            } catch {
                failure = "读取失败：\(error.localizedDescription)"
            }
        }
    }
}

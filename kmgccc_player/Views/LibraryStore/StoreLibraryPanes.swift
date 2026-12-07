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

struct StoreLibraryContentPane: View {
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
            let albums = try store.albumGrid()
            let artists = try store.artistList()
            let playlists = try store.playlists()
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

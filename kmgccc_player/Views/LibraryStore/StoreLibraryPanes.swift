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
    @State private var overview: StoreLibraryOverview?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(session.info?.displayName ?? "资料库")
                .font(.largeTitle.weight(.semibold))
            if let overview {
                Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 8) {
                    GridRow { Text("歌曲"); Text("\(overview.tracks) 首") }
                    GridRow { Text("总时长"); Text(Self.duration(overview.durationMs)) }
                    GridRow { Text("专辑"); Text("\(overview.albums) 张") }
                    GridRow { Text("艺人"); Text("\(overview.artists) 位") }
                    GridRow { Text("歌单"); Text("\(overview.playlists) 个") }
                }
                .monospacedDigit()
            } else if let failure {
                Text("读取失败：\(failure)").foregroundStyle(.secondary)
            } else {
                ProgressView()
            }
            Spacer()
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: session.generation) { await load() }
    }

    private func load() async {
        do {
            overview = try await session.read { store in
                let counts = try store.counts(scope: .all).value
                return StoreLibraryOverview(tracks: counts.count, durationMs: counts.durationMs,
                                            albums: try store.albumGrid().value.count,
                                            artists: try store.artistList().value.count,
                                            playlists: try store.playlists().value.count)
            }
        } catch {
            failure = (error as? LocalizedError)?.errorDescription ?? "\(error)"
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

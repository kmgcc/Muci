//
//  TrackStatusSection.swift
//  kmgccc_player
//
//  What the library keeps about a song that its editor does not change:
//  whether it is liked and, for a server's song, whether it is downloaded.
//

import MuciInterface
import MuciLibraryStore
import MuciPlayer
import SwiftUI

public struct TrackStatusSection: View {
    let trackID: UUID

    @Environment(\.storeLibrarySession) private var session
    @State private var likeState: String?
    @State private var isOnServer = false

    public init(trackID: UUID) {
        self.trackID = trackID
    }

    public var body: some View {
        SettingsSection("状态") {
            VStack(alignment: .leading, spacing: 8) {
                TrackInfoValueRow("喜欢", value: likeText)
                if let downloads = session?.downloads, isOnServer || downloads.mark(of: trackID.uuidString) != nil {
                    TrackInfoValueRow("下载", value: downloadText(downloads))
                }
            }
        }
        .task(id: trackID) { await load() }
    }

    private var likeText: String {
        switch likeState {
        case nil: ""
        case "liked"?: "已喜欢"
        case "disliked"?: "不喜欢"
        default: "未标记"
        }
    }

    private func downloadText(_ downloads: StoreDownloadService) -> String {
        let id = trackID.uuidString
        switch downloads.mark(of: id) {
        case .arriving(let fraction)?: return "正在下载 \(Int((fraction * 100).rounded()))%"
        case .waiting?: return "等待下载"
        case .done?:
            let bytes = downloads.state(of: id)?.bytes ?? 0
            return bytes > 0 ? "已下载，\(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))" : "已下载"
        case .failed(let reason)?: return reason
        case .cached?: return "未下载，已缓存，可离线听"
        case nil: return "未下载"
        }
    }

    private func load() async {
        let id = trackID.uuidString
        guard let session, let found = try? await session.read({ store in
            (like: try store.trackRows([id]).first?.likeState, onServer: try !store.serverSongs(among: [id]).isEmpty)
        }) else { return }
        likeState = found.like ?? "none"
        isOnServer = found.onServer
    }
}

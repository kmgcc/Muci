//
//  ServerSongSettings.swift
//  kmgccc_player
//
//  Which songs of music servers are kept on this Mac, and how much of what
//  was played.
//

import PluginKit
import SwiftUI

struct ServerSongSettings: View {
    let session: StoreLibrarySession

    @State private var settings = AppSettings.shared
    @State private var cacheBytes: Int64?

    var body: some View {
        SettingsSection("网络歌曲") {
            VStack(alignment: .leading, spacing: 12) {
                CapsulePicker(
                    label: "在线播放音质",
                    options: [StreamQuality.original, .high, .standard],
                    selection: Binding(get: { settings.serverSongStreamQuality }, set: { settings.serverSongStreamQuality = $0 }),
                    displayName: { quality in
                        switch quality {
                        case .original: "原始音质"
                        case .high: "320 kbps"
                        case .standard: "128 kbps"
                        }
                    },
                    info: "选择码率后，播放器会请服务器转为 MP3，实际音质取决于服务器。已下载或缓存的歌曲优先播放原文件。"
                )
                SettingsSwitchRow(
                    title: "自动下载喜欢的歌曲",
                    isOn: Binding(get: { settings.downloadsLikedSongs }, set: {
                        settings.downloadsLikedSongs = $0
                        session.downloads?.update()
                    }),
                    info: "下载的歌曲长期保存在资料库文件夹中，断开网络后也能播放。取消喜欢后，已下载的文件保留。"
                )
                SettingsSwitchRow(
                    title: "同步删除",
                    isOn: Binding(get: { settings.removesGoneServerSongs }, set: { settings.removesGoneServerSongs = $0 }),
                    info: "服务器删除歌曲后，下次更新歌曲列表时，资料库也会移除这些歌曲和已下载的文件。关闭时，可在“音乐来源”中查看和清除。"
                )
                DSPRangeSliderRow(
                    title: "缓存上限",
                    value: Binding(get: { settings.serverSongCacheGigabytes }, set: { settings.serverSongCacheGigabytes = $0 }),
                    range: -1...1,
                    step: 0.1,
                    unit: "GB",
                    freeRange: AppSettings.serverSongCacheRange,
                    defaultValue: 0,
                    info: "在线播放时完整收到的原文件会暂存在这台 Mac 上，超出上限时先清除最久没有播放的歌曲。下载的歌曲单独保存。",
                    onCommit: applyLimit,
                    sliderStep: 0,
                    customSliderBinding: limitPosition
                )
                HStack(spacing: 12) {
                    Text("已用缓存")
                        .settingsRowLabelStyle()
                    Spacer(minLength: 8)
                    Text(cacheBytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "")
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Button("清除", action: clear)
                        .audioDSPCapsuleButtonStyle()
                        .disabled(cacheBytes ?? 0 == 0)
                }
            }
        }
        .task { await readUsage() }
        .onDisappear(perform: applyLimit)
    }

    /// From 0.1 GB over the default 1 GB in the middle to 10 GB; the number
    /// field takes more.
    private var limitPosition: Binding<Double> {
        Binding(
            get: { min(max(log10(max(settings.serverSongCacheGigabytes, 0.1)), -1), 1) },
            set: {
                let gigabytes = pow(10, $0), step = gigabytes < 2 ? 0.1 : gigabytes < 5 ? 0.5 : 1
                let rounded = (gigabytes / step).rounded() * step
                if rounded != settings.serverSongCacheGigabytes { settings.serverSongCacheGigabytes = rounded }
            }
        )
    }

    private func readUsage() async { cacheBytes = try? await offMain { RemoteAudioFiles.shared.cacheBytes } }

    private func applyLimit() {
        let limit = settings.serverSongCacheBytes
        Task {
            try? await offMain { RemoteAudioFiles.shared.setCacheLimit(limit) }
            await readUsage()
        }
    }

    private func clear() {
        Task {
            try? await offMain { RemoteAudioFiles.shared.clearCache() }
            await readUsage()
        }
    }
}

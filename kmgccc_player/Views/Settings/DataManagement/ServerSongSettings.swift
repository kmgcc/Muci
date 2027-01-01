//
//  ServerSongSettings.swift
//  kmgccc_player
//
//  Which songs of music servers are kept on this Mac, and how much of what
//  was played.
//

import MuciInterface
import MuciLibraryPages
import MuciModels
import MuciPlayer
import PluginKit
import SwiftUI

struct ServerSongSettings: View {
    let session: StoreLibrarySession

    @State private var settings = AppSettings.shared
    @State private var cacheBytes: Int64?

    var body: some View {
        SettingsSection("网络歌曲") {
            VStack(alignment: .leading, spacing: 12) {
                let qualities = session.servers?.qualities ?? StreamQuality.standard
                CapsulePicker(
                    label: "在线播放音质",
                    options: qualities.map(\.id),
                    selection: Binding(get: { settings.serverSongStreamQuality.closest(in: qualities).id }, set: { id in
                        if let quality = qualities.first(where: { $0.id == id }) { settings.serverSongStreamQuality = quality }
                    }),
                    displayName: { id in qualities.first { $0.id == id }?.displayName ?? "" },
                    info: conversionInfo(qualities)
                )
                SettingsSwitchRow(
                    title: "合并同一首歌的版本",
                    isOn: Binding(get: { settings.serverSongMergesVersions }, set: {
                        settings.serverSongMergesVersions = $0
                        Task { await session.servers?.mergeVersions() }
                    }),
                    info: "歌名和歌手相同、时长接近的歌曲在列表中显示为一首，现场版、重制版等各自显示。右键点击歌曲，可以选择播放哪个版本。关闭后，自动合并的版本恢复为单独的歌曲。"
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
                    info: "服务器删除的歌曲会先标为缺失。再次更新歌曲列表时仍未找到，资料库就会移除这些歌曲和已下载的文件。关闭时，可在“音乐来源”中查看和清除。"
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

    private func conversionInfo(_ qualities: [StreamQuality]) -> String {
        let formats = Set(qualities.compactMap(\.format)).sorted().joined(separator: "、")
        return "选择码率后，服务器会将歌曲转为\(formats.isEmpty ? "较小的格式" : " \(formats) 格式")再发送，码率本来就较低的歌曲直接播放原文件。已下载或缓存的歌曲优先播放原文件。"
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

private extension StreamQuality {
    var displayName: String { name ?? kilobitsPerSecond.map { "\($0) kbps" } ?? "原始音质" }
}

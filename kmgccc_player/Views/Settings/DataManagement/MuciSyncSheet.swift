//
//  MuciSyncSheet.swift
//  kmgccc_player
//
//  Muci Sync of one music server: its row below the server, and the sheet that
//  connects it.
//

import MuciFoundation
import MuciInterface
import MuciLibraryStore
import MuciPlayer
import MuciSync
import MuciTheme
import PopupKit
import SwiftUI

/// Belongs to the server above it and stands as its own row.
struct MuciSyncRow: View {
    let state: StoreDeviceSyncService.State?
    let onOpen: () -> Void

    @EnvironmentObject private var themeStore: ThemeStore

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(themeStore.accentColor)
                .frame(width: 30, height: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text("Muci Sync")
                    .font(.callout.weight(.medium))
                Text(state.map { $0.message ?? $0.detail } ?? "在多台 Mac 之间同步歌词、封面、播放记录和歌曲信息")
                    .font(.caption)
                    .foregroundStyle(state?.message == nil ? Color.secondary : Color.orange)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if state?.isSyncing == true {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("正在同步")
            }
            Button(state == nil ? "连接…" : state?.needsConnection == true ? "重新连接…" : "管理…", action: onOpen)
                .audioDSPCapsuleButtonStyle()
        }
    }
}

private extension StoreDeviceSyncService.State {
    var detail: String {
        if !hasBegun { return "已连接，等待开始同步" }
        if isSyncing { return received + sent == 0 ? "正在同步" : "正在同步：已接收 \(received) 项，已上传 \(sent) 项" }
        guard let syncedAt else { return "尚未同步" }
        return "上次同步：\(syncedAt.formatted(.relative(presentation: .named)))"
    }
}

struct MuciSyncSheet: View {
    let server: ServerRecord
    let service: StoreDeviceSyncService

    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var isSearching = false
    @State private var isNotFound = false
    /// On the local network.
    @State private var nearby: [NearbyMuciSync] = []
    @State private var message: String?
    @State private var outlook: DeviceSyncOutlook?
    @State private var devices: [MuciSyncService.Device] = []
    @State private var working: Task<Void, Never>?

    private var state: StoreDeviceSyncService.State? { service.states[server.id] }
    /// The sign-in no longer holds: the address is there to connect again.
    private var asksForAddress: Bool { state?.needsConnection ?? true }

    var body: some View {
        AppPopupFrame(title: "Muci Sync", subtitle: server.displayName, systemImage: "arrow.triangle.2.circlepath", onClose: close) {
            VStack(alignment: .leading, spacing: 12) {
                Text("在多台 Mac 之间同步 Navidrome 存不了的内容：歌词、封面与动态封面，你修改过的歌曲信息和排序，以及播放记录与不喜欢的歌曲。内容保存在你部署的 Muci Sync 中。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if asksForAddress {
                    if !nearby.isEmpty { nearbyList }
                    addressField
                } else if let state {
                    status(state)
                    if !state.hasBegun { outlookText }
                    if !devices.isEmpty { deviceList }
                }
                if asksForAddress, isNotFound, nearby.isEmpty, message == nil {
                    Text("没有自动找到 Muci Sync。请填写运行它的设备地址，例如 NAS 的局域网或 Tailscale 地址，默认端口为 4534。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let message = message ?? state?.message {
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .disabled(working != nil)
        } footer: {
            AppPopupActionGroup {
                if working != nil {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("正在处理")
                }
                if state != nil {
                    Button("断开") { run { try await service.disconnect(server.id) } }
                        .buttonStyle(AppDialogGlassButtonStyle())
                        .disabled(working != nil)
                }
                if asksForAddress {
                    Button("取消", action: close)
                        .buttonStyle(AppDialogGlassButtonStyle())
                        .keyboardShortcut(.cancelAction)
                    Button("连接", action: connect)
                        .buttonStyle(AppDialogGlassButtonStyle(kind: .primary))
                        .keyboardShortcut(.defaultAction)
                        .disabled(working != nil || address.trimmingCharacters(in: .whitespaces).isEmpty)
                } else if state?.hasBegun == false {
                    Button("稍后", action: close)
                        .buttonStyle(AppDialogGlassButtonStyle())
                        .keyboardShortcut(.cancelAction)
                    Button("开始同步") { run { try await service.begin(server.id) } }
                        .buttonStyle(AppDialogGlassButtonStyle(kind: .primary))
                        .keyboardShortcut(.defaultAction)
                        .disabled(working != nil || outlook == nil)
                } else {
                    Button("立即同步") { service.syncNow(server.id) }
                        .buttonStyle(AppDialogGlassButtonStyle())
                        .disabled(working != nil || state?.isSyncing == true)
                    Button("完成", action: close)
                        .buttonStyle(AppDialogGlassButtonStyle(kind: .primary))
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .frame(width: AppPopupStyle().width)
        .dismissTextEditingOnOutsideClick()
        .task { await search() }
        .task(id: asksForAddress) {
            guard asksForAddress else { return }
            for await found in NearbyMuciSync.all() { nearby = found }
        }
        .task(id: asksForAddress) { await load() }
        .onDisappear { working?.cancel() }
    }

    private var nearbyList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(nearby) { found in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(found.name)
                                .font(.callout)
                                .lineLimit(1)
                            Text("在局域网中找到")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Button("连接") { run { try await service.connect(server, to: found.address) } }
                            .audioDSPCapsuleButtonStyle()
                            .accessibilityLabel("连接 \(found.name)")
                    }
                }
            }
            .padding(12)
        }
        .frame(maxHeight: 180)
        .fixedSize(horizontal: false, vertical: true)
        .appPopupContentBackground(cornerRadius: 10)
    }

    private var addressField: some View {
        HStack(spacing: 12) {
            Text("地址")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(width: 64, alignment: .leading)
            TextField("", text: $address, prompt: Text(verbatim: isSearching ? "正在查找" : "填写地址"))
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("地址")
                .onChange(of: address) { message = nil }
        }
    }

    private func status(_ state: StoreDeviceSyncService.State) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(state.name ?? state.address.absoluteString)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(state.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if state.isSyncing {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("正在同步")
            }
        }
        .padding(12)
        .appPopupContentBackground(cornerRadius: 10)
    }

    private var outlookText: some View {
        HStack(spacing: 8) {
            if let outlook {
                Text("首次同步最多上传 \(Self.amount(outlook.leaving, outlook.leavingBytes))，下载 \(Self.amount(outlook.arriving, outlook.arrivingBytes))。资料库已备份。")
            } else if message == nil {
                ProgressView()
                    .controlSize(.small)
                Text("正在比较两边的内容")
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    private static func amount(_ count: Int, _ bytes: Int64) -> String {
        bytes > 0 ? "\(count) 项（\(bytes.formatted(.byteCount(style: .file)))）" : "\(count) 项"
    }

    private var deviceList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(devices) { device in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(device.name)
                                .font(.callout)
                                .lineLimit(1)
                            Text(Self.detail(device))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        if !device.isThis {
                            Button("移除") {
                                run {
                                    try await service.remove(device, from: server.id)
                                    devices.removeAll { $0.id == device.id }
                                }
                            }
                            .audioDSPCapsuleButtonStyle()
                            .accessibilityLabel("移除 \(device.name)")
                        }
                    }
                }
            }
            .padding(12)
        }
        .frame(maxHeight: 180)
        .fixedSize(horizontal: false, vertical: true)
        .appPopupContentBackground(cornerRadius: 10)
    }

    private static func detail(_ device: MuciSyncService.Device) -> String {
        if device.isThis { return "这台 Mac" }
        guard let seen = device.seenAt else { return "已连接" }
        return "上次连接：\(Date(timeIntervalSince1970: Double(seen) / 1000).formatted(.relative(presentation: .named)))"
    }

    /// Who is connected, and before the first round what it would move.
    private func load() async {
        guard !asksForAddress else { return }
        devices = (try? await service.devices(server.id)) ?? []
        guard state?.hasBegun == false, outlook == nil else { return }
        do { outlook = try await service.outlook(server.id) } catch is CancellationError {} catch {
            message = StoreDeviceSyncService.message(for: error)
        }
    }

    /// Most have it on the host of their music server.
    private func search() async {
        if let state { address = state.address.absoluteString }
        guard address.isEmpty else { return }
        isSearching = true
        let found = await service.find(for: server)
        isSearching = false
        isNotFound = found == nil
        if address.isEmpty, let found { address = found.absoluteString }
    }

    private func connect() {
        guard let url = StoreDeviceSyncService.address(from: address) else { return message = "请输入完整的地址" }
        run { try await service.connect(server, to: url) }
    }

    private func run(_ body: @escaping () async throws -> Void) {
        message = nil
        working = Task {
            do { try await body() } catch is CancellationError {} catch {
                Log.warning("[MuciSyncSheet] failed: \(error)", category: .library)
                message = StoreDeviceSyncService.message(for: error)
            }
            working = nil
        }
    }

    private func close() {
        working?.cancel()
        dismiss()
    }
}

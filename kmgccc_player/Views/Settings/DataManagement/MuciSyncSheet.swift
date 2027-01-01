//
//  MuciSyncSheet.swift
//  kmgccc_player
//
//  Muci Sync of one music server: connects it, and shows how it is doing.
//

import MuciFoundation
import MuciInterface
import MuciLibraryStore
import MuciPlayer
import MuciTheme
import PopupKit
import SwiftUI

struct MuciSyncSheet: View {
    let server: ServerRecord
    let service: StoreDeviceSyncService

    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var isSearching = false
    @State private var message: String?
    @State private var working: Task<Void, Never>?

    private var state: StoreDeviceSyncService.State? { service.states[server.id] }
    /// The sign-in no longer holds: the address is there to connect again.
    private var asksForAddress: Bool { state?.needsConnection ?? true }

    var body: some View {
        AppPopupFrame(title: "Muci Sync", subtitle: server.displayName, systemImage: "arrow.triangle.2.circlepath", onClose: close) {
            VStack(alignment: .leading, spacing: 12) {
                Text("在多台 Mac 之间同步 Navidrome 存不了的内容：找到的歌词与封面，以及你修改过的歌曲、专辑和艺人信息。内容保存在你部署的 Muci Sync 中。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if asksForAddress { addressField } else if let state { status(state) }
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
        .onDisappear { working?.cancel() }
    }

    private var addressField: some View {
        HStack(spacing: 12) {
            Text("地址")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(width: 64, alignment: .leading)
            TextField("", text: $address, prompt: Text(isSearching ? "正在查找" : "http://192.168.1.10:4534"))
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("地址")
                .onChange(of: address) { message = nil }
        }
    }

    private func status(_ state: StoreDeviceSyncService.State) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(state.address.absoluteString)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(detail(of: state))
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

    private func detail(of state: StoreDeviceSyncService.State) -> String {
        if state.isSyncing { return "正在同步" }
        guard let time = state.syncedAt else { return "尚未同步" }
        return "上次同步：\(time.formatted(.relative(presentation: .named)))"
    }

    /// Most have it on the host of their music server.
    private func search() async {
        if let state { address = state.address.absoluteString }
        guard address.isEmpty else { return }
        isSearching = true
        let found = await service.find(for: server)
        isSearching = false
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

//
//  StoreServerSettings.swift
//  kmgccc_player
//
//  The music servers of a library: adding one, its state and what it can do.
//

import MuciLibraryStore
import MusicSources
import PluginKit
import PopupKit
import SwiftUI

struct StoreServerSettings: View {
    let session: StoreLibrarySession
    let service: StoreServerService

    @EnvironmentObject private var appSession: AppSessionHost
    @State private var servers = LiveQueryModel<[ServerOverview]>()
    @State private var editing: ServerEditSheet.Subject?
    @State private var pendingRemoval: ServerRecord?

    private var rows: [ServerOverview] { servers.value ?? [] }

    var body: some View {
        SettingsSection("音乐服务器", headerTrailing: {
            Button { editing = .new } label: {
                Image(systemName: "plus")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .help("添加音乐服务器")
            .accessibilityLabel("添加音乐服务器")
        }) {
            VStack(alignment: .leading, spacing: 10) {
                if rows.isEmpty {
                    HStack(spacing: 10) {
                        Image(systemName: "server.rack")
                        Text("连接 Navidrome 等支持 OpenSubsonic 的服务器，播放其中的歌曲")
                            .font(.callout)
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(.secondary)
                    .padding(14)
                    .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                } else {
                    ForEach(rows) { item in
                        StoreServerRow(
                            item: item, state: service.states[item.id] ?? .init(),
                            onRefresh: { service.refresh(item.id, readsSongs: true) },
                            onEdit: { editing = .known(item.server) },
                            onRemove: { pendingRemoval = item.server }
                        )
                    }
                }
            }
        }
        .task(id: session.generation) {
            servers.start(session: session, dependency: ChangeDependency(collections: [.sources]), debounce: .milliseconds(300)) {
                try $0.serverOverviews()
            }
        }
        .onDisappear { servers.stop() }
        .sheet(item: $editing) { ServerEditSheet(subject: $0, service: service) }
        .confirmationDialog(
            "移除“\(pendingRemoval?.displayName ?? "")”？",
            isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
            presenting: pendingRemoval
        ) { server in
            Button("移除服务器", role: .destructive) { remove(server) }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("其中的歌曲将从资料库和歌单移除，在 Muci 中修改的歌曲信息一并删除。服务器上的文件保留。")
        }
    }

    private func remove(_ server: ServerRecord) {
        Task {
            do { try await service.remove(server.id) } catch {
                Log.error("[StoreServerSettings] not removed: \(error)", category: .library)
                appSession.uiState.showSidebarNotice("未能移除音乐服务器", style: .warning)
            }
        }
    }
}

private struct StoreServerRow: View {
    let item: ServerOverview
    let state: StoreServerService.State
    let onRefresh: () -> Void
    let onEdit: () -> Void
    let onRemove: () -> Void

    @EnvironmentObject private var themeStore: ThemeStore

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "server.rack")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(themeStore.accentColor)
                .frame(width: 30, height: 30)

            VStack(alignment: .leading, spacing: 2) {
                Text(item.server.displayName)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(state.problem == nil ? Color.secondary : Color.orange)
                    .lineLimit(2)
                    .help(item.server.routes.first?.absoluteString ?? "")
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if state.isBusy {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel(detail)
            } else if state.problem != nil {
                Button("重试", action: onRefresh)
                    .audioDSPCapsuleButtonStyle()
            }

            Menu {
                Button("更新歌曲列表", action: onRefresh)
                    .disabled(state.isBusy)
                Button("编辑…", action: onEdit)
                Divider()
                Button("移除服务器…", role: .destructive, action: onRemove)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 26, height: 26)
                    .contentShape(Circle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .foregroundStyle(.secondary)
            .help("服务器操作")
            .accessibilityLabel("服务器操作")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var detail: String {
        if let problem = state.problem { return problem.localizedDescription }
        if let read = state.songsRead { return "正在读取歌曲列表，已有 \(read.formatted()) 首" }
        if state.isConnecting, item.indexedAt == nil { return "正在连接" }
        return "\(item.songs.formatted()) 首歌曲"
    }
}

struct ServerEditSheet: View {
    enum Subject: Identifiable {
        case new
        case known(ServerRecord)
        var id: String { if case .known(let server) = self { server.id } else { "" } }
    }

    let subject: Subject
    let service: StoreServerService

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var address = ""
    @State private var otherAddress = ""
    @State private var account = ""
    @State private var password = ""
    @State private var message: String?
    @State private var saving: Task<Void, Never>?

    private var known: ServerRecord? { if case .known(let server) = subject { server } else { nil } }
    private var isComplete: Bool {
        !address.isBlank && !account.isBlank && (known != nil || !password.isEmpty)
    }

    var body: some View {
        AppPopupFrame(title: known == nil ? "添加音乐服务器" : "编辑音乐服务器", systemImage: "server.rack", onClose: close) {
            VStack(alignment: .leading, spacing: 12) {
                field("地址", prompt: "https://music.example.com", text: $address)
                field("备用地址", prompt: "可选，主地址连不上时使用", text: $otherAddress)
                field("账号", prompt: "", text: $account)
                    .disabled(known != nil)
                labelled("密码") {
                    SecureField("", text: $password, prompt: Text(known == nil ? "" : "留空则沿用已保存的密码"))
                        .textFieldStyle(.roundedBorder)
                }
                field("名称", prompt: "可选", text: $name)
                if let known { abilityList(of: known.id) }
                if let message {
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .disabled(saving != nil)
        } footer: {
            AppPopupActionGroup {
                if saving != nil {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("正在连接")
                }
                Button("取消", action: close)
                    .buttonStyle(AppDialogGlassButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Button(known == nil ? "连接" : "保存", action: save)
                    .buttonStyle(AppDialogGlassButtonStyle(kind: .primary))
                    .keyboardShortcut(.defaultAction)
                    .disabled(!isComplete || saving != nil)
            }
        }
        .frame(width: AppPopupStyle().width)
        .dismissTextEditingOnOutsideClick()
        .onAppear {
            guard let known else { return }
            name = known.displayName
            account = known.account
            address = known.routes.first?.absoluteString ?? ""
            otherAddress = known.routes.dropFirst().first?.absoluteString ?? ""
        }
        .onDisappear { saving?.cancel() }
    }

    private func labelled(_ label: String, @ViewBuilder content: () -> some View) -> some View {
        HStack(spacing: 12) {
            Text(label)
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(width: 64, alignment: .leading)
            content()
        }
    }

    private func field(_ label: String, prompt: String, text: Binding<String>) -> some View {
        labelled(label) {
            TextField("", text: text, prompt: Text(prompt))
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel(label)
        }
    }

    @ViewBuilder
    private func abilityList(of id: String) -> some View {
        let items = Self.abilities.compactMap { ability in service.status(of: ability.operation, on: id).map { (ability.name, $0) } }
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(items, id: \.0) { name, status in
                    HStack {
                        Text(name)
                        Spacer()
                        Text(status.summary)
                            .foregroundStyle(.secondary)
                    }
                    .font(.callout)
                }
            }
            .padding(12)
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    private static let abilities: [(name: String, operation: PluginOperation)] = [
        ("浏览歌曲", .browse), ("播放", .stream), ("歌词", .lyrics), ("歌单", .readPlaylists), ("收藏", .setFavorite), ("播放记录", .reportPlay),
    ]

    private func close() {
        saving?.cancel()
        dismiss()
    }

    private func save() {
        guard let route = SourceConnection.route(typed: address) else {
            message = "请输入完整的服务器地址"
            return
        }
        var routes = [route]
        if !otherAddress.isBlank {
            guard let other = SourceConnection.route(typed: otherAddress) else {
                message = "请检查备用地址"
                return
            }
            if other != route { routes.append(other) }
        }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines), account = account.trimmingCharacters(in: .whitespacesAndNewlines)
        message = nil
        saving = Task {
            do {
                if var server = known {
                    server.routes = routes
                    if !name.isEmpty { server.displayName = name }
                    try await service.change(server, password: password.isEmpty ? nil : password)
                } else {
                    try await service.add(name: name, account: account, password: password, routes: routes)
                }
                dismiss()
            } catch is CancellationError {
            } catch {
                Log.warning("[ServerEditSheet] not saved: \(error)", category: .library)
                message = ServerProblem(error).localizedDescription
            }
            saving = nil
        }
    }
}

private extension String {
    var isBlank: Bool { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

extension OperationStatus {
    /// The reason that says most, for the listener.
    var summary: String {
        switch availability {
        case .available: return "可用"
        case .unknown: return "尚未确认"
        case .unavailable, .interrupted: break
        }
        return switch reasons.first?.layer {
        case .client: "当前版本尚未提供"
        case .plugin: "当前音乐源尚未提供"
        case .server: "服务器不支持"
        case .permission: "当前账号没有权限"
        case .dependency: "需要另行设置"
        case .connection: reasons.first?.remedies.contains(.signInAgain) == true ? "登录已失效" : "暂时无法连接"
        case .unconfirmed, nil: "尚未确认"
        }
    }
}

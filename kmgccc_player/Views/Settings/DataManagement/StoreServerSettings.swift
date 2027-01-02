//
//  StoreServerSettings.swift
//  kmgccc_player
//
//  The music servers of a library, the sheet that adds a source, and what can
//  be done with a server.
//

import MuciFoundation
import MuciInterface
import MuciLibraryStore
import MuciModels
import MuciPlayer
import MuciTheme
import MusicSources
import PluginKit
import PopupKit
import SwiftUI

/// Rows of servers with what can be done to them, on the library's page and
/// on the page of their plugin.
struct StoreServerRows: View {
    let rows: [ServerOverview]
    let service: StoreServerService

    @EnvironmentObject private var appSession: AppSessionHost
    @State private var editing: ServerRecord?
    @State private var syncing: ServerRecord?
    @State private var pendingRemoval: ServerRecord?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(rows) { item in
                StoreServerRow(
                    item: item, state: service.states[item.id] ?? .init(),
                    onRefresh: { service.refresh(item.id, readsSongs: true) },
                    onEdit: { editing = item.server },
                    sync: offersSync(item) ? MuciSyncRow(state: deviceSync?.states[item.id]) { syncing = item.server } : nil,
                    onRemove: { pendingRemoval = item.server }
                )
            }
        }
        .sheet(item: $editing) { MusicSourceSheet(service: service, draft: ServerDraft($0)) }
        .sheet(item: $syncing) { server in
            if let deviceSync { MuciSyncSheet(server: server, service: deviceSync) }
        }
        .confirmationDialog(
            "移除“\(pendingRemoval?.displayName ?? "")”？",
            isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
            presenting: pendingRemoval
        ) { server in
            Button("移除来源", role: .destructive) { remove(server) }
            Button("取消", role: .cancel) {}
        } message: { server in
            let isDownloading = appSession.storeSession?.downloads?.waiting.contains { $0.serverID == server.id } == true
            Text("其中的歌曲和播放列表将从资料库移除，已下载的文件和在 Muci 中修改的歌曲信息一并删除\(isDownloading ? "，进行中的下载随之取消" : "")。服务器上的内容保留。")
        }
    }

    private var deviceSync: StoreDeviceSyncService? { appSession.storeSession?.deviceSync }

    /// Muci Sync works beside Navidrome only.
    private func offersSync(_ item: ServerOverview) -> Bool {
        deviceSync.map { $0.states[item.id] != nil || service.states[item.id]?.isNavidrome == true } ?? false
    }

    private func remove(_ server: ServerRecord) {
        Task {
            do { try await service.remove(server.id) } catch {
                Log.error("[StoreServerRows] not removed: \(error)", category: .library)
                appSession.uiState.showSidebarNotice("未能移除音乐来源", style: .warning)
            }
        }
    }
}

private struct StoreServerRow: View {
    let item: ServerOverview
    let state: StoreServerService.State
    let onRefresh: () -> Void
    let onEdit: () -> Void
    let sync: MuciSyncRow?
    let onRemove: () -> Void

    @EnvironmentObject private var themeStore: ThemeStore

    var body: some View {
        VStack(spacing: 9) {
            server
            if let sync {
                Divider()
                    .padding(.leading, 42)
                sync
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var server: some View {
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
            } else if state.problem != nil, state.problem != .pluginOff {
                Button("重试", action: onRefresh)
                    .audioDSPCapsuleButtonStyle()
            }

            Menu {
                Button("更新歌曲列表", action: onRefresh)
                    .disabled(state.isBusy || state.problem == .pluginOff)
                Button("编辑…", action: onEdit)
                    .disabled(state.problem == .pluginOff)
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
    }

    private var detail: String { state.detail(of: item) }
}

extension StoreServerService.State {
    /// One line on how the server is doing.
    func detail(of item: ServerOverview) -> String {
        if let problem { return problem.localizedDescription }
        if let songsRead { return "正在读取歌曲列表，已有 \(songsRead.formatted()) 首" }
        if isConnecting, item.indexedAt == nil { return "正在连接" }
        return "\(item.songs.formatted()) 首歌曲"
    }
}

/// Adds a source to the open library, its kind first, or changes a server.
struct MusicSourceSheet: View {
    let service: StoreServerService
    /// The library that takes the source.
    var libraryName = ""
    /// The library has not settled how it keeps local files.
    var asksForMode = false
    /// Local files were chosen, with the answer if it was asked; the sheet
    /// closes itself.
    var onLocalFiles: (MusicLibraryMode?) -> Void = { _ in }

    @Environment(\.dismiss) private var dismiss
    @State private var draft: ServerDraft?
    @State private var choosesType: Bool
    @State private var isChoosingMode = false
    @State private var mode = MusicLibraryMode.referenced
    @State private var message: String?
    @State private var showsAbilities = true
    @State private var saving: Task<Void, Never>?

    /// `draft`: nil starts with the kinds of sources.
    init(service: StoreServerService, draft: ServerDraft? = nil, libraryName: String = "", asksForMode: Bool = false,
         onLocalFiles: @escaping (MusicLibraryMode?) -> Void = { _ in }) {
        self.service = service
        self.libraryName = libraryName
        self.asksForMode = asksForMode
        self.onLocalFiles = onLocalFiles
        _draft = State(initialValue: draft)
        _choosesType = State(initialValue: draft == nil)
    }

    var body: some View {
        AppPopupFrame(
            title: draft?.known == nil ? "添加音乐来源" : "编辑音乐来源",
            subtitle: libraryName.isEmpty ? nil : "添加到“\(libraryName)”",
            systemImage: draft == nil ? "music.note.list" : "server.rack", onClose: close
        ) {
            VStack(alignment: .leading, spacing: 12) {
                if let draft {
                    ServerDraftFields(draft: draft, onEdit: { message = nil })
                    if let known = draft.known, showsAbilities { abilityList(of: known.id) }
                } else if isChoosingMode {
                    Text("选择本地音乐的存放方式，选定后保持不变")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    AppDialogCapsuleSlider(segments: MusicLibraryMode.choices, selection: $mode) { $0.dialogDisplayTitle }
                } else {
                    MusicSourceTypeList(onChoose: choose)
                }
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
                if draft != nil || isChoosingMode, choosesType {
                    Button("返回") {
                        draft = nil
                        isChoosingMode = false
                        message = nil
                    }
                    .buttonStyle(AppDialogGlassButtonStyle())
                    .disabled(saving != nil)
                }
                Button("取消", action: close)
                    .buttonStyle(AppDialogGlassButtonStyle())
                    .keyboardShortcut(.cancelAction)
                if let draft {
                    Button(draft.known == nil ? "连接" : "保存") { save(draft) }
                        .buttonStyle(AppDialogGlassButtonStyle(kind: .primary))
                        .keyboardShortcut(.defaultAction)
                        .disabled(!draft.isComplete || saving != nil)
                } else if isChoosingMode {
                    Button("选择音乐…") { chooseLocalFiles(mode) }
                        .buttonStyle(AppDialogGlassButtonStyle(kind: .primary))
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .frame(width: AppPopupStyle().width)
        .dismissTextEditingOnOutsideClick()
        .onDisappear { saving?.cancel() }
    }

    private func choose(_ type: MusicSourceType) {
        if !type.isLocalFiles {
            draft = ServerDraft(pluginID: type.id)
        } else if asksForMode {
            isChoosingMode = true
        } else {
            chooseLocalFiles(nil)
        }
    }

    private func chooseLocalFiles(_ mode: MusicLibraryMode?) {
        onLocalFiles(mode)
        dismiss()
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
        ("浏览歌曲", .browse), ("播放", .stream), ("封面", .artwork), ("歌词", .lyrics), ("歌单", .readPlaylists), ("收藏", .setFavorite), ("播放记录", .reportPlay),
    ]

    private func close() {
        saving?.cancel()
        dismiss()
    }

    private func save(_ draft: ServerDraft) {
        message = nil
        saving = Task {
            do {
                let server = try draft.record(), password = draft.password
                if draft.known == nil {
                    let pending = try await service.verify(server, password: password)
                    try Task.checkCancellation()
                    try await service.add(pending)
                } else {
                    try await service.change(server, password: password.isEmpty ? nil : password)
                }
                dismiss()
            } catch is CancellationError {
            } catch {
                Log.warning("[MusicSourceSheet] not saved: \(error)", category: .library)
                message = ServerProblem(error).formDescription
                showsAbilities = false
            }
            saving = nil
        }
    }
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

extension View {
    /// The one way to add a source to the open library, wherever it is asked for.
    func addsMusicSource(isPresented: Binding<Bool>, to session: StoreLibrarySession, uiState: UIStateViewModel) -> some View {
        modifier(MusicSourceAdding(isPresented: isPresented, session: session, uiState: uiState))
    }
}

private struct MusicSourceAdding: ViewModifier {
    @Binding var isPresented: Bool
    let session: StoreLibrarySession
    let uiState: UIStateViewModel

    @State private var addsLocalFiles = false
    @State private var chosenMode: MusicLibraryMode?

    func body(content: Content) -> some View {
        content.sheet(isPresented: $isPresented, onDismiss: addLocalFiles) {
            if let service = session.servers {
                MusicSourceSheet(service: service, libraryName: session.info?.displayName ?? "", asksForMode: session.mode == .undecided) { mode in
                    chosenMode = mode
                    addsLocalFiles = true
                }
            }
        }
    }

    /// Once the sheet is gone: the file panel hangs on the same window.
    private func addLocalFiles() {
        guard addsLocalFiles else { return }
        addsLocalFiles = false
        Task {
            guard let urls = await StoreImportService.pickFiles() else { return }
            if let chosenMode, session.mode == .undecided {
                do { try await session.chooseMode(chosenMode) } catch {
                    Log.error("[StoreSourceSettings] library mode not saved: \(error)", category: .library)
                    return uiState.showSidebarNotice("未能保存存放方式", style: .warning)
                }
            }
            await session.importer?.importFiles(urls, to: .init(), origin: .setup)
        }
    }
}
